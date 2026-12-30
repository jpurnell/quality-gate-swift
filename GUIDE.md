# Quality Gate Swift — Guide

A comprehensive guide to the vision, design, architecture, and practical usage of quality-gate-swift.

## Table of Contents

- [Why Quality Gate?](#why-quality-gate)
- [Design Philosophy](#design-philosophy)
- [Architecture](#architecture)
- [Getting Started](#getting-started)
- [Understanding Checkers](#understanding-checkers)
- [Configuration](#configuration)
- [Integrating with Your Workflow](#integrating-with-your-workflow)
- [Writing Custom Checkers](#writing-custom-checkers)
- [DocC Documentation](#docc-documentation)

---

## Why Quality Gate?

Swift has strong compile-time guarantees, but the compiler can't catch everything. Force unwraps crash at runtime. Concurrency violations cause data races. Undocumented public APIs become maintenance burdens. Security anti-patterns slip through code review. Test suites pass while containing no assertions.

Existing tools address some of these problems individually — SwiftLint handles style, the compiler handles types — but there's a gap between "it compiles" and "it's correct, safe, and maintainable."

Quality Gate fills that gap. It's a single tool that runs 23 independent checkers covering correctness, safety, security, documentation, accessibility, and project health. Each checker produces structured diagnostics with file paths, line numbers, rule IDs, and suggested fixes. Results flow into your terminal, your CI pipeline, and GitHub Code Scanning via SARIF.

The goal is a single command — `quality-gate` — that tells you whether your Swift project is ready to ship.

## Design Philosophy

### AST-first, not regex

Every code analysis rule in Quality Gate walks the SwiftSyntax abstract syntax tree. This is a deliberate choice over regex-based or tree-sitter-based scanning.

Regex scanners match text patterns. They can't distinguish a `fatalError()` call from a string containing the word "fatalError" or a doc comment discussing when to use it. They produce false positives that train developers to ignore warnings.

Quality Gate's SafetyAuditor, for example, visits `FunctionCallExprSyntax` nodes. It knows whether `fatalError` appears in executable code, a string literal, or a comment. The ConcurrencyAuditor understands actor isolation boundaries. The RecursionAuditor builds a call graph from the AST and walks it to find cycles.

The tradeoff is implementation complexity — AST visitors are harder to write than regex patterns. But the result is rules that developers trust, because they don't cry wolf.

### Modular by design

Each checker is an independent Swift Package Manager module with its own source directory, test suite, and DocC catalog. The CLI imports all 23, but you can depend on individual modules:

```swift
// Only pull in what you need
.product(name: "ConcurrencyAuditor", package: "quality-gate-swift"),
.product(name: "SafetyAuditor", package: "quality-gate-swift"),
```

This matters for three reasons:

1. **Build times** — depending on two checkers doesn't compile the other twenty-one
2. **Testability** — each module has focused tests that run in seconds, not minutes
3. **Extensibility** — new checkers don't touch existing code

### Structured diagnostics

Every checker returns the same type: `CheckResult` containing an array of `Diagnostic` values. A diagnostic carries:

- **severity** — `.error`, `.warning`, or `.note`
- **message** — human-readable description
- **filePath / lineNumber / columnNumber** — precise location
- **ruleId** — machine-readable identifier (e.g., `security.hardcoded-secret`)
- **suggestedFix** — optional remediation text

This uniform structure means terminal output, JSON, and SARIF all come for free. It also means severity overrides work across every checker — you can downgrade `force-unwrap` to a warning or upgrade `insecure-transport` to an error in your `.quality-gate.yml`.

### Dogfooding

Quality Gate runs itself on every push. The CI workflow at `.github/workflows/quality-gate.yml` builds the tool and immediately runs it against its own codebase. If a checker produces a false positive, the team that wrote it feels the pain immediately.

This feedback loop keeps rules honest. A checker that generates noise gets fixed or removed — it can't hide behind "well, it works on other projects."

## Architecture

### The QualityChecker protocol

Every checker conforms to a single protocol:

```swift
public protocol QualityChecker: Sendable {
    var id: String { get }
    var name: String { get }
    func check(configuration: Configuration) async throws -> CheckResult
}
```

The `id` is a kebab-case string used on the command line (`--check concurrency`). The `name` is human-readable for terminal output. The `check` method receives the project configuration and returns structured results.

Checkers that support auto-remediation also conform to `FixableChecker`:

```swift
public protocol FixableChecker: QualityChecker {
    var fixDescription: String { get }
    func fix(diagnostics: [Diagnostic], configuration: Configuration) async throws -> FixResult
}
```

### Module dependency graph

```
QualityGateTypes (external package)
       │
QualityGateCore (protocol, models, config, reporters)
       │
   ┌───┼───┬───┬───┬───┬───┬───┬───┬───┬── ... ──┐
   │   │   │   │   │   │   │   │   │   │          │
Safety Rec Conc Ptr FP  Mem Log Ctx Tst  ...    Access
Auditor    Aud  Esc Safe Life Aud Aud Qual        Aud
   │        │   │               │
   │    ┌───┘   │           ┌───┘
   └────┤       │           │
     SwiftSyntax + SwiftParser
                │
           IndexStoreDB (UnreachableCodeAuditor only)
```

All checkers depend on `QualityGateCore`. The twelve SwiftSyntax-based checkers additionally depend on `SwiftSyntax` and `SwiftParser`. Only `UnreachableCodeAuditor` requires `IndexStoreDB` for cross-file dead-code analysis.

`QualityGateTestKit` provides helpers for writing checker tests — fixture builders, diagnostic matchers, and configuration factories.

### Data flow

```
.quality-gate.yml ──→ Configuration
                          │
                          ▼
                    QualityGateCLI
                          │
               ┌──────────┼──────────┐
               ▼          ▼          ▼
          Checker A   Checker B   Checker C
               │          │          │
               ▼          ▼          ▼
          CheckResult CheckResult CheckResult
               │          │          │
               └──────────┼──────────┘
                          │
                   OverrideProcessor (apply severity overrides)
                          │
                          ▼
                    ReporterFactory
                    ┌─────┼─────┐
                    ▼     ▼     ▼
                Terminal JSON  SARIF
```

The CLI loads configuration, instantiates all checkers, runs the enabled subset sequentially, applies any severity overrides, and feeds results to the selected reporter.

## Getting Started

### Install

```bash
git clone https://github.com/jpurnell/quality-gate-swift.git
cd quality-gate-swift
swift build -c release
cp .build/release/quality-gate /usr/local/bin/
```

### First run

Navigate to any Swift package and run:

```bash
quality-gate
```

This runs all default checkers (everything except `disk-clean` and `mcp-readiness`, which are opt-in). You'll see output like:

```
==========================================
  Quality Gate Results
==========================================

✓ [build] PASSED (12.3s)
✓ [test] PASSED (45.1s)
✗ [safety] FAILED (1.8s)
  ✕ error: Force unwrap detected — Sources/App/User.swift:42:15 [force-unwrap]
  ✕ error: Hardcoded secret — Sources/App/Config.swift:8:5 [security.hardcoded-secret]
✓ [recursion] PASSED (0.9s)
✓ [concurrency] PASSED (1.1s)
✓ [doc-coverage] PASSED (0.3s)
  ℹ️  note: Documentation coverage: 94% (47/50 public APIs documented)

==========================================
❌ Quality Gate: FAILED
==========================================
```

### Fix issues

For checkers that support auto-fix, preview what would change:

```bash
quality-gate --fix --dry-run
```

A checker that can work out its fix without applying it prints the files it would change and,
for each file it would leave alone, what stops it. `test-quality` does: its XCTest conversion
is run in full and nothing is written. A checker that cannot prints its rule's general advice
for each finding.

Then apply:

```bash
quality-gate --fix
```

For issues that require manual intervention, the diagnostic tells you exactly where to look: file path, line number, rule ID, and often a suggested fix.

### Suppress false positives

If a warning is intentional, add an inline exemption comment:

```swift
// SAFETY: Non-nil guaranteed by storyboard instantiation
let controller = storyboard.instantiateInitialViewController()!
```

The exemption keyword is configurable via `.quality-gate.yml`:

```yaml
safetyExemptions:
  - "// SAFETY:"
  - "// REVIEWED:"
```

### Acknowledgements are not suppressions

Every marker and every configuration entry that keeps a finding from gating is **recorded**,
and each record says which of two things it is:

- **acknowledged** — the reason was validated: at least eight words, not a stock phrase
  (`safe`, `needed`, `legacy`, `temporary`, …), and not the same sentence as another marker in
  the same file. That is a decision somebody made and wrote down.
- **suppressed** — the reason was absent, too short, generic or pasted, or the silencing was
  done in configuration, which has no place to state one. That is a finding switched off.

The summary keeps them apart, with the decaying baseline as a third number:

```
   Silenced findings: 12 acknowledged (reason validated) · 31 suppressed (not validated) · 4 baselined
     suppressed by form: // silent: 20 · // SAFETY: 9 · config overrides: off 2
     acknowledged by form: // SECURITY: 7 · // Justification: 5
     by checker: logging 20 suppressed · safety 12 acknowledged, 9 suppressed · fp-safety 4 baselined
     ℹ️  note: 31 suppressed finding(s) do not gate (suppressions: note). Set `suppressions: warn` in .quality-gate.yml to gate on them; --format json lists each one.
   Exclusions in force (what they hid is not measured):
     excludePatterns — 1 pattern(s) matched 14 .swift file(s); they were not audited
```

`--format json` carries the same totals under `summary.suppressions` (overall, `byChecker`,
by form, the `policy`, the `exclusions`) and lists every record under each result's
`suppressions`: `kind`, `source`, `form`, `ruleId`, `filePath`, `lineNumber` (the finding),
`markerLine` (the comment), `reason`, and either `validator` or `rejection`. The totals are
the same on a cache replay as on the run that filled the cache.

**Which forms are which.** Three forms are validated by the checker that honours them — a
reason that fails leaves the finding standing — so every record of them is an
acknowledgement:

| Form | Honoured by | Validator |
|---|---|---|
| `// SECURITY: <reason>` | every `security.*` rule | `justification-validator` |
| `// Justification: <reason>` | `concurrency` (`@unchecked Sendable`, `nonisolated(unsafe)`), the weak-crypto policy, `stochastic-unseeded-test-call` | `justification-validator` |
| `dependencyAudit.acknowledgedAdvisories` | `dependency-advisory` | `advisory-acknowledgement` (reason and expiry) |

Every other inline form takes whatever is written after it. Its reason is judged by the same
rules (`reason-quality`): one that passes is an acknowledgement, one that does not is a
suppression. **The marker's effect is the same either way** — it still silences the finding.

| Form | Honoured by |
|---|---|
| `// SAFETY:` and anything in `safetyExemptions` | `safety`, `accessibility`, `test-quality` |
| `// Justification:` above a trap, where `trapPolicy` asks for one | `safety` |
| `// silent:` (or `logging.silentTryKeyword`), `// logging:` | `logging` |
| `// fp-safety:disable` (and the legacy `// TEST-QUALITY:`) | `fp-safety` |
| `// fallback-justified:` | `fallback` |
| `// TEST-QUALITY: <rule>`, `// TEST-QUALITY-FILE: <rule>` | `test-quality` |
| `// recursion:safe` | `recursion` |
| `// process-safety:disable` | `process-safety` |
| `// Unbounded:` | `bounded-io` |
| `lifecycle:exempt` | `memory-lifecycle` |
| `stochastic:exempt` | `stochastic-determinism` (a bare one is reported in its own right) |
| `// LIVE:` | `unreachable` — recorded per marked declaration; whether it would otherwise have been reported is not computed |
| `HIG-EXEMPT:` | `hig-auditor` |
| `// CONSENT:`, `// ANALYTICS:`, `// REVIEWED:`, `// DISCLOSURE:` | `context` |
| `// concurrency:exempt`, `// temporal:exempt`, `// TIMING:` | `concurrency`, `temporal-determinism` |
| `// idiom:exempt`, `// smell:exempt`, `// custom:exempt`, `// keychain:exempt` | `idiom`, `smells`, `custom-rules`, `keychain-secrets` |

Configuration is always a suppression, because a YAML file has nowhere to state a validated
reason: `overrides:` entries that lower or remove a finding (`off`, `info`, `warning` on an
error), `vendorPaths` demotions and `security.atsAllowedInsecureDomains` are recorded per
finding. Exclusions that stop a finding being computed at all — `excludePatterns`,
`enabledCheckers` / `excludedCheckers`, and the per-checker allow and exempt lists — are
listed under *Exclusions in force* with what they contain; what they hid is not counted,
because it is not known without doing the work they exist to skip.

**Ratcheting.** The default policy gates on nothing new:

```yaml
suppressions: note     # the default: count and list
# suppressions: warn   # each suppression is a gate.unvalidated-suppression warning (gates under --strict)
# suppressions: error  # each suppression is an error
```

Set `warn` or `error` once a repository's suppressed count is zero, and a new bare marker is
a finding from then on. The ratchet covers every record that is a suppression — markers and
the per-finding configuration records alike — and cannot be turned off by `overrides:` or
absorbed by the baseline. It does not cover *Exclusions in force*.

Not recorded as overrides: `// legibility:reserved` and a pointer passed to a
`pointerEscape.allowedEscapeFunctions` entry (both are compliance records, as before),
exempted documentation fences (counted in the `doc-code` coverage note), and the
run-level `--advisory-all`.

### Run specific checkers

For faster feedback during development, run only the checkers relevant to your current work:

```bash
# Just correctness checks
quality-gate --check recursion --check concurrency --check pointer-escape

# Everything except the slow ones
quality-gate --check all --exclude build --exclude test

# Only security
quality-gate --check safety
```

## Understanding Checkers

Quality Gate's 23 checkers fall into six categories. Here's what each category catches and why it matters.

### Correctness

These checkers find bugs that compile but crash or produce wrong results at runtime.

**RecursionAuditor** (`recursion`) — Catches infinite recursion patterns that the compiler silently accepts: convenience initializers that forward to themselves, computed properties that read their own value in their getter, protocol extension defaults that call the same method they're providing a default for. Also builds a call graph to detect mutual recursion without a base case.

**PointerEscapeAuditor** (`pointer-escape`) — Swift's `withUnsafe*` family gives you a pointer that's only valid inside the closure. Storing it, returning it, appending it to an array, or passing it as `inout` to an outer variable is undefined behavior. This checker tracks pointer lifetimes through the AST and flags escapes.

**ConcurrencyAuditor** (`concurrency`) — Enforces Swift 6 strict concurrency rules beyond what the compiler requires. Flags `@unchecked Sendable` without a justification comment, mutable stored properties on Sendable classes, `DispatchQueue` usage inside actor-isolated contexts, and `@MainActor` deinit methods that touch isolated state.

**FloatingPointSafetyAuditor** (`fp-safety`) — Detects `==` and `!=` comparisons on floating-point values (which fail due to representation error) and division operations without zero guards.

**FallbackAuditor** (`fallback`) — Finds the places where a NaN gets an answer. `Int(x)` on a floating-point `x` that nothing has shown to be representable traps (error). `max(a, min(b, x))` returns `b` for a NaN, because `Swift.min` and `Swift.max` return their first argument when either is one (warning). An `if x > 0 … else if x < 0 …` chain sorts a NaN into its trailing `else`, or into no arm at all (warning). A guard against zero that a NaN fails and that answers with an undocumented value — `guard stdDev > 0 else { return 0 }` — is raised as a question at `note`, and never fails a run: whether `0` is right is not something a checker can know. In a package it reads only files a target may compile — a script under `project/reference/` is counted in the coverage note, not audited — and with no `Package.swift` it reads everything.

**MemoryLifecycleGuard** (`memory-lifecycle`) — Finds stored `Task` properties without corresponding cancellation in `deinit`, and strong `delegate` references that should be `weak`.

**UnreachableCodeAuditor** (`unreachable`) — Combines SwiftSyntax analysis (dead statements after `return`, constant `if` conditions, `switch` cases after unconditional patterns) with IndexStore cross-referencing to find truly unused symbols.

### Safety & Security

**SafetyAuditor** (`safety`) — Two visitors in one checker. The safety visitor flags crash-prone patterns: `!`, `as!`, `try!`, `fatalError()`, `precondition()`, `assertionFailure()`, `unowned`, `while true`, and `String(format:)`. The security visitor implements 10 OWASP Mobile Top 10 rules covering hardcoded secrets, command injection, weak crypto, insecure transport, eval-JS, SQL injection, insecure keychain, TLS bypass, path traversal, and SSRF. All rules use full AST context — they won't false-positive on string literals or comments.

**StochasticDeterminismAuditor** (`stochastic-determinism`) — Flags randomness sources (`Int.random`, `Double.random`, `Bool.random`, `Array.shuffled`, etc.) in production code that lack seed injection. Non-deterministic code is impossible to reproduce in tests or debug in production.

**DependencyAdvisoryChecker** (`dependency-advisory`) — Reports a pinned dependency version that a published security advisory (OSV / GitHub Advisory Database, ecosystem `SwiftURL`) says is vulnerable: advisory id, CVE alias, severity, affected range, fixed version and the pin's line in `Package.resolved`. It never asks a server. It reads a dated **snapshot** of the whole advisory export — one bundled with the gate, optionally a newer one committed at `.quality-gate/advisories/swifturl.json` — so the verdict is a function of the lockfile and the snapshot, works offline, and may fail a build. CRITICAL and HIGH are errors; MODERATE, LOW and unlabelled are warnings. Every finding says what date its data is from. An advisory that does not apply is acknowledged in `.quality-gate.yml` under `dependencyAudit.acknowledgedAdvisories`, with the advisory id, the package, a reason and an `until` date.

**AdvisoryFreshnessChecker** (`dependency-advisory-freshness`) — Says how old that snapshot is, and reports it as stale past `advisorySnapshotMaxAgeDays` (14 by default), with the number of pins that were therefore checked only against old data. It depends on the calendar, so it reports notes and cannot fail a build unless `--include-nonhermetic` is passed.

**CryptoAlgorithmChecker** (`crypto-algorithm`) — Report-only. In non-test code it reports classical 256-bit-class elliptic-curve use (`P256.Signing`, `P256.KeyAgreement`, `Curve25519.Signing`, `Curve25519.KeyAgreement`, and SwiftSigning's fenced ES256: `DictatedES256Signer`, `SignatureAlgorithm.ecdsaP256SHA256`, and a bare `.ecdsaP256SHA256` in a file that imports `SwiftSigning` or `SwiftSigningCrypto`), any member of `Insecure`, a TLS `curves = [...]` assignment that lists `.x25519` or `.secp256r1` or leaves out `.x25519_MLKEM768`, and an `_RSA` key size below 3072 bits written as a literal. An exception is an entry in `cryptography-inventory.json` at the project root, with an owner, a `reviewBy` date and the `sourcePatterns` it covers; there is no suppression comment. An entry stops covering the day after `reviewBy`, and a file that cannot be parsed covers nothing and is reported with the reason. Every diagnostic is a note and the status is always passed, so it cannot fail a run.

**MutationAuditor** (`mutation`) — Advisory, and runs only when named (`--check mutation`, `quality-gate mutation`, or listed in `enabledCheckers`/`includedCheckers`): `--check all`, profiles and `--full` never select it, so the pre-push hook does not run it. Applies small deliberate faults one at a time (`<` ↔ `<=`, `>` ↔ `>=`, `==` ↔ `!=`, `+` ↔ `-`, `*` ↔ `/`, `&&` ↔ `||`, an integer literal plus one, an `if`/`guard`/`while` condition negated) to a scratch clone under `.build/gate-mutation/`, never to the working tree, and runs the tests that exercise the file. A fault no test noticed is a warning at its place (`mutation.survived`), with a recommendation naming the test that would notice it — the input that separates original from mutant and what each gives there, when the syntax is simple enough to say; a line no test executes is a note (`mutation.uncovered`). The baseline must be green, repeatable, and must have run at least one test, or the files are reported as not analyzed. A first pass runs every covered mutant; later passes reuse verdicts while the file, its tests, the operator set and the toolchain are unchanged, and time each mutant out at the mean plus three standard deviations of recent ones. A strict/non-strict swap against zero in a condition is skipped and counted, because at zero both forms almost always agree, as is a `+`/`-` swap whose right operand is `0` or a `*`/`/` swap whose right operand is `1`. An equivalent mutant may be acknowledged with `quality-gate mutation acknowledge <id> --reason "…"`, bound to the file's digest so it expires when the code changes (ADR-003). `quality-gate mutation --regression A..B` replays each `fix:` commit's tests against its parent: they must fail there (`mutation.regression-not-reproduced` when they do not); with `mutation.regression.onPush: true` the pre-push hook does this for every pushed fix, and runs no mutants.

**AdvisoryDriftChecker** (`dependency-advisory-drift`) — Opt-in. Sends each pinned version to live OSV (`/v1/querybatch`, bounded in time, size and count) and reports any advisory the snapshot lacks. When OSV is unreachable it is skipped — not passed — and says how many pins it did not check. `quality-gate advisories refresh` writes a new snapshot.

### Code Hygiene

**LoggingAuditor** (`logging`) — Catches `print()` and `NSLog()` in production code (should use `os.Logger`), empty `catch` blocks that silently swallow errors, and logger instances without privacy-level annotations. Supports file-level `// logging:` exemptions.

**TestQualityAuditor** (`test-quality`) — Audits your test code: exact floating-point assertions that should use `accuracy:`, test methods with no assertion calls, and unseeded randomness in test fixtures.

**ContextAuditor** (`context`) — An ethical-context checker: flags analytics calls without consent guards, location tracking without purpose strings, and data collection patterns that should have opt-out mechanisms.

**AccessibilityAuditor** (`accessibility`) — Scans SwiftUI views for accessibility violations: images and buttons without accessibility labels, hardcoded font sizes that ignore Dynamic Type, and UI that relies on color alone to convey information.

### Documentation

**DocCoverageChecker** (`doc-coverage`) — Uses SwiftSyntax to find every `public` declaration and checks whether it has a documentation comment. Reports coverage as a percentage and lists each undocumented symbol.

**DocLinter** (`doc-lint`) — Runs `swift package generate-documentation` and reports any DocC build errors.

### Project Health

**BuildChecker** (`build`) — Wraps `swift build` and parses its output into structured diagnostics. Compiler errors become `Diagnostic` values with file paths and line numbers.

**TestRunner** (`test`) — Wraps `swift test`, parses both Swift Testing and XCTest output formats, and reports failures as diagnostics.

**StatusAuditor** (`status`) — Detects drift between your project documentation (Master Plan, README) and actual code state: modules marked complete that don't exist, test counts that have drifted, stale "Last Updated" dates, roadmap phases marked current with all items done. Supports `--fix` to auto-patch provably-wrong content and `--bootstrap` to generate initial documents.

**DependencyAuditor** (`dependency-audit`) — Checks SPM dependency hygiene: `Package.resolved` in sync with `Package.swift`, no branch pins in production (use version tags), no local path overrides committed.

**ReleaseReadinessAuditor** (`release-readiness`) — Pre-release checklist: CHANGELOG has an entry for the current version, README has no placeholder text, source code has no bare `TODO` or `FIXME` markers without tracking references.

**SwiftVersionChecker** (`swift-version`) — Validates that the swift-tools-version in `Package.swift` meets the minimum supported version and optionally tests whether a version upgrade would succeed.

**MemoryBuilder** (`memory-builder`) — Generates and validates `.claude/memory/` files for Claude Code project memory. Ensures the memory index stays in sync with actual memory files.

### Specialty

**MCPReadinessAuditor** (`mcp-readiness`) — For projects implementing Model Context Protocol servers: cross-references JSON schema tool definitions against Swift `execute` implementations to find missing handlers, schema drift, and undocumented tools. Opt-in because most projects don't use MCP.

**DiskCleaner** (`disk-clean`) — Identifies and removes `.build/`, `.docc-build/`, and other build artifacts. Opt-in because it modifies the filesystem.

## Configuration

### The configuration file

Quality Gate looks for `.quality-gate.yml` in your project root. Every field is optional — the tool works with sensible defaults out of the box.

```yaml
# Limit parallel test workers (default: 80% of CPU cores)
parallelWorkers: 8

# Glob patterns for files/directories to skip
excludePatterns:
  - "**/Generated/**"
  - "**/Vendor/**"

# Comments that suppress safety/security warnings
safetyExemptions:
  - "// SAFETY:"
  - "// SECURITY:"

# Restrict which checkers run by default (empty = all non-opt-in)
enabledCheckers: []

# Build configuration for BuildChecker
buildConfiguration: debug

# SwiftPM package traits for every build the gate runs (build, test, index, DocC,
# swift-version). Empty = the package's default traits. Naming traits replaces the
# defaults; add `defaults` to keep them.
traits: [OAuth, CLIAuth]

# Test filter for TestRunner
testFilter: ""

# Minimum documentation coverage (nil = 100%)
docCoverageThreshold: 80
```

### Per-checker configuration

Most checkers accept additional configuration under their own key:

```yaml
concurrency:
  justificationKeyword: "Justification:"
  allowPreconcurrencyImports:
    - Alamofire
    - Firebase

pointerEscape:
  allowedEscapeFunctions:
    - vDSP_fft_zip
    - vDSP_fft_zop

security:
  enabledRules: []  # empty = all 10 rules
  secretPatterns: [password, secret, apiKey, token]
  allowedHTTPHosts: [localhost, 127.0.0.1]

logging:
  allowPrintInTargets: ["QualityGateCLI"]
```

### Time budgets

`build`, `test`, `doc-lint` and `xcode-build` each launch one long-running tool, and each
gives it a wall-clock budget. Unset, `build`, `test` and `doc-lint` derive theirs from the
last successful run in this checkout — three times its duration, never less than 900 seconds,
and 3,600 seconds when nothing is recorded yet, which is a cold tree. `xcode-build` keeps no
history and runs under 600 seconds. Set a figure to replace the derived one, in seconds:

```yaml
budgets:
  test: 1800
  doc-lint: 2400
```

A configured budget is used exactly as written. A key that names no budgeted checker, or a
figure that is not a positive finite number, stops the run at startup instead of being ignored.

Budgets do not stretch with the machine's load. A run that is stopped says so, as
`build-timeout`, `test-timeout`, `doc-lint-timeout` or `xcode-build-timeout`, and the message
carries what you need to choose between waiting and raising the key: the budget and where it
came from, the elapsed time, the 1-minute load average with the core count, and the last lines
the tool printed. A stopped run is an error, is never cached, and is never a pass:

```
❌ error: `swift test --parallel` was stopped at its time budget and did not finish. This run is incomplete: it is not a pass, and it is not a finding about the code.
  checker: test
  budget:  900s — three times the last successful run (212s), and never less than 900s
  elapsed: 905s
  load:    1-minute load average 187.4 on 10 cores (18.7 per core)
  last 2 lines of output:
    | 􁁛  Test run with 94 tests in 7 suites passed after 144.502 seconds.
    | 􀟈  Test "A slow one" started.
💡 Rerun this checker alone, when the load is lower: `quality-gate --check test`. If it needs longer than 900s on a quiet machine, raise its budget in .quality-gate.yml — `budgets:` then `test: 1800` (seconds).
```

A tool that fails without printing anything the checker can parse — a dependency that will not
check out, a crashed compiler — is reported as `build-unparsed-failure`,
`test-unparsed-failure`, `doc-lint-unparsed-failure` or `xcode-build-unexplained-failure`, with
the same facts, a sentence saying the budget was not the cause, and the tool's own `error:`
lines quoted wherever in the transcript they fell.

### Severity overrides

Override any rule's severity without modifying checker code:

```yaml
overrides:
  force-unwrap: warning                  # downgrade from error
  security.insecure-transport: error     # upgrade from warning
  safety.*: info                         # a whole family, to notes
  legacy.rule: off                       # removed from the output
```

`overrides:` is a mapping from a rule id — or a `family.*` wildcard — to `error`, `warning`,
`info` or `off`. (This section showed a list of `ruleId:` / `severity:` pairs until
2026-10-09. That shape never decoded; the whole file was silently replaced by defaults.)

An entry that lowers or removes a finding is recorded as a suppression, per finding — see
[Acknowledgements are not suppressions](#acknowledgements-are-not-suppressions). An entry
that raises a severity hides nothing and records nothing.

**A configuration file that cannot be read stops the run.** A value of the wrong type, a
malformed document or an unknown `suppressions:` value exits 1 before any checker runs:

```
❌ configuration: .quality-gate.yml could not be read: `excludePatterns` is not a Sequence — Expected to decode Sequence but found Node instead.
   Nothing was run. Correct .quality-gate.yml and run again.
```

It used to be replaced by the built-in defaults, with a log line visible only under
`--verbose`. A top-level key the schema does not define is different: the file decoded and
the key was merely not applied, so that is a warning naming the key, and the run continues.

## Integrating with Your Workflow

### GitHub Actions with SARIF

The most powerful integration: Quality Gate findings appear as inline annotations in pull request diffs.

```yaml
name: Quality Gate

on:
  push:
    branches: [main]
  pull_request:

jobs:
  quality-gate:
    runs-on: macos-latest
    steps:
      - uses: actions/checkout@v4

      - uses: maxim-lobanov/setup-xcode@v1
        with:
          xcode-version: latest-stable

      - name: Build Quality Gate
        run: swift build -c release

      - name: Run Quality Gate
        run: >-
          .build/release/quality-gate
          --format sarif
          --continue-on-failure
          > results.sarif

      - name: Upload SARIF
        if: always()
        uses: github/codeql-action/upload-sarif@v2
        with:
          sarif_file: results.sarif
```

### Reusable workflow

Quality Gate provides a reusable workflow at `.github/workflows/quality-gate-reusable.yml` that other repositories can call:

```yaml
jobs:
  quality-gate:
    uses: jpurnell/quality-gate-swift/.github/workflows/quality-gate-reusable.yml@main
```

### Git hooks

For fast local feedback, wire up a pre-push hook with lightweight checkers:

```bash
#!/bin/bash
# .git/hooks/pre-push
quality-gate --check build --check safety --check recursion --check concurrency
```

Keep `build` and `test` out of pre-commit hooks (they're slow). Use them in pre-push or CI instead.

### SPM plugin

For projects that consume quality-gate-swift as a dependency:

```bash
swift package plugin quality-gate
swift package plugin quality-gate --check safety --check concurrency
```

### JSON output for custom tooling

```bash
quality-gate --format json | jq '.results[] | select(.status == "failed")'
```

The JSON format includes timing data, diagnostic counts, and suggested fixes — useful for dashboards, Slack notifications, or custom reporting.

What a run was told not to raise is there too:

```bash
quality-gate --format json | jq '.summary.suppressions | {acknowledged, suppressed, baselined, suppressedByForm}'
quality-gate --format json | jq '.results[].suppressions[] | select(.kind == "suppressed") | {form, ruleId, filePath, lineNumber, reason, rejection}'
```

### Security rule staleness

A built-in workflow (`.github/workflows/security-rule-staleness.yml`) checks security rule review dates bi-monthly and opens a GitHub issue when any rule exceeds its 365-day review window. This ensures security rules don't silently become outdated as the threat landscape evolves.

## Writing Custom Checkers

Quality Gate is designed to be extended. Create a new module, conform to `QualityChecker`, and register it in the CLI.

### Step 1: Create the module

Add a new target to `Package.swift`:

```swift
.target(
    name: "MyChecker",
    dependencies: [
        "QualityGateCore",
        .product(name: "SwiftSyntax", package: "swift-syntax"),
        .product(name: "SwiftParser", package: "swift-syntax"),
    ]
),
.testTarget(
    name: "MyCheckerTests",
    dependencies: ["MyChecker", "QualityGateTestKit"]
),
```

### Step 2: Implement the protocol

```swift
import QualityGateCore
import SwiftSyntax
import SwiftParser

public struct MyChecker: QualityChecker, Sendable {
    public let id = "my-checker"
    public let name = "My Checker"
    public let summary = "The findings this checker reports, in one noun phrase"
    public let category = CheckerCategory.codeHygiene

    public init() {}

    public func check(configuration: Configuration) async throws -> CheckResult {
        let start = ContinuousClock.now
        var diagnostics: [Diagnostic] = []

        // Walk Swift files with a syntax visitor
        let sourceFiles = try SwiftFileEnumerator.enumerate(
            at: FileManager.default.currentDirectoryPath,
            excluding: configuration.excludePatterns
        )

        for file in sourceFiles {
            let source = try String(contentsOfFile: file, encoding: .utf8)
            let tree = Parser.parse(source: source)
            let visitor = MyVisitor(filePath: file)
            visitor.walk(tree)
            diagnostics.append(contentsOf: visitor.diagnostics)
        }

        return CheckResult(
            checkerId: id,
            status: diagnostics.isEmpty ? .passed : .failed,
            diagnostics: diagnostics,
            duration: ContinuousClock.now - start
        )
    }
}
```

### Step 3: Write a syntax visitor

```swift
import SwiftSyntax

final class MyVisitor: SyntaxVisitor {
    let filePath: String
    var diagnostics: [Diagnostic] = []

    init(filePath: String) {
        self.filePath = filePath
        super.init(viewMode: .sourceAccurate)
    }

    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        // Your analysis logic here
        return .visitChildren
    }
}
```

### Step 4: Register in the CLI

Add your checker to the `allCheckers` array in `QualityGateCLI.swift`:

```swift
let allCheckers: [any QualityChecker] = [
    // ... existing checkers ...
    MyChecker(),
]
```

### Step 5: Add DocC documentation

Create `Sources/MyChecker/MyChecker.docc/MyChecker.md` with an overview, and optionally a `MyCheckerGuide.md` with detailed usage examples.

## DocC Documentation

Every checker module includes a DocC catalog with at least an overview article. Most also include a detailed guide covering rules, examples, and configuration.

### Building documentation locally

```bash
# Build docs for a specific module
swift package generate-documentation --target SafetyAuditor

# Preview in Xcode's documentation viewer
swift package generate-documentation --target QualityGateCore \
  --disable-indexing \
  --output-path .docc-build

# Build docs for all modules
for dir in Sources/*/; do
    module=$(basename "$dir")
    if [ -d "$dir/$module.docc" ]; then
        swift package generate-documentation --target "$module"
    fi
done
```

### What's documented

| Module | DocC Catalog Contents |
|--------|-----------------------|
| QualityGateCore | Protocol reference, `ImplementingCheckers` guide |
| SafetyAuditor | All safety + security rules, `ExemptionGuide` |
| ConcurrencyAuditor | Swift 6 concurrency rules, configuration guide |
| RecursionAuditor | Recursion patterns, call-graph analysis guide |
| PointerEscapeAuditor | Pointer lifetime rules, `withUnsafe*` guide |
| UnreachableCodeAuditor | Dead-code detection strategies guide |
| AccessibilityAuditor | SwiftUI accessibility rules guide |
| LoggingAuditor | Logging hygiene rules guide |
| TestQualityAuditor | Test quality rules guide |
| ContextAuditor | Ethical context rules guide |
| StatusAuditor | Status drift detection, auto-fix guide |
| FloatingPointSafetyAuditor | FP safety rules guide |
| StochasticDeterminismAuditor | Determinism rules guide |
| MemoryLifecycleGuard | Memory lifecycle rules guide |
| DependencyAuditor | Dependency hygiene guide |
| ReleaseReadinessAuditor | Release checklist guide |
| MCPReadinessAuditor | MCP schema validation guide |
| MemoryBuilder | Memory generation guide |
| QualityGateCLI | CLI usage reference |
| BuildChecker | Build checker reference |
| TestRunner | Test runner reference |
| DocLinter | Doc linter reference |
| DocCoverageChecker | Doc coverage reference |
| DiskCleaner | Disk cleaner reference |
| SwiftVersionChecker | Version checker reference |

The DocC catalogs are the authoritative reference for each module's rules, configuration options, and examples. Start with the README for an overview, use this guide for architecture and workflow integration, and consult the DocC documentation for deep dives into individual checkers.
