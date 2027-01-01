## [Unreleased]

### Fixed

- **`complexity.cross-module-amplification` warns once per callee, at the callee, instead of once per caller.**
  Across the 28 repositories of the dg rollout's first batch the rule fired five times, and every firing traced to
  one complex callee: ApplesoftBASIC's `tokenize` (cognitive 37) gave `runFile`, `runProgram` and `executeDirect`
  a warning each, which failed `--strict` in three places that needed no change. Both fixes made in the batch split
  the callee. Callers over the threshold are now grouped by the callee that adds most to their score, and each group
  gets one warning, on the callee's declaration (on the first caller when the callee is in a dependency), naming
  every caller and its score: `ApplesoftBASICLib.tokenize (cognitive: 37) lifts 3 callers … runFile 41; runProgram
  40; executeDirect 39`. Other callees in a caller's score are named beside it. Each record still carries its own
  amplified score.
- **A target no longer claims a directory whose name merely begins with its own.** `TargetTypeMap.target(forFile:)`
  matched a target's path as a substring, so target `Sources/A` owned `Sources/AB/x.swift` whenever `Sources/AB` was
  not itself a target, and `OtherSources/A/x.swift` too. The file took `A`'s type and module. For `trap-policy` that
  could read a non-target directory as a library, which lowers a finding to a count, where an unresolved file is
  meant to be read strictly as an executable. It also skewed the accessibility and server-surface auditors'
  attribution. Paths now match on directory boundaries. A target path's spelling no longer matters (`./Sources/A/`
  is `Sources/A`), and a target rooted at the package (`.`) owns every file below any more specific target. Found by
  the QualityGateCore mutation cleanup.
- **`unreachable` no longer reports code as dead because a platform was never built.** An Xcode index describes
  only what has been built. In KEXPPower, with only the iOS scheme built, the checker reported 7 live symbols whose
  only callers were in the Mac app and the tvOS Top Shelf extension. Those files had no index entry at all, stale or
  otherwise, so the stale-index barrier could not see them. Now, for an Xcode project or workspace, a file that a
  target compiles but the index has never seen raises `unreachable.index.unbuilt-targets`, an error that replaces the
  cross-module findings and names the targets to build. On the same index the checker now names `Spinner Mac` and
  `Spinner TV Top Shelf`; once those two were built, it passed with nothing flagged.

### Added

- **`QualityGateCore.XcodeTargetSources`: which targets compile each file**, read from every `.xcodeproj` under a
  root (Sources phases and synchronized folders, minus exceptions; test bundles left out). The HIG auditor's
  platform resolution now reads target membership through it rather than its own copy.
- **`IndexUnitCensus.indexedSources`**: every existing source the store holds any unit for, current or stale.
- **`QualityGateTestKit.XcodeProjectFixture`**: a throwaway directory holding a `.xcodeproj`, moved from the HIG
  tests so other suites can build one.

### Changed

- **QualityGateCore's tests now fail when its code is wrong, measured by mutation.** The first full `mutation` run
  on `QualityGateCore` scored 0.767: 255 mutants survived, and 123 more sat on 90 lines that no test executed. No survivor
  turned out to be a bug. Each was a missing boundary, negative or exact-value test. 40 new `*MutationTests.swift` suites
  (191 tests) kill 209 of the 255 survivors, each verified by applying its mutant by hand, and execute all 90 of
  those lines. QualityGateCore's suite went from 753 to 944 tests.
- **32 survivors were sites where a mutation could not change behaviour, and the code was simplified to remove
  them.** None of these changes alter behaviour:
  - the two Levenshtein implementations are merged into `CheckerSelection.editDistance`;
  - capacity hints no input can observe are dropped, as is a private `Duration.zero` that repeated the standard library's;
  - guards already implied by an empty range, and sorts whose order nothing reads, are removed;
  - `MachineLoad.current()` asks `getloadavg` for the one sample it reads. The old three-sample call accepted a
    four-sample mutant that overflowed its buffer, and only the OS's cap of three hid it;
  - `Configuration.effectiveWorkers(configured:processorCount:)` is split out, so the one-worker floor can be tested.
- **12 survivors are acknowledged as equivalent** in `.quality-gate-mutation-equivalents.json`, each with its proof:
  mostly sorts over unique keys, where `<` and `<=` never meet a tie. Two git timeouts (30 s → 31 s) are left as survivors:
  a longer timeout is a real change that no test can observe, not an equivalent.

## [3.18.0] - 2026-12-31

### Added

- **`mutation`: tests must fail when the code is wrong.** An advisory checker that runs only when named
  (`quality-gate mutation`, `--check mutation`, or listed in `enabledCheckers`/`includedCheckers`): `--check all`,
  profiles and `--full` never select it, so the pre-push hook and CI do not run it. It applies small faults one at a time to a scratch clone under `.build/gate-mutation/`, never to
  the working tree, runs the tests that exercise the file, and reports every fault no test noticed at its place
  (`mutation.survived`) and every line no test executes (`mutation.uncovered`). Each survivor recommends the test that
  would kill it — for `age >= 18` → `>`, "test `isAdult(_:)` with `age` = 18: there `>=` gives true and `>` gives
  false" — as a `note: [mutation.fix]`, the diagnostic's suggested fix, and `advice` in `--json`. A first pass runs every covered mutant;
  later passes reuse verdicts while the file, its tests, the operators and the toolchain are unchanged, and time a mutant
  out at the mean plus three standard deviations of recent ones, confirmed by one retry at twice that. A red, flaky or
  empty baseline is *not analyzed*, never a score; a run that examined nothing is a warning, never a skip. Two shapes
  that cannot change behaviour are skipped and counted: a strict/non-strict swap against zero in a condition, and an
  arithmetic swap whose right operand is its identity (`x + 0` → `x - 0`, `x * 1` → `x / 1`).
- **Fix-commit replay.** `quality-gate mutation --regression A..B` runs each `fix:` commit's new or changed tests against
  its parent's source, where they must fail (`mutation.regression-not-reproduced` when they pass). Tests that do not
  compile together on the parent are tried one file at a time. `mutation.regression.onPush: true` makes the pre-push hook
  do this for every pushed fix, and run no mutants.
- **Equivalent mutants are acknowledged, not suppressed** (ADR-003): `quality-gate mutation acknowledge <id> --reason
  "…"` records a justification bound to the file's digest in `.quality-gate-mutation-equivalents.json`. It expires when
  the file changes and is listed on every run.
- **`mutation:` in `.quality-gate.yml`**: `scope` (`changed` | `all`), optional `maxMutantsPerRun`, `maxMinutes` and
  `targetMinutes` caps (a capped run is incomplete, which is a warning), `seed`, `exempt` (path and reason, listed on
  every run) and `regression.onPush`. An unknown key is reported. Proposal: `project/plans/proposals/
  TestsMustFailWhenCodeIsWrong.md`; the spike that shaped it: `project/plans/spikes/mutation-2026-12-29/REPORT.md`.

### Changed

- **`swift test` compiles with the solver threshold whenever `build` does.** `build.solverExpressionTimeThreshold`
  passed `-solver-expression-time-threshold` to the `build` checker only, so in a repository that set it every gate
  run compiled the package twice — `build` with the flag, `test` without — each rebuilding what the other had just
  made. Both now take the arguments from one place, `BuildCheckerConfig.compilerArguments`. The threshold stays
  opt-in (unset, no flag is passed). This repository no longer opts in: the check earns its cost in generics-heavy
  packages such as BusinessMath, not here.

- **`unreachable`'s call-graph pass is a third faster.** Pass 3 of `IndexStorePass` fetched
  every reference to every symbol a file names — project-wide — once per file that names it, and did so *before*
  checking whether the symbol was a checkable definition at all, so stdlib and Foundation symbols paid full price and
  were thrown away. It now skips symbols with no declaration site before querying, fetches each symbol's references
  once and groups them by file, and reuses Pass 1's per-file symbol lists instead of recomputing them (with their
  shared-source copy search). On this repository (3,036 compiled units, 32,670 call-graph edges), sampled at 1 ms,
  Pass 3 went from 6.97 s to 4.64 s and the checker's in-process time from 15.1 s to 12.5 s. Over six alternating
  runs of each binary, `--check unreachable --no-cache` took a median 25.4 s → 20.8 s wall and 18.2 s → 15.8 s user
  CPU. Output is unchanged: the edge and root sets were compared against the old implementation in the same process,
  on this repository and on the cross-module fixture, and were equal; the findings JSON of all 29 timed runs is
  identical; and a new test pins the fixture's complete finding set.

- **`complexity` costs ~1.4 s more per run, because Pass 2 now does its work.** Checker time against this repository
  (release build, `--no-cache`, alternating runs, 3 each): 3.79–4.95 s before (median 3.86), 5.28–5.43 s after (median
  5.37). Pass 1 alone, measured with Pass 2 disabled, went from 2.24–2.30 s to 2.37–2.50 s for the loop-scaling
  analysis; the rest is the cross-module pass, which before this release stopped after enumerating symbols. A first
  version that queried the index once per callable symbol measured 6.16–6.44 s; reading it once per file measured
  5.28–5.43 s. Those two were taken in different sessions under different machine load, so take the gap as indicative.
- **Duplication seed pairing visits only run starts.** `CloneDetection` paired every two windows in a hash bucket — k(k−1)/2
  dictionary-and-set insertions per bucket, nearly all inside a run another pair had begun. Buckets are now sub-keyed by
  the preceding window's hash: seeds sharing a predecessor continue a run and are never paired, and each run start is
  extended by comparing window hashes. Output is identical — `ClonePairEquivalenceTests` keeps the old algorithm as an
  oracle over random small-vocabulary streams and a uniform run, and the four `duplication.clone` findings on this
  repository are unchanged.
  Measured on this repository's 1,086 Swift files (`detectPairs`, release, two runs each): at the default window of 175
  tokens there is no difference (2.17 s → 2.15 s), because at that size buckets are small and the time is in
  `windowHashes`, which re-hashes all 175 tokens of every window — O(tokens × window). At a 20-token window, where
  buckets are large, 0.92–1.02 s → 0.48–0.61 s. A rolling window hash would remove the dominant term but changes every
  hash value, including the cross-project `fingerprints()` the corpus stores, so it is not part of this change.

- **No function is over the cognitive-complexity threshold any more.** The complexity checker reported 201 functions
  above 15 (`complexity.cognitive-threshold`), from `QualityGateCLI.run` at 136 and `IndexStorePass.runRecordingMarkers`
  at 133 down. All 201 are now at or below 15 — split into phases, helpers, step functions and lookup tables — with
  behaviour unchanged: no test changed except two test helpers that were themselves on the list, and all 6,304 tests
  pass. The two copies of the iterative Tarjan walk in `RecursionAuditor` are now one shared implementation.
  Nothing was suppressed and no function was left over.

- **The companion repository is referenced as `project/`.** `project` is now a symlink to the sibling
  `quality-gate-swift-project`, ignored as `/project` (a symlink is a file to git, so the old `/project/` would not have
  matched it). `masterPlanPath` is `project/master_plan.md`, where it named `../project-companion/`, a directory that did
  not exist. Comments in `Sources/` and `Tests/` that cited `project-companion/…` now cite `project/…`; entries below
  this one keep the old name.

### Fixed

- **`complexity` Pass 2 (cross-module amplification) never produced an edge, on any project.** It matched Pass 1
  records to the index by `symbol.name == functionName`, but the index names a function with its labels (`heavy(_:)`,
  not `heavy`), so no record ever found its USR and the pass returned nothing — no
  `complexity.cross-module-amplification` warning has ever been emitted. Had the match worked it would have been wrong
  twice over: it attached each cross-module call to *every* function in the calling module rather than to the one
  making it, and it issued one index query per record per callable symbol (~14,000 × ~5,000 here) plus a
  `findReferences` per record whose result was discarded. Pass 2 now reads the index once per file — the callables each
  file defines, the calls it makes — places each call in the innermost Pass 1 record whose line span contains it, and
  leaves property accessors (`getter:size`) out of the callee list. Edges are keyed per function
  (`Module.name@path:line`, `ComplexityIndexPass.callerKey(for:)`), so same-named functions — a SyntaxVisitor's
  `visit(_:)` overrides — no longer share each other's calls; the old `Module.name` key is still accepted for edges
  built by hand. **Against this repository the now-live pass reports 7 `complexity.cross-module-amplification`
  warnings**, all CLI entry points in `QualityGateCLI` (`Release.run` at 59, `QualityGateCLI.run` at 49, …). Tested
  against a real two-module index built with `swiftc` (`CrossModuleEdgeAttributionTests`).
- **Cross-module amplification charged a callee once per call site.** A command that called `render` on two
  paths was charged 16 for a function of 8; `printCorpusAdvisories` paid for `probe` twice and `rendered` three times.
  A reader learns a function once, so each distinct callee now counts once — at its loop cost if any call to it is in
  a loop — and the warning names it once. On this repository that took `MutationCommand.run` (31) and
  `printCorpusAdvisories` (38) under the threshold of 30, and `QualityGateCLI.run` from 49 to 34.
- **Cross-module amplification summed every callee, so it measured how many steps a function coordinates.** The
  five warnings left after the fix above were all command entry points calling library steps once each, in order,
  with no loop around any of them; `Release.run` (local 7) scored 59 for calling nine. Splitting them would have
  lowered the number without making them easier to read. The score is now the function's own complexity, plus its
  **costliest** straight-line cross-module callee, plus **three times each** callee it calls inside a loop: a reader
  holds the hardest sequential step, not the total, and repeated work defined elsewhere is what the rule is for. The
  warning names only the callees that made its score (`Module.each in a loop (cognitive: 3 × 3)`). The rule stays a
  warning. The five now score 22, 29, 21, 24 and 18, and this repository has none. Design:
  `project/plans/proposals/CrossModuleAmplificationScore.md`.

- **`complexity.call-graph-amplification` no longer calls a per-element loop quadratic.** Any call inside a loop
  multiplied the callee's cost by n, so `for file in files { audit(file) }` was reported as O(n²) though `audit` scans
  one file. A call now amplifies only when it passes an argument the callee iterates (a `for`-in sequence, a `while`
  condition, a method called on it, or a hand-off to another function in the file) *and* that does not depend on
  anything the loop binds — the same collection every iteration. Calls inside a loop that do not scale contribute the
  callee's cost as-is. And the intra-file call graph is now read per declaration rather than per name, so one `visit`
  override's loop no longer put a note on every other `visit` in the file. Against this repository the notes go from
  **962 to 122**; no new site is reported, and 14 retained notes now quote a lower callee cost because the callee's own
  estimate had been inflated the same way. One existing test asserted the false positive (sorting each group of a
  partition as O(n² log n)) and now expects O(n log n). The rule is syntactic: a callee iterating `self.items` rather
  than a parameter is no longer seen.
- **`ComplexityAnalyzer.check` dropped a dead assignment** (`records = output.records`, never read afterwards).

- **A test that assumed a loaded machine still schedules `sh` within 0.5 s.** `ToolRunTests.realProcessExpires`
  gave a real process a 0.5 s budget and expected its first line in the expiry report; its comment said this held
  "however loaded the machine is". It did not: a mutation baseline at `nice -n 15` on a 12-core host with load 5.4
  stopped `sh` before it printed, and the red baseline stopped the whole module's mutation run. The budget is 5 s.

- **`status`: the last roadmap phase was recorded twice when another `## ` section followed the roadmap.**
  `MasterPlanParser.parseRoadmapPhases` saved the phase in progress before leaving the section and again after the
  loop, so a stale `(CURRENT)` final phase produced two `status.roadmap-phase-stale` warnings for one heading.
- **The git hooks warm the build the gate runs, with the compiler the developer uses.** The pre-commit and pre-push
  hooks warmed caches with their own `swift build --build-tests`: `swift` from the hook's `PATH` (on a Mac, often
  Xcode's `/usr/bin/swift` shim while the developer builds with swiftly, so every hook recompiled the whole package)
  and none of the configured traits or `build.solverExpressionTimeThreshold`, so the `build` checker could rebuild the
  warmed products under its timer anyway. The hooks now run **`quality-gate warm`**, a new subcommand that launches the
  `build` checker's own `swift build` (`BuildChecker.warm(configuration:)`) under the cold-tree budget, records
  nothing and exits 0 whatever the build's result. A gate older than `warm` (exit 64) falls back to the old command.
  Re-run `scripts/install-hooks.sh` to pick this up.
- **swiftly ahead of Xcode's shim.** At start-up, when the first `swift` on `PATH` is Darwin's `xcrun` shim and swiftly
  is installed (`SWIFTLY_BIN_DIR`, else `~/.swiftly/bin`), the gate puts swiftly's directory first on its own `PATH`
  (`SwiftExecutable.adoptPreferredSearchPath()`), so its `swift build`/`swift test`, `doc-code`'s `swiftc`, the index
  store and every child agree. A `PATH` naming any other toolchain first is untouched, nothing changes off Darwin, and
  `QG_SWIFTLY=0` opts out; `swiftly use xcode` selects Xcode through swiftly.

## [3.17.0] - 2026-12-10

### Added

- **`quality-gate clean sweep`** removes idle build output across many projects, and **`quality-gate clean landed`** removes
  worktrees and branches whose work is on the default branch. Both preview unless `--apply` is given. They keep anything in
  use, tracked by git, or that cannot be positively identified as safe. Guide: `ReclaimingDiskSpaceGuide` in DiskCleaner.
- **`clean:` in `.quality-gate.yml`**: `keepBuild` and `preserve` protect output something still needs. An unknown key or a
  path that leaves the project is refused.

### Changed

- **`quality-gate clean` now leaves files git tracks and `clean.preserve` paths**, and removes nothing when the
  configuration cannot be read. It deletes strictly less than before.

### Fixed

- **`quality-gate soak seal` reads a samples file that opens with more than one comment line.** The reader accepted exactly one, `# architecture: <arch>`, and only as the first line; any other leading `#` line made it fail with `missingColumn("t")`, because it took that line for the column header. It now reads `# architecture:` wherever it sits among the leading comment lines and skips the rest, so a producer can label a file (SwiftSoakKit writes `# sampling: quiescent` or `# sampling: continuous`) without the shipped gate refusing it. A `#` line after the header is still a malformed row, and a row error still counts the comment lines in its line number. No change to a file with one comment line or none.

## [3.16.0] - 2026-12-09

### Added

- **`disclosure.private-address` accepts a justification for an address under test.** A test that proves a library
  refuses a private or link-local address has to contain one, and the only exception was a per-path `disclosure.allow`.
  A `// Justification: <reason>` comment on the line directly above the address now excuses that line, with the grammar
  the concurrency auditor reads (a whole-line `//` comment containing `Justification:`) and the bar every auditor holds
  a reason to (`JustificationValidator`: at least eight words, not a stock phrase). It excuses `private-address` only, never a
  name, host, home path, term, companion content, trailer or secret on the same line; covers the next line only; and
  applies only in files where `//` is a comment (swift, c, cpp, m, java, kt, js, ts, go, rs, cs). Without a valid reason the
  finding stands.
- **Justified lines stay visible.** The checker emits one `disclosure.justified` note per excused line (path, line and the
  reason, never the address) and the coverage note carries the count; `--flip-readiness` prints a "justified under test"
  line with the tree and history counts. The same rule applies to the pre-commit hook's staged diff.
- **History is judged per commit, on that commit's own diff.** An added line is justified when the line above it in that
  commit's file (an added line, or the one line of context git shows) is a valid justification. A bare address in an
  older commit therefore stays a finding in the history scan even after a later commit adds the comment: the blob that
  carried it was published without one. The remedies are a history rewrite (`disclosure scrub`) or leaving the finding
  for a repository that is not being flipped. A justified line in history is counted once per commit that added it.

### Changed

- `Package.resolved`: the pins for DesignTokens 0.23.0 and swift-cli-kit 3.0.0 moved to their rebuilt revisions at the
  same versions.

### Fixed

- **The documentation checkers skipped a toolchain shim on `PATH` and fell back to Xcode's compiler.** swiftly's
  `~/.swiftly/bin/swiftc` has no `usr` of its own, so `Toolchain` passed over it and `xcrun -f swiftc` answered with
  Xcode's 6.4.2 while the package had been built by swiftly's 6.4.3. Every `doc-code` and `doc-comment-code` compile in
  TextPackage and comparison_package then stopped at `compiled module was created by a different version of the compiler`. A
  `swiftc` on `PATH` whose own `usr` is not a toolchain is now asked where it forwards (`-print-target-info`,
  `paths.runtimeResourcePath`), and that toolchain's `swiftc` is used. The first `PATH` entry that yields a real
  toolchain still wins. `/usr/bin/swiftc` now resolves to Xcode's selected toolchain when `/usr/bin` comes first,
  which is the toolchain `swift build` runs in that case.
- **A compiler-version mismatch is reported as a tooling problem, not against the article.** It was an error on the
  article, reported twice (as the barrier and against the `import` line), with a suggested fix to resolve an import
  that was correct. `doc-code` and `doc-comment-code` now emit one `*.toolchain-mismatch` warning with no file per
  distinct mismatch, naming the checker's compiler and quoting the compiler's message, which names the module's. A
  mismatched article or fence no longer counts as checked, so a run that examined nothing reports `skipped`. Two rule
  ids are added to `rule-registry.json`.
- **`build`, `test` and `swift-version` ran `/usr/bin/swift` whatever `PATH` said.** On a Mac that is
  `xcrun`'s shim, which ignores `PATH`, so with 6.4.3 first on `PATH` the gate still built and tested with Xcode's
  6.4.2, and the documentation checkers, which resolve from `PATH`, read modules from another compiler. They now run
  the first executable `swift` on `PATH` (`SwiftExecutable`), as the shell would, and fall back to `/usr/bin/swift`
  when there is none. A shim such as swiftly's is run as it is, so it applies its own selection in the package's
  directory. `doc-lint` keeps `/usr/bin/swift`: the swift.org 6.4.3 macOS toolchain's `docc` is x86_64-only, and
  following `PATH` to it failed every run on an arm64 Mac without Rosetta.

## [3.15.1] - 2026-12-08

### Fixed

- **`crypto-algorithm` lost sight of ES256 signed through SwiftSigning's fenced signer.** The checker matches
  swift-crypto's type names, and a package that signs with `DictatedES256Signer` writes no `P256` type, so moving a use
  behind the fence also removed its finding. `crypto-algorithm.classical-curve` now also reports `DictatedES256Signer`
  (as a type, an initializer call or the base of a member, module-qualified or not), `SignatureAlgorithm.ecdsaP256SHA256`,
  and a bare `.ecdsaP256SHA256` in a file that imports `SwiftSigning` or `SwiftSigningCrypto`. The message says the use
  is the fenced ES256 for a counterparty that dictates it and that it needs an inventory entry with a review date. An
  entry in `cryptography-inventory.json` covers it as it covers any other finding, and it is still a note that changes
  no verdict. A bare case in a file without that import is not reported, a declaration of the type is not a use, and
  the names are judged the same way inside SwiftSigning as anywhere else.

## [3.15.0] - 2026-12-08

A checker joins the default set, and two defects that only showed from a linked git worktree are fixed.

### Added

- **`crypto-algorithm`, a report-only checker for classical and broken cryptography** (`CryptoAlgorithmChecker`). In
  non-test code it reports `P256.Signing`, `P256.KeyAgreement`, `Curve25519.Signing` and `Curve25519.KeyAgreement`; any
  member of `Insecure`; a `curves = [...]` assignment that lists `.x25519` or `.secp256r1`, or does not list
  `.x25519_MLKEM768`; and an `_RSA` key size below 3072 bits where the size is a literal. An exception is recorded in
  `cryptography-inventory.json` at the project root, with an owner and a `reviewBy` date, and covers the files its
  `sourcePatterns` match through that date. No comment silences a finding. A missing inventory covers nothing; one that
  cannot be used is reported with the reason and covers nothing. Every diagnostic is a note and the status is always
  passed, so no run's verdict changes, with or without `--strict`. It is in the default set and declares
  `Hermeticity.temporal`, because an entry's expiry depends on the date. Seven rule ids are added to
  `rule-registry.json`; none is mapped to a control.

### Changed

- **The gate creates a corpus only inside the project it is checking.** A missing corpus root is created when, and only
  when, the configured path resolves strictly inside the project root: the local setup (`corpusPath: .ijs-corpus`,
  ignored by git), whose first run still creates it. A path that resolves outside (`../corpus`, an
  absolute path elsewhere) is written to only if a directory is already there. Where none is, the run prints
  `[ijs] Telemetry NOT written: no corpus exists at '<path>'` once on stderr, records nothing, and its verdict and exit
  code are unchanged; the corpus registration block is not printed beside it. Before, the telemetry writer created
  whatever path it was handed. Inside is judged after symbolic links are resolved; the project root itself, and a path
  that `..` or a link carries out of it, are outside. In a linked worktree the project root is that worktree's own.

### Fixed

- **A relative `corpusPath` did not resolve from a linked git worktree below the main checkout.** From
  `<repo>/.claude/worktrees/<name>`, `../corpus` named `<repo>/.claude/worktrees/corpus`:
  `consistency` reported that nothing was compared, and the telemetry writer created that directory and wrote the
  run's records into it. A relative path that names no directory from a linked worktree is now resolved from the same
  place in the main checkout (found with `git rev-parse --git-dir --git-common-dir --show-prefix`) and used if a
  directory is there. A path that resolves from the project root is used as it was, so the main checkout, a worktree
  beside it and an absolute path are unchanged. A directory left behind by an earlier run still exists and is still
  what the relative path resolves to: remove it, after moving its `telemetry/` into the corpus, for the worktree to
  reach the real one.
- **`release-readiness` refused a release pushed as `HEAD:<ref>`.** `git push --atomic origin HEAD:refs/heads/main
  refs/tags/0.7.0` was refused with `release-tag-unpushed` ("exists locally but is not in this push and is not on the
  remote") although the tag was in the push. git passes the local side of a refspec to a `pre-push` hook as typed, so
  that line begins `HEAD`, and the ref-list reader required `refs/` there and rejected the whole list; under
  `--release-boundary` a rejected list is an empty push. It is the form a linked worktree has to use, since it cannot
  check out `main`, and the rule's own suggested fix (`git push --atomic origin HEAD <tag>`) produced it too. The
  reader now requires four fields, a `refs/` remote ref and two hexadecimal object ids, and names a tag by its remote
  ref. A push that documents a version whose tag is neither in the push nor on the remote is still refused.
- **`make install` copied one resource bundle,** leaving the others beside the installed binary as an earlier install
  had left them. It now runs `scripts/deploy-local.sh`, which installs every bundle the build produced.

## [3.14.1] - 2026-12-02

The pi release: pulses count passed runs correctly, and a repo can be recorded without naming the corpus in a tracked file.

### Added

- **`machineCorpusPath` in `~/.quality-gate/config.yml`.** A repo whose `consistency:` section names no `corpusPath`
  now takes the machine's, so a tracked config need not carry a home-directory path to be recorded. Before, such a
  repo recorded nothing and `consistency` passed as skipped. A repo's own `corpusPath` still wins, and a project with
  no `consistency:` section is not enrolled.

### Changed

- **The owner's own name on an attribution line is no longer a `derived` finding.** `// Created by <name> on …`, `// Copyright …` and a `Copyright …` line (a LICENSE) credit an author; the repository carries that name when public, so flagging it was noise. On SwiftCLIKit it cut 229 tree findings to 1 (all Xcode-template headers). Only the name is exempt: an address, a home path or a term on the same line still matches, and the same name anywhere else (code, prose, a string) is still found. The scan and the commit hooks share the rule.

### Fixed
- **The pulse counted a run as passed only when every checker's status was `passed`.** One skipped checker or one warning
  disqualified the run, so a day of 392 clean runs out of 453 was recorded as 6. `passedRuns`, `failedRuns`, the pass-rate
  trends and the anomalies built from them now count a run as passed when no checker failed. Weighted scores and
  trajectories leave skipped checkers out and count a warning as passing. Pulses already written keep the old figures.


- **`disclosure --flip-readiness` no longer says `scrub` is planned.** It shipped in 3.14.0; the hint now names the command and says it is a dry run unless `--execute` is given.

## [3.14.0] - 2026-12-02

### Added

- **The rewrite engine behind `disclosure scrub`** (step 3a of 3; no command yet). `RewriteEngine.rewrite(source:into:transform:)` exports the branches and tags of a repository with `git fast-export`, passes each command through a transform, and replays the result with `git fast-import` into a new bare repository. It is this package's own engine rather than `git filter-repo`, so the scan and the scrub will share one definition of a leak and `scrub` needs no Python. `FastExportReader` and `FastExportWriter` read and write the stream (paths with quotes, newlines or non-ASCII bytes survive; a command they do not handle is an error that names the word and never the content). With the default transform every ref hash is reproduced exactly, which is the test that proves the parser and writer lossless; the source repository's refs are byte-identical afterwards, and a destination that already holds anything is refused. `refs/pull/*` and remote-tracking refs are never exported.
- **`Scrubber.scrub(source:into:plan:)` drops paths and prunes what becomes empty** (step 3b of 3). A `ScrubPlan` names files and top-level directories (`ScrubPlan.companion` is `disclosure.companion-content`: `project/`, `HANDOFF.md`, `MIGRATION_REPORT.md`, `CLAUDE.local.md`, `.claude/settings.local.json`); a nested `Sources/Foo/project/` is a module and is kept. A commit whose changes were all dropped is removed and its children reparented on the nearest survivor; a branch whose first commit was removed is pointed at what survives; a merge whose parents collapse becomes a plain commit; a tag that would point at nothing is dropped and counted. A commit that was already empty is kept: only one that *became* empty is pruned. A merge whose first parent vanished while another parent survived is refused rather than guessed, since reparenting it would change its tree. After the import the new repository is garbage-collected so a dropped file's blob is not left as an unreachable object, one `git cat-file` from being read; a test asserts it is absent. `ScrubReport` carries counts only.
- **`ScrubPlan` strips forbidden trailers and rewrites identities** (step 3c of 3). `stripTrailers` removes `Claude-Session`, `Co-Authored-By` (or any configured keys, any case) from the last paragraph of every commit and tag message, found the way the commit-message hook finds it, so the same message is judged the same way going in and coming out: a body line that merely looks like a trailer is kept, a one-paragraph message is a subject and is left alone, a folded trailer's continuation lines go with it, and an emptied block takes its blank separator with it. `identityMap` and `fallbackIdentity` rewrite author, committer and tagger addresses (an exact mapping first, then a fallback for any address that is not a no-reply one), keeping the timestamp and zone. A message that is not valid UTF-8 is left byte-for-byte and counted as skipped. Trees, commit counts and shape are untouched, and a second scrub of the result changes nothing.
- **`ScrubPlan` replaces mapped private names with their public descriptions** (step 3d of 3). A term written `HostApp = a device-monitoring app` in the terms file is replaced in file contents, commit messages and tag messages, and **only** the exact term that was mapped: a name is replaced when nothing that could continue an identifier touches it, in the exact case that was mapped, so `HostAppKit`, `HostApp_x`, `xHostApp` and `HostApp-based` are counted as neighbours and left (the 2026-09-08 lesson). Replacement is one pass, the longer of two mapped terms wins, and replacement text is never scanned again. A term with no description is left for the scan to keep reporting. Binary blobs are not rewritten, and a blob over `maximumBlobBytes` (64 MiB) is passed through and counted, so the report says a scrub was incomplete rather than letting it look clean. `ScrubReport` carries counts by the term's ordinal, never the term.
- **`quality-gate disclosure scrub <repo> --into <path> [--execute] [--as "Name <address>"]`** (step 3e of 3, the command). A dry run unless `--execute`: the same pipeline with the output discarded, so the counts are the real counts and nothing is created. `--execute` writes an ordinary repository with the source's branch checked out, records the source's refs before and after (they are unchanged), **verifies the result by recomputation** (`ScrubVerifier`: every ref present, commit counts differing only by pruned commits, the tree at every ref equal to the original minus exactly the plan with each rewritten file recomputed from the original blob, no dropped path in any commit) and runs `--flip-readiness` on it. Exit 0 verified and flippable, 1 the scrub or its verification failed, 2 verified but not flippable. It refuses a shallow clone, a destination inside the source and a malformed `--as`. A scrub does not fetch a fresh clone first, which the proposal had planned: `fast-export` only reads, and the before/after ref comparison is the proof. The verifier can fail, and tests show it: a result checked against a stricter plan, a replacement that was not applied, and a report that overstates what was pruned are all rejected.
- **A tag lost with a pruned commit is counted only if it really is lost.** git exports a commit reachable from a tag as `commit refs/tags/<name>`, even when the annotated tag follows; the first version counted that as a dropped tag.
- **`disclosure scrub --extract-to <path>` carries the companion content, with its history, into a new private repository** (step 3f of 3). `Scrubber.extract` is the same engine run the other way: it keeps only the companion paths, removes the `project/` prefix so `project/master_plan.md` becomes `master_plan.md` (top-level files such as `HANDOFF.md` stay where they are), keeps only the commits that touched them, and keeps their messages, trailers and addresses as written, because the destination is private. None of the code reaches it, not even as an unreachable object. A test shows the two results partition the repository: every path is in exactly one. `ScrubVerifier.verifyExtraction` checks it by recomputation (every ref's tree is the original's companion paths with the prefix removed, same objects; commit counts differ only by the commits that touched only code; no foreign path anywhere in history). No remote is created, per the companion-repo rule: the owner publishes it privately.
- Fixed: two swallowed `catch` blocks in `ScrubVerifier`'s git helpers now log.
- **`quality-gate disclosure --suggest-replacements`** (step 3g, first half). Prints a unified diff that replaces mapped private names with their public descriptions in the current tree, using the scrub's own matching (an exact mapped term as a whole name; a neighbour such as `HostAppKit` is counted and left). The patch goes to stdout, the counts to stderr, and no file is touched: it is for a person to read and `git apply`, because a replacement can leave a sentence describing something that does not exist. Companion content is skipped (`scrub` moves it), as are binary and non-UTF-8 files, which are counted. A test applies the patch with real `git apply` to a repository holding a file with spaces and one with a quote in its name, and asserts that exactly the intended files change.
- Fixed: a doc-lint warning (`extractingWithPrefix` documented by its external name) and a weak test fallback in the extraction tests.
- **`disclosure.derive: siblings` and `quality-gate disclosure --refresh-names`** (step 3g, second half; decision 4 of the proposal). `--refresh-names` asks GitHub (through `gh`, which holds its own credentials; the only request that leaves the machine, carrying only the owner's login) which of the owner's repositories are public, and writes the names of the other repositories under the fleet roots to `~/.config/quality-gate/disclosure-derived-names` (mode 0600, outside every repository: a list of private repository names inside one of them would be the index the checker exists to prevent). A repository is private when it is not public on GitHub and is not a clone of someone else's (its `origin` owner differs from the owner's). The `siblings` source then reads that file, minus the repository being scanned, so a name that appears in a public repository is a derived finding. It is opt-in (`derive: [..., siblings]`), not in the default set, and an absent file says how to create it. If GitHub cannot be asked, **nothing is written and an existing file is left alone**: a guess would make every public repository look private. The command prints counts, never a name; `--owner` overrides the login. Tested against fixtures and a fake `gh`; not yet run against GitHub itself.

- **`doc-code` now compiles the code of DocC tutorials** (proposal `ATutorialIsCodeNobodyCompiled.md`). A tutorial keeps its code in files named by `@Code(name:, file:, previousFile:)`, which only DocC read; `ArticleDiscovery` found markdown and nothing else. `doc-code` now finds every `.tutorial` in a catalogue and type-checks each code file it names as a complete program. New rules, reported by the existing checker and not by a new one: `doc-code.tutorial-does-not-build`, `-missing-resource`, `-previous-mismatch`, `-unparseable` (errors), `-unreferenced-resource` (warning) and `-coverage` (note, on every tutorial). `docCode.tutorials` (default on) turns them off, and the coverage note says so. `Catalogue` gains `directories`. New types `TutorialDiscovery`, `TutorialAuditor`, `TutorialVerdict`, `TutorialProblem`, `TutorialCode`. 21 tests (the checker's whole test target: 232). Not done: building a tutorial's code with the package's own targets on the path (it is checked against the documented module's products, like an article), and checking tutorial prose against its code.

## [3.13.0] - 2026-11-30

### Added

- **`disclosure`, a checker for what a repository could not publish** (proposal `AnyRepositoryCouldGoPublicToday.md`, step 1 of 3: the read-only half). Four structural rules need no list: `disclosure.companion-content` (a tracked top-level `project/`, `HANDOFF.md`, `MIGRATION_REPORT.md`, `CLAUDE.local.md`, `.claude/settings.local.json`), `disclosure.private-address` (RFC 1918, tailnet, link-local; documentation ranges, loopback and version strings are not findings), `local-hostname` (under `disclosure.`) (`.local`; Swift members named `local` are not), and `disclosure.derived` (this machine's account as a home path, host names, ssh aliases, interface addresses and committing identities, derived at run time and never stored). `disclosure.term` reads a terms file kept outside the repository (`QG_DISCLOSURE_TERMS`, `disclosure.termsPath`, `~/.config/quality-gate/disclosure-terms`). A finding is a class and a place; `DisclosureFinding` has no field that could hold the match, and a test serialises every output and asserts no planted value appears.
- **`disclosure:` configuration block**, default `enforcement: off`, so no existing repository's gate changes. `advisory` reports warnings, `enforce` fails. The block takes paths and levels, never values: a `terms:` list is a configuration error that does not echo it. An `allow` entry needs a reason and is itself reported at note severity.
- **`quality-gate disclosure --flip-readiness`** scans the tree and all of history and exits 0 (flippable), 1 (not) or 2 (could not tell: a source such as the terms file or the owner's identity was absent, or the clone is shallow, and nothing was found). It names, per class, the counts and the first commit that introduced it. In CI the derived set is empty and the verdict is `unknown`, never a false `flippable`.
- **`quality-gate disclosure --fleet [--root <dir>] [--report <file>]`** surveys every repository under a directory, read-only, and sorts them into tiers (C flippable, B tree edit, A history rewrite, X cannot assess), with dependents counted from `Package.swift`. A shallow clone is X, never C. `--report` refuses a path inside a surveyed repository.
- New module `DisclosureAuditor` (with a DocC catalogue and `DisclosureGuide`).
- **`quality-gate disclosure --staged` and `--commit-msg <file>`** (step 2 of 3: the hooks). `--staged` reads only what the commit would add: the added lines of the staged diff, reported at their new line numbers, and staged companion content. It honours `GIT_INDEX_FILE`, because `git commit <paths>` stages into a temporary index. `--commit-msg` checks the message for forbidden trailers (`disclosure.trailer`, default `Claude-Session` and `Co-Authored-By`, configurable under `trailers.forbid`), the author and committer address the commit will be made under (`disclosure.committer`, no-reply addresses accepted), and the same matcher the gate uses; git's editor template is not part of the message. Both are silent at `off`, print warnings and let the commit through at `advisory`, and refuse it at `enforce`; at `enforce`, a staged diff or message that could not be read is a refusal, not a pass.
- **`scripts/install-hooks.sh` installs a `commit-msg` hook and runs `disclosure --staged` first in `pre-commit`**, before the cache warm-up, so a refusal arrives in under a second. A gate that predates the subcommand exits 64 and is skipped aloud rather than blocking every commit. `scripts/test-install-hooks.sh` covers both with a stub gate.

## [3.12.0] - 2026-11-28

### Added

- **A release can require its soak** (proposal `AReleaseNeedsItsSoak.md`, §4d). `quality-gate soak seal --samples <file>` judges a soak's samples and writes `.soak/result.json`, tied to the committed source it ran against (a digest over the sorted `(path, blob id)` of the files matching `soak.sources`, taken from `HEAD`, so a CHANGELOG-only release commit keeps it and a source or `Package.resolved` change moves it). Uncommitted changes to the soaked source are refused. The verdict is the calibrated rule, not a confidence interval (the 2026-11 campaign found the interval unusable): a fitted footprint slope over a 60-minute window after a 30-minute pre-warm, above 2 MB/h fails; the descriptor lower envelope rising by more than 8 fails; a soak that cannot be judged is `inconclusive`, never a pass. 24 of 24 clean runs passed and every injected leak of 1 MB/h and more was found, on `x86_64` only (a run on another host is noted, `release.soak-uncalibrated`, not refused). At a tag push, `release.soak-*` findings block the tag (`missing`, `stale-source`, `too-short`, `sparse`, `old`, `grew`, `unjudged`, `verdict-forged`, `no-drain`, `quantised`, `unreadable`, `no-digest`); `quality-gate release --tag` lists them. The verdict is recomputed from the samples, so a doctored result file cannot pass a soak that grew.
- **`soak:` configuration block.** `requiredFor` (tag classes `major`, `minor`, `patch`, `prerelease`) defaults to empty, so no existing project's gate changes and a package that has not opted in hears nothing. Every mistake is refused at startup and keeps its type through `Configuration.load`: an unknown key, an unknown tag class, a non-positive figure, a duration past a year, empty `sources`, and a `minSeconds` below pre-warm plus window (90 minutes by default). A dated `waiver` names one version and does not carry to the next.
- `ReleaseReadinessAuditor` now depends on swift-crypto (already a package dependency) for the digest. The 54 calibration runs are fixtures (`SoakFixtures`) with verdicts from an independent numpy implementation.

## [3.11.1] - 2026-11-24

### Added

- **`--strict` refuses an unrecognized `.quality-gate.yml` key** (Problem B of the checker auto-discovery proposal). A misspelt or unknown key, at the top level or inside a section (nested sections are covered), is an error under `--strict` instead of being ignored; the message suggests the nearest real key by edit distance. A documented-renames table is checked before the containment heuristic, so a renamed key (`exclude`) is no longer given a false suggestion (`excludePatterns`), and an ambiguous tie is refused rather than guessed by length. One acceptance test that had pinned the old, wrong suggestion as its expected output was updated. **A `.quality-gate.yml` that carries a key the gate does not know will now fail a `--strict` run**; this is the one behaviour change in this release.

### Changed

- **Dependency floors raised for the swift-crypto 5.1.2 minimum** (owner, 2026-11-23: everything in the stack takes 5.1.2 as its minimum). swift-crypto `from: "5.1.2"` (was `3.0.0`, which kept the package off 4.x and 5.x); swift-vigil `from: "0.10.0"` and BusinessMath `from: "3.0.0-alpha.19"` (both carry the same floor); swift-cli-kit `from: "2.8.0"` (was `1.4.1`, a range that could not reach the 2.x line; 2.8.0 is the crypto-only release of it). Resolves swift-crypto 5.2.0. No source change: it builds unchanged and the test suites pass. 

## [3.11.0] - 2026-11-10

### Added

- **`design-token-drift`, a new opt-in checker for values the design tokens own.** Flags, in Swift (SwiftSyntax): `design-token.hex-colour` (`"#RRGGBB"`, `Color(hex:)`, `0xRRGGBB` as a colour, `RGB(rgb:)`), `design-token.rgb-initialiser` (`Color`/`UIColor`/`NSColor`/`CGColor` component, white and HSB initialisers with a literal component; computed colour maths passes), `design-token.font` (`.system(size:)`, `.custom`, `systemFont(ofSize:)`, `NSFont(name:size:)`) and `design-token.corner-radius`; and, in CSS and HTML under `designTokens.cssPaths`, `design-token.css-colour`, `css-font-size`, `css-column` and the warning `css-token-copy` for a literal that equals a token. Findings carry `path:line` and the nearest colour role, type role or radius token. Off until `designTokens.enabled: true`.
- **No suppressions; exemptions are declared and checked.** `designTokens.exemptPackagePaths`, `exemptPaletteFiles` and `exemptTestPaths` are the only ways out, all reported as active exclusions. A declared palette must carry DesignTokens 0.8.0's `AppPaletteSource` marker (read syntactically; no dependency on the package) with exactly one `AppPalette(id: "<literal>")`; the exemption covers colour literals only. `palette-missing`, `palette-no-marker`, `palette-multiple-markers`, `palette-bad-id`, `palette-duplicate-id` are errors, `palette-untested` a warning, `palette-undeclared` a note. A misspelt `designTokens` key is an error, not a silent opt-out. Proposal: `DesignTokenDriftIsAFinding.md`.
- README checker count reconciled to the generated figure (the introduction said 49).
- **Two `logging` rules that an app reads its own crash and exit reports, advisory and opt-in.** `logging.no-metrickit-subscriber` flags an app target that has no `MXMetricManagerSubscriber` registered with `MXMetricManager.shared.add(_:)` from app start; `logging.metrickit-payload-ignored` flags a subscriber that lacks a `didReceive` handler for metric or diagnostic payloads, or whose handler only logs. Judged per app target (entry point: `@main` `App`, or a UIKit/AppKit/WatchKit application delegate); for an Xcode project the targets, their sources and their platforms are read from the `.xcodeproj`. **Nothing changes for an existing project:** the rules run only for a project whose `.quality-gate.yml` declares `logging.distribution` (any of `testFlight`, `appStore`, `developerID`; anything else is a config error), a declared fact about who receives the project's payloads and not an exclusion; and findings are **notes** by default (`logging.metricKitSeverity: note | warning | error`), so they do not break the zero-warnings rule. Promoting them to errors is a change of that default and a line here. No `// logging:` comment silences either rule; `library`/`cli` projects and `metricKitUnsupportedPlatforms` remain structural exemptions. New keys: `distribution`, `metricKitSeverity`, `metricKitUnsupportedPlatforms` and `metricKitNoDiagnosticPlatforms` (the last two empty by default; MetricKit's platform availability has not been verified here). Proposal: `LoggingMetricKit.md`; this replaces its one-release advisory period.
- **`scripts/update-formula.sh <tag> [--publish]` points Homebrew at a published release.** Downloads both release tarballs and computes their SHA-256 itself (not from the release notes), rewrites `packaging/homebrew/quality-gate.rb` (version, two URLs, two checksums, each substitution counted so a non-match cannot pass silently), syntax-checks it, copies it to the tap and shows the diff. `--publish` commits and pushes the tap and confirms the remote has the commit; without it nothing leaves the machine. Run against v3.10.0 it reproduced the formula's existing checksums, so it is idempotent.
- **`scripts/deploy-all.sh --release <tag>`** runs push, `release.sh`, `update-formula.sh --publish`, then the local install. `release.sh` now prints the formula step. `deploy-local.sh` and `deploy-remote.sh` are unchanged on purpose: they install an untagged working-tree build, and Homebrew installs tagged release artifacts, so only a release can update it.

## [3.10.0] - 2026-11-09

### Added

- **`app-skills`, a new checker for Apple skills bundles.** A `.skillsbundle` that breaks a rule is not rejected at build time; it is simply not offered to Siri. Errors: `skills.bad-folder-name`, `skills.missing-skill-md`, `skills.extra-files`, `skills.frontmatter-fields`, `skills.body-too-long` (over 10,000 characters), `skills.duplicate-name`, `skills.bundle-not-in-target` (the bundle is on disk but no target copies it) and `skills.multiple-bundles`; note: `skills.names-type`. Target membership is read from the project's Resources build phase, synchronized folders included. A project with no `.skillsbundle` is skipped, so it costs one that does not use skills nothing, and it is in the default set. Not yet covered: `skills.unresolved-reference` and `skills.repeats-metadata`, which need the skill source format and emitters. Proposal: `OneReadinessManyCarriers.md` §4.5.
- **Two cross-file `appintents-readiness` notes.** `appintent-entity-not-findable` flags an `AppEntity` that is neither an `IndexedEntity` nor served by an `EnumerableEntityQuery`; `appintent-entity-not-transferable` flags an entity a tool intent takes or returns with no `Transferable` conformance. Both read every file and merge conformances (declared, extension, or inherited through a project protocol), so an entity declared in one file and conformed in another is not reported. Notes, so they do not change `--strict` verdicts; neither has a decline marker yet, since leaving content out of Spotlight is a legitimate choice. Proposal: `OneReadinessManyCarriers.md` §4.2.

### Changed

- **The Xcode project reader is shared.** `PBXProjectObjects` (in `QualityGateCore`) holds the object table and the group-path resolution that `HIGAuditor`'s platform lookup and `app-skills`' bundle membership both need, instead of each carrying a copy. `HIGAuditor`'s behaviour is unchanged.

## [3.9.0] - 2026-11-08

### Added

- **Three `appintents-readiness` rules for the Siri AI Developer Preview, all warnings.** `appintent-property-no-description` asks for a `description` on every entity `@Property`, `@DeferredProperty` and `@ComputedProperty` (a `visibility: .internal` property is exempt); `appintent-sensitive-no-auth` flags a property named like money, credentials or health data with no `IntentAuthenticationPolicy`, and, being a name heuristic, can be declined with `// appintents:exempt auth — <reason>`; `appintent-hidden-tool` flags a tool intent with `isDiscoverable = false`. **A verdict change:** entities with undescribed properties now warn, so a project gating on `--strict` will fail until they are described. Proposal: `OneReadinessManyCarriers.md` §4.2.
- **Three more `appintents-readiness` rules about the tool trait.** `appintent-schema-shortcuts-only` (warning) flags a schema from a Shortcuts-specific domain with no `.tool`, which looks adopted and does not reach Siri; `appintent-tool-no-perform` (warning) flags `.tool` on an intent with no `perform()`; `appintent-tool-with-siri-schema` (note) flags `.tool` on a primary-domain schema, which Apple says not to do. The domain table is one data file (`AppSchemaDomains`), read from Apple's collection on 2026-11-04 and the part most likely to change during the preview.
- **`appintent-param-unused` (warning) flags a `@Parameter` no function in the intent reads.** The analogue of `mcp-unused-property`: Siri asks for the value and the answer is ignored. A parameter read by a helper counts as used; one mentioned only in `parameterSummary` does not. **A verdict change:** intents with such parameters now warn under `--strict`.

### Changed

- **`appintents:exempt` gains an `auth` surface**, for declining `appintent-sensitive-no-auth`: `// appintents:exempt auth — <reason>`. Recorded in the override report like the other surfaces.

## [3.8.0] - 2026-11-08

### Fixed

- **`unreachable` no longer reports code that another target calls, in projects that share
  sources across targets.** An Xcode project with a target per platform compiles its shared
  files once per target, and each target is a module, so every shared declaration is in the
  index once per module under its own USR. IndexStoreDB's file queries answer from one of those
  compilations, chosen by the hash of the unit's name, and the pass judged that copy alone: a
  method called only from a file or `#if` branch another target compiles was reported as
  unreachable, and which ones were reported changed with build paths. In KEXPPower, whose
  `Spinner TV` target compiles the iOS app's sources, six live symbols were reported. Those
  include `scrub(toFraction:)` (called from the iOS slider), `SceneID.main` (the Mac window) and
  `byteCount` (called from tests through the iOS module). The pass now finds every module's copy
  and walks declarations rather than USRs: a declaration is live if any copy is reached, and one
  no copy reaches is reported once. Copies are looked up only in files the unit census shows
  were compiled into more than one module (`IndexUnitCensus.sourcesInSeveralModules`), so a
  project without shared sources pays nothing: quality-gate's own run is unchanged at about
  74 s. **This changes a verdict:** such projects that were failing on these findings now pass.

- **`appintents-readiness` no longer demands an attribute that does not exist.** It flagged every
  intent for lacking `@AssistantIntent`, `@AssistantEntity` or `@AssistantEnum`. Those are
  protocols (iOS 18), not macros, so no real code writes them as attributes: intents that had
  correctly adopted `@AppIntent(schema:)` were flagged anyway, and the suggested fix did not
  compile. Detection now accepts `@AppIntent(...)`, `@AppEntity(...)`, `@AppEnum(...)` and
  conformance to the protocols (`AssistantIntent`, `ToolIntent`, `AssistantEntity`,
  `AssistantEnum`). The old attribute spelling is still accepted, so no file is newly flagged.
- **`appintent-no-assistant-schema` now asks for a route to Siri, not for a schema.** A custom
  action can take the tool trait, `@AppIntent(.tool)`, introduced by the Siri AI Developer
  Preview; a schema is preferred where one fits. `WidgetConfigurationIntent` conformers and
  intents with no `perform()` are exempt, as Apple says they are not tools. Rule IDs are
  unchanged, so existing configuration keeps working.
- **`appintent-entity-not-assistant` and `appintent-enum-not-assistant` are notes, not
  warnings.** Apple makes schemas optional, and a custom entity reaches Siri through its
  descriptions and Spotlight. **This changes a verdict:** projects that were failing `--strict`
  on these two rules now pass.

### Added

- **`appintents:exempt <surface> — <reason>` lets an intent decline Siri, Shortcuts or MCP.**
  The surface is `siri`, `shortcuts` or `mcp`. A marker with a reason silences the finding and
  is recorded in the override report, in the same form as `stochastic:exempt`; one with no reason
  does not count and is reported as `appintent.exempt-no-justification`, and an unknown surface
  as `appintent.exempt-unknown-surface`. Only `siri` has a rule to answer today
  (`appintent-no-assistant-schema`); `shortcuts` and `mcp` are accepted so the syntax will not
  change when theirs arrive.

## [3.7.0] - 2026-11-03

### Fixed

- **`hig-auditor` no longer audits a watchOS, tvOS or visionOS file against macOS rules.** A
  SwiftUI file says nothing about its platform, and a repository with no root `Package.swift`
  (an Xcode project) fell back to every platform, so a watch-only `App` was asked for a macOS
  `Settings` scene and menu `.commands`; the only way to a clean gate was dead `#if os(macOS)`
  code. Platforms are now read from the project: `XcodeProjectPlatforms` parses each
  `project.pbxproj` and gives a file the union of the platforms of the targets that compile it
  (`SUPPORTED_PLATFORMS`, else `SDKROOT`, narrowed by `TARGETED_DEVICE_FAMILY`, plus Mac
  Catalyst), including Xcode 16 synchronized folders and their exception sets. Precedence is
  the `platforms:` override, then target membership, then source markers, then `Package.swift`.
  It applies to **every** visitor, not only `App` structs. A file no target compiles, or one
  whose target cannot be resolved, behaves as before, and a `hig-auditor.platform-source` note
  says how many files were resolved. Design: `AWatchAppIsNotAMacApp.md`.
- **`import UIKit` and `UIApplicationDelegateAdaptor` no longer mean iOS-only.** tvOS and
  visionOS import UIKit too; they now yield iOS, iPadOS, tvOS and visionOS. `import TVUIKit`
  and `import TVServices` are new tvOS markers.

- **`xcode-build` no longer rewrites a package's `Package.resolved`.** `xcodebuild` builds with
  default traits only, so for a package with traits it re-resolved and wrote back only the pins
  the default build needs: SwiftKeychain's 29 pins became 2, and `dependency-audit` then failed
  on a file the gate itself had changed. Earlier runs passed only because `dependency-audit`
  replayed a cached result. For a bare package with a `Package.resolved`, every `xcodebuild`
  launch (`-list`, `-showBuildSettings`, `build`) now passes
  `-onlyUsePackageVersionsFromResolvedFile`. Without the file, or for an Xcode project or
  workspace, nothing changes. `ResolvedFileTests` cover each case.

### Added

- **`traits:` — the SwiftPM package traits every build runs with.** SwiftKeychain puts its
  adapters behind traits that are off by default, and SwiftPM does not even resolve a
  dependency only a disabled trait uses, so `build`, `test`, the index and DocC compiled the
  package with those adapters missing and reported on what was left. `traits: [OAuth, CLIAuth]`
  is now passed as `--traits OAuth,CLIAuth` to every SwiftPM invocation that builds the package:
  `build`, `test` (the suite and stress re-runs), both index builds, `doc-lint`'s
  `swift package generate-documentation`, and `swift-version`'s verification build. One trait set
  for all of them, because SwiftPM keeps one build directory per configuration, not per trait set,
  and two checkers asking for different traits rebuild each other's products. Absent or empty, no
  flag is passed and nothing changes. Naming traits replaces the package's defaults, as on
  SwiftPM's command line; `defaults` in the list keeps them. A name that is empty or contains a
  comma or whitespace is refused, since SwiftPM would read it as something else.
  - Caches: the result cache was already salted with the whole configuration, so `test`,
    `doc-lint`, `doc-comment-code` and the index-backed checkers miss when the traits change.
    `build` keeps no result cache. The index stores record which traits built them
    (`.build/index-build/.traits-<store>`); a store current by its dates but built with other
    traits is rebuilt, and under `--no-index-build` is not offered. The flip detector's package
    fingerprint includes the traits, so a trait change is not a "scheduler-dependent flip".
  - `doc-lint`: the flag goes before `generate-documentation`. After it, SwiftPM hands it to the
    plugin as a plugin argument and builds with the defaults (measured on 6.4). Also measured: on
    6.4 the plugin's symbol-graph extraction compiles every trait the package defines, whatever
    `--traits` says, so DocC already saw trait-gated code; the flag keeps the plugin's own builds
    in step with the rest.
  - `dependency-audit` counts only the dependencies the configured traits reach. SwiftKeychain's
    Package.resolved correctly held two pins for three declared dependencies and was reported
    out of sync. A dependency is left out only when every use of it is a
    `.product(…, condition: .when(traits:))` whose traits are all off.
  - `doc-comment-code` needed no change of its own: it compiles fences against the modules
    `build` leaves in `.build/debug`, and those now include the trait-gated code.
  - Not added: an "all traits" form (`--enable-all-traits`). SwiftPM does not enforce that traits
    are additive, so the union can be a build no consumer can ask for, and it would let a trait
    added to `Package.swift` change every checker's build with no line in `.quality-gate.yml`.
  - Left alone: `swift package describe` (`unreachable`) does not build, and its target list does
    not depend on traits. `doc-code` and `doc-comment-code` call `swiftc` directly against built
    modules. `xcode-build` runs `xcodebuild`, which has no `--traits`.
  - Supported on SwiftPM 6.1 and later, which is when traits shipped; `--traits` is in
    `swift build|test|package --help` on 6.3.3 and 6.4 here.

### Fixed

- **Index checkers could read a store a peer was still building.** `StoreLocator.ensureFresh`
  checked freshness before taking the index-build lock, and a store being written looks fresh
  early: its directory is newer than the sources, and a `*Tests` unit appears with the first test
  file. Checkers run concurrently and share one session per store, so the first to open it fixed
  a partial census for all of them. SwiftCLIKit's scheduled CI (run 40495514023) read 455 source
  units where the finished build had 500, and `unreachable` reported `KeyQueue.tryNext()`, whose
  only caller was in `SwiftCLIKitSSH`, a module not yet indexed. The push run on the same commit
  passed. The lock is now held for the whole decision, on the swiftbuild path too.
  `--no-index-build` still takes no lock and writes nothing into the project.
  - Not done: refusing when a project source has no unit at all. The census reports only sources
    with a stale unit and no current one. A "no unit" barrier would also catch files that are
    never indexed on purpose (`Package.swift`, a target's `exclude:` paths, and tests when the
    index build falls back to sources only), and refusing to run there is worse than reading.

### Removed

- **`scripts/bundle-dashboard-app.sh`.** It built a product, the dashboard app, that this package no
  longer has: the dashboard moved to
  [`dashboard-package`](https://github.com/jpurnell/dashboard-package), whose
  `scripts/bundle-app.sh` and `scripts/install-app.sh` now build and install `IJS Dashboard.app`
  (same bundle id, name and icon). Nothing else referenced it.

## [3.6.0] - 2026-10-26

### Changed

- **`fail-on-findings` defaults to `true`.** A gate that reports failures now fails the job
  unless the caller opts out. It shipped `false` for a day (PR #54) so the crash fix and a
  fleet-wide change of verdict did not land together; the owner's decision on 2026-10-21 was
  that a gate whose failures stay green is the defect being fixed, so off is not a default.
  Audit-only callers can pass `fail-on-findings: false`.

### Fixed

- **`doc-code` and `doc-comment-code` now find generated modulemaps behind SwiftPM's
  `.build/debug` symlink.** SwiftPM's classic build leaves `.build/debug` as a symlink to
  `.build/<triple>/debug`, and Foundation lists through it differently per platform: macOS
  throws "Not a directory", Linux returns a listing without the entries and no error. The
  helper got nothing either way, so every generated
  modulemap — `CNIOAtomics` among them — went missing, and each fence that imported a module
  depending on one stopped at `missing required module`. swift-cli-kit's nightly failed on
  six SSH fences this way on the Swift 6.3.3 CI image, while the Swift Build layout used by
  6.4 has no symlink and passed. Reproduced locally with `swift build --build-system native`.
  The link is now resolved before listing, so neither platform's behaviour matters. (The
  first fix only caught macOS's throw; Linux CI failed its regression test after merge.)


- **A fresh index store that holds no tests is no longer trusted.** On the dedicated-store
  path (toolchains below 6.4, which is what hosted CI runs), `needsRebuild` judged a store
  fresh by file time alone. A library-only store newer than the sources was therefore handed
  to `unreachable`, which refuses to run on an index with no test units — BusinessMathExcel's
  2026-10-22 nightly failed this way (573 units, 41 s, against 1437 units and 156 s on two
  diagnostic runs of the same code). The swiftbuild path already checked test coverage; the
  dedicated one now does too. A package whose tests never reach the index (they do not
  compile, or are not named `…Tests`) is rebuilt once and then recorded in
  `.build/index-build/.test-coverage-attempted`, so the check cannot become a rebuild on every
  run; a source change makes the store stale and asks again. The producer of the test-less
  store in the failing run is still unidentified. Proposal: `FreshStoreWithoutTests.md` in
  the companion repository.


- **On Linux, checkers could pass a project whose `Sources/` they never read.** Foundation's
  directory enumerator on Linux is built on glibc `fts` with `FTS_NOSTAT`, which counts a
  directory's subdirectories from its link count when the walk opens and assumes the rest are
  files. The gate creates `.build/quality-gate-cache` part-way through every run, while other
  checkers are walking the same root, so a walk opened just before that lost `Sources/`: the
  directory was yielded, never entered, and no error was raised. The visible symptom was
  `SuppressionReportingAcceptanceTests` failing intermittently on Linux · Swift 6.4 because
  `recursion` had not seen the file holding the finding. The cause was established in steps. A
  probe that opens a walk, creates one directory and then iterates truncated 39 of 50 walks on
  Swift 6.4 and 18 of 50 on 6.2, and 0 of 50 on macOS. The same Foundation calls under heavy
  concurrent load, without that directory, truncated none of 76,800. Every recursive walk now
  goes through `FileTreeWalker` in `QualityGateCore`. It lists each directory with
  `contentsOfDirectory(atPath:)` (`readdir`) as it enters it and classifies each entry with
  `lstat`. A directory that exists but cannot be opened is recorded and logged rather than
  dropped; one that does not exist walks as empty, as checkers probe `Sources`, `Source` and
  `src` in turn. All 47 call sites across 30 files moved, and a house rule,
  `house.raw-directory-enumerator`, fails the gate on a new `FileManager.enumerator`,
  `subpaths(atPath:)` or `subpathsOfDirectory(atPath:)` under `Sources/` or `Tests/`. A test
  can't catch a reintroduction, because the walk only truncates on Linux. Side effects of the
  move:
  - Walks yield siblings in sorted order. Where duplicates resolve first-wins (DocLinter's
    declared types, the checker-table generator), the winner is now fixed instead of
    following the filesystem's order.
  - `DocCommentCodeAuditor` walks every source-root spelling. It used to take the first that
    produced an enumerator, which was always `Sources/` because Foundation returns one for a
    missing directory. A `Source/` or `src/` layout got an empty module map.
  - `disk-clean` no longer collects a *symbolic link* named like a build directory for
    deletion. Only real directories qualify.
  - `gpu-safety`'s coverage line counts directories it could not open.
- **The reusable workflow reported success when the gate never ran.** Three faults, each hiding
  the other:
  - *The cache held the binary without its resource bundles.* `Bundle.module` falls back to
    the absolute path the gate was built at, so a cache miss found its bundles in
    `/tmp/quality-gate-swift/.build` by accident; every cache hit crashed on the first
    resource read (`DependencyAdvisory/resource_bundle_accessor.swift:12: Fatal error: could
    not load resource bundle`, exit 133). The install now lives in `~/.quality-gate/bin` with
    every bundle the build wrote, the cache holds that directory under a `v2` key, and a new
    *Verify the install* step checks a restored cache against the bundle manifest written at
    build time. The self-hosted install copies its bundles too.
  - *The run step discarded the exit status* (`quality-gate $ARGS || echo "exit_code=$?"`,
    an output nothing read) from 2026-06-07 on, so findings, configuration errors and crashes
    all finished green. An exit other than 0 or 1 — the gate not completing — now fails the
    job unconditionally. Exit 1 (failures reported) raises a warning annotation, and fails
    the job when the new `fail-on-findings` input is `true` (the default since the next change).
  - *The canary could not see either fault.* It called `@main`, so a workflow change was
    canaried only after it reached every consumer, and it ran once per push, which is always
    a cache miss. It now calls `./`, runs on pull requests that touch the workflow, and a
    second job restores the first job's cache and runs `dependency-advisory`, the checker
    that crashed.

- **The memory builder's project profile named the wrong project** whenever `Package.swift`
  declared a target above `Package(`. It took the first `name: "..."` in the file, so
  swift-oauth — which binds its `CSQLite` system library to a `let` first — was profiled as
  "CSQLite", and every regeneration restored the wrong name over a hand correction. The name is
  now read from `Package(name:)`.
- **The pre-push hook let a commit that changes no files through.** In jpurnell.github.io,
  "Add ORCID references" (`5afd06c`) was pushed, passed the gate, and deployed while its edits
  sat in a stash left by a stash-and-rebase, so the site did not change and the push looked like
  it had failed. The hook now reads the ref list git hands it and refuses any non-merge commit
  that touches no files. On a new branch it checks only commits no remote-tracking branch
  already has, so older empty commits never block a push. It still drains stdin before deciding,
  so the SIGPIPE fix stands. Covered by `scripts/test-install-hooks.sh`. Re-run
  `scripts/install-hooks.sh` in each repo to pick it up.

## [3.5.0] - 2026-10-12

Eight entries below were written under `## [Unreleased]` and are moved here, because they
shipped in 3.5.0 and its notes said otherwise for a fortnight. The cause was a CHANGELOG
conflict resolved on 2026-10-12 by keeping both sides of the merge: the content landed above
the `## [3.5.0]` heading instead of below it, and the resolution was reported as having put
both sides under the same section. It had not. Recorded rather than silently reattributed,
because a release whose notes omit its own headline feature is exactly the drift this
project's `doc-generated` and `status` checkers exist to catch, and neither of them reads
prose.

### Added

- **Acknowledgements are not suppressions, and the gate now reports which is which.** A
  survey of the portfolio on 2026-10-09 found that 18 code sites constructed an override
  record, while roughly 771 live markers silenced a finding and left no trace in
  `--format json`; that configuration `overrides:` set to `off` removed findings with a bare
  `return nil`; and that the docs said markers were "recorded, not silent". In June a commit
  titled *"Eliminate all override records"* had made the logging and concurrency checkers
  "suppress silently … Overrides are now zero across all checkers" — the count was driven to
  zero by no longer counting. This puts the count back, and makes it say something.
  - **Every form that silences or lowers a finding records it**, with the rule, the finding's
    file and line, the marker's line, the form, and the reason as written. Newly recording:
    `// SAFETY:` (and any `safetyExemptions` pattern) in `safety`; `// Justification:` in
    `concurrency`, on a trap under `trapPolicy`, and on `stochastic-unseeded-test-call`;
    `// silent:` and `// logging:`; `// recursion:safe`; `// process-safety:disable`;
    `// Unbounded:`; `lifecycle:exempt`; `stochastic:exempt`; `// LIVE:`; and the `context`
    annotations `// CONSENT:`, `// ANALYTICS:`, `// REVIEWED:`, `// DISCLOSURE:`. The forms
    that already recorded (`// SECURITY:`, `// fp-safety:disable`, `// fallback-justified:`,
    `// TEST-QUALITY:`, `HIG-EXEMPT:`, `// idiom:exempt` and the rest) now say what they are.
  - **A marker is recorded only where it silenced something.** One beside a `try?` on the
    allow-list, a logger call that is already annotated, a guarded recursion or an overloaded
    signature records nothing — so a marker missing from the list is a decorative one.
  - **Each record is `acknowledged` or `suppressed`.** Acknowledged means the reason was
    validated: at least eight words, not a stock phrase, not the sentence already written on
    another marker in the same file. `// SECURITY:`, the validated `// Justification:` forms
    and `dependencyAudit.acknowledgedAdvisories` are acknowledged by construction, because
    their checkers refuse a reason that fails. Every other inline form has its reason judged
    by the same rules, so `// silent: best effort` is a suppression and a `// silent:` that
    says why is an acknowledgement. Configuration is always a suppression.
  - **Configuration records too.** An `overrides:` entry that lowers or removes a finding
    (`off`, `info`, `warning` on an error) and a `vendorPaths` demotion are recorded per
    finding. `excludePatterns` (with the number of `.swift` files it matched),
    `enabledCheckers` / `excludedCheckers`, `logging.projectType` and 27 per-checker allow and
    exempt lists are listed as *Exclusions in force* — what they hid is not counted, because
    it is not known without doing the work they skip. A test reflects over the schema so a
    new exclusion-shaped key cannot be added without being reported or explicitly declined;
    it caught three `temporalDeterminism` keys the hand-written list had missed.
  - **The summaries carry the totals.** The terminal prints `Silenced findings: N
    acknowledged (reason validated) · M suppressed (not validated) · K baselined`, by form and
    by checker. `--format json` has the same under `summary.suppressions` and lists every
    record under each result's `suppressions`. The published `overrides` array is still
    emitted, with the record carried as a readable prefix on `justification`.
  - **A cache replay reports the same totals.** `markReplayed` rebuilt a result from four of
    its six fields; `overrides` and `complianceRecords` were the two it dropped, so the run
    that filled the cache listed every marker and every replay of it listed none.
- **`suppressions: note | warn | error`.** The default is `note`: suppressions are counted
  and listed and **nothing new gates** — the portfolio held about a thousand unvalidated
  markers on the day this was written, and turning every one into a warning on one deploy
  would have reddened nearly every repository at once. A repository sets `warn` (each
  suppression is a `gate.unvalidated-suppression` warning, gating under `--strict`) or
  `error` once its suppressed count is zero, and a new bare marker is a finding from then
  on. The ratchet runs after `overrides:` and the baseline, so neither can switch it off.

### Changed

- **A `.quality-gate.yml` that cannot be read stops the run.** Exit 1, the file named, the
  decoder's complaint quoted with the key it is about, and `Nothing was run.` It used to be
  replaced by the built-in defaults with a log line visible only under `--verbose`, so every
  exclusion, allow-list and threshold in the file silently became a default and the run
  printed PASSED over a policy the repository had not chosen. This is how a refused
  `budgets:` entry and a rejected path value already behaved. **An unknown top-level key is
  still a warning that names it**, not a stop: the file decoded and the key was merely not
  applied. Checked against the 98 configuration files in the portfolio before this landed:
  none stops; two (`Embedded/weather-station`, `Tools/TextPackage`) warn, as they already did,
  on `checkers` and `exclude`.
- **What the judgement corpus is sent does not change in this release.** Every newly
  recording form is marked report-only and is not forwarded; forms that recorded before are
  forwarded as plain overrides, without the record's prefix. The corpus turns each override
  into a calibration record and deducts from a repository's consistency score for a rule
  carrying two or more, so forwarding a thousand newly visible markers would have moved
  scores and filled review queues for a change in reporting. Whether to forward them is a
  decision about the corpus, and one switch here when it is made
  (`SuppressionRecord.forwardedToCorpus`).
- **`hasAdjacentLogging` is asked before the `// silent:` marker.** No finding changes; a
  marker beside a `try?` whose error is logged two lines away is simply not credited with
  silencing it.

### Fixed

- **`OverrideProcessor` kept only four of a diagnostic's fields when it changed a severity**,
  dropping `origin` and `endLine`, and dropped a result's `complianceRecords` altogether.
- **The guide documented `overrides:` in a shape that never decoded** — a list of
  `ruleId:` / `severity:` pairs where the schema is a mapping from rule id to severity. A
  file written from that example was, until this release, silently replaced by defaults.
- **Documentation that contradicted the code**: `logging.projectType` ("any other value
  enables all rules" — `cli` skips two rules and anything unrecognised skips the auditor);
  `// recursion:safe` ("the auditor has no inline suppression comment"); `// silent:` and
  `// logging:` ("records a `DiagnosticOverride`" — they had not since June); `HIG-EXEMPT:`,
  which was not documented anywhere.

- **Four rules stop reporting what they were not written about, `// TIMING:` does what its
  documentation says, and the baseline ledger stops publishing where its author keeps their
  checkouts.** Eleven surveyed false positives across
  four repositories, each carrying a marker or a config override to say the finding was wrong;
  with the marker removed, the deployed gate reports all eleven and this one reports none.
  Across 67 portfolio repositories the same three checkers (`safety`, `logging`,
  `hig-auditor`) differ from the deployed binary in these four rules and nowhere else, and
  nothing new is reported.
  - **`security.path-traversal`: a generated identifier inside a file-name literal is nobody's
    choice.** `"oauth-migration-\(UUID().uuidString).sqlite"` was a chosen segment, because the
    carve-out for `UUID().uuidString` covered it only as the whole segment and any literal
    with an interpolation was "not a literal". Every hole must be generated — `UUID()` and what
    is read off it, `globallyUniqueString`, `processIdentifier`. A parameter or a stored
    property in the literal is reported as before, alone or beside a `UUID()`, and so is
    `UUID(uuidString: input)`. 3 sites, swift-oauth. The carve-out itself is also narrower
    than it was: it read `text.hasPrefix("UUID()")`, so `UUID().uuidString + name` and
    `UUID().uuidString.appending(name)` passed as generated and took the name with them. It
    is decided on the expression's shape now — a chain read off `UUID()`,
    `globallyUniqueString` or `processIdentifier`, through properties and methods given
    nothing but literals, optionally inside `String(…)` — and those two are reported. No
    portfolio repository had one.
  - **`security.hardcoded-secret`: a literal has to contain something.** `var bearerToken = ""`
    is the absence of a credential; `"\(client.clientId):\(clientSecret)"` is two values from
    elsewhere and a colon. Neither is reported. The second shape is narrow: every character
    outside the interpolations must be punctuation, a symbol or whitespace. One letter or
    digit of static text and the literal is reported as before — `"Bearer \(value)"` included —
    and a literal with no interpolation is reported unless it is empty. 2 surveyed sites
    (SwiftMCPClient, swift-oauth); 12 more disappear in `HostAppB/reference/ShipSwift`, all
    `@State private var password = ""` form fields.
  - **`hig.navigation-pattern`: only a `NavigationStack` that hosts navigation.** It reported
    every stack in a `body` outside an `if`/`switch`. A sheet uses one for a title bar and a
    toolbar and pushes nothing. A stack is now reported when it takes a `path:`, when its
    expression (modifiers included) names `NavigationLink` or `navigationDestination`, or when
    it names a type or a helper member that does — found across the project and followed to a
    fixed point (`NavigationHostIndex`), so the stack wrapping `TastingPreviewRow` is still
    reported for the link inside the row, in whichever file the row or the extension lives.
    Matching is by identifier and errs towards reporting. **What it cannot see** is a view
    from another package that pushes: a stack whose only content is one is read as chrome.
    3 surveyed sites, SampleApp 4, whose four stacks that do push are reported as before.
    61 more disappear in `HostAppB/reference/ShipSwift`: 24 `#Preview` wrappers, 4 tab roots
    holding a placeholder, 33 demo and control panels; none names a link, a destination, a
    path, or a type that does. Five existing fixtures were `NavigationStack { List { Text } }`
    and now carry a `NavigationLink`, since a stack that pushes nothing is no longer the case
    they test.
  - **`logging.catch-without-logging`: an error handed to whoever is waiting is not swallowed.**
    Accepted, by following the caught error's own name: written to stderr
    (`FileHandle.standardError.write(Data("…\(error)".utf8))`, `fputs(…, stderr)`,
    `print(…, to: &standardError)`); passed to a call when the body's last statement does not
    return (`print("failed: \(error)")` then `exit(1)`); or carried by **every** exit
    (`return "Invalid pattern: \(error.localizedDescription)"`, `return .failure(error)`).
    Still reported: `catch { exit(1) }`; a fixed string to stderr; the error printed to stdout
    by code that carries on; a default returned without the error; one exit of several that
    drops it, a body that can fall off its end, a `break` or `continue`; a pattern that binds
    nothing (`catch is CancellationError`); and `.error(.value)`, where `error` is somebody's
    case name. 3 surveyed sites, SwiftCLIKit, hidden there by a repo-wide severity override;
    1 more in viewer-app (`err("stream error: \(error.localizedDescription)")`, `exit(1)`).
    One existing fixture changed: `return Result.failure(error)` was asserted *reported*, to
    show `.failure(` is no logger; it carries the error and is accepted now, so that test
    returns `Result.failure(ParseError.unreadable)` instead and makes the same point.
  - **`// TIMING:` on an assertion enrols the test in stress runs, as documented.**
    `TemporalScan` says the marker "exempts the assertion rule — and enrolls the test in
    vigil's stress runs". Only the first was true: the temporal rule honours the marker on
    the assertion's line or the line above, and the scanner behind stress mode read only the
    comment above the test *function*. So the marker written where the rule asks for it
    silenced the warning and stressed nothing — which is every use of it in the portfolio
    outside swift-vigil's own tests and two in SwiftIdentity: about 51 assertion-level markers
    in 8 repositories, SignalKit's teardown-liveness bounds among them. `TestRunner` now reads
    that position too (`AssertionTimingScanner`), exactly as wide as the exemption: a comment
    on an `#expect`, `#require` or `XCTAssert…` line, or the line directly above, in a test
    function. The same text on any other statement, in a string, or in a helper enrols
    nothing — the shape swift-vigil pins as untagged stays untagged. No effect unless
    `stress.runs > 1`. `vigil stress` uses VigilKit's scanner and still does not see it.
  - **`adopt` writes repo-relative paths; `quality-gate relativize-baseline` rewrites a ledger
    that has absolute ones.** The ledger is committed, and every record carried
    `/Users/<name>/…`. The path was never part of a match — the key is the rule and a hash of
    the rule and the flagged line's text — so nothing that decides coverage changes: an
    absolute-path ledger matches exactly as it did, from any checkout, and so does a relative
    one. `relativize-baseline` resolves each absolute path against this root, then by the
    longest trailing run of components that names a file here (which also reveals the root
    the ledger was recorded at, for files since deleted), and leaves what neither accounts for
    absolute, listed, with exit 1. Run on copies of three real ledgers: SwiftCLIKit 20
    records, BusinessMath 61, SwiftExcelFunctions 80 — every path rewritten, no `/Users/` left,
    every other line of each file byte-identical, and the `fallback` checker's baselined
    findings 22, 68 and 92 before and after. `--preview` reports without writing, and
    `--dry-run` does too: the root command owns that flag, a subcommand's copy of it is never
    set, and the first build of this command rewrote three scratch ledgers on a "dry run"
    before an acceptance test was written for it.
- **`fallback` reads a bound where it was written, a call however it is spelled, and only the
  files a target compiles.** A survey of 67 repositories on 2026-10-09 classified every
  `fallback` finding the portfolio carries. 35 were false positives of four kinds, and one
  mechanism was hiding real ones. Measured over the same copies with the deployed binary and
  this one, `--check fallback` alone: 242 findings before, 180 after — 65 cleared, 3 new — and
  every one of the 114 surveyed real defects still reported.
  - **A module-qualified call is the bare call.** `Swift.min(a, b)` evaluated to nothing known,
    because only a bare `min` was read as carrying its arguments. The local it was bound to
    took no type, and no conversion downstream of it was ever examined: SwiftCLIKit's
    `ProgressBarLayout` computes `Swift.min(Swift.max(current / total, 0.0), 1.0)` and converts
    `Int(ratio * 100)`, which traps on a NaN `current` and was never reported. It is now, as
    are `Swift.abs`, `Foundation.floor` and the rest of the passthrough set. **This turns three
    green repositories red by one finding each** — SwiftCLIKit (`ProgressBarLayout.swift:37`),
    BusinessMath (`SimulatedAnnealing.swift:426`) and SwiftExcelFunctions
    (`BuiltinDiscountSecurities.swift:262`, a clamp that answers `0` for a NaN instalment).
  - **A bound is followed to the value computed from what it bounded.** `guard k >= 0, k <= 1`,
    then `let rank = k * Double(n - 1)` and `Int(rank)`, was reported because `rank` was never
    itself checked. A `let` declared once in the body is now read through sums, differences
    and products of bounded operands, division by a nonzero literal, rounding, `abs`, a
    remainder by a literal, and `min` / `max` — the last with the rule that makes them
    treacherous, that each returns its first argument when either is a NaN. A lone quotient of
    two values guarded at or above zero is at least zero, and `isFinite` on the local it is
    bound to supplies the rest. A `var`, a name bound twice, `min(x, .infinity)` and
    `min(x, .greatestFiniteMagnitude)` carry nothing.
  - **`guard namedRange.contains(x)` bounds `x`** when the name is a `let` holding a range
    between two numeric literals — in the same file, or as `Type.member` anywhere in the
    project, provided no file declares that member name as anything else. A local constant
    range bounds only within the body that declares it. Nine sites in
    SwiftExcelFunctions test against `static let degreesOfFreedomRange: Range<Double> = 1..<1e10`,
    five of them from another file.
  - **`Swift.abs(x) < limit` is a magnitude bound**, as `abs(x) < limit` always was. This one
    is in the fact collector `fp-division-unguarded` shares, so `guard Swift.abs(d) > 0` now
    answers for a divisor too.
  - **A constant built from literals is a number.** Dividing by `Config.pollInterval` is not a
    new source of NaN when every declaration of `pollInterval` in the file is a `let` holding a
    nonzero literal, and `pageSize.width` is finite when `pageSize` is
    `CGSize(width: 612, height: 792)`.
  - **A condition asserts its bound inside its own arm.** `cappedTail > 0 ? Int(cappedTail) : 0`
    and `if x < limit { … Int(x) … }`. Not in the `else`, not across a closure, and not for a
    value the arm writes to before it converts it.
  - **A guard on a value computed from an operand excludes a NaN in the operand.**
    `let span = upper - lower; guard span > 0` refuses a NaN in either, so the clamp below it
    cannot be handed one. Only through arithmetic that carries a NaN: a local built with `min`,
    `max`, a ternary or `??` proves nothing about what went in. And only for the operand the
    `let` saw: a closure parameter of the same name is another value.
  - **A collection tested whole answers for its elements.** `guard xs.allSatisfy({ !$0.isNaN })`
    — or `{ $0.isFinite }`, or `\.isFinite`, or a filtered copy — covers `for x in xs`,
    `xs.enumerated()` and `xs[i]`. `isFinite` on every element is still only `isFinite`: a
    conversion of one needs a bound. The proof is of that collection and that loop: a
    collection in a local `var` is not covered, and a loop's element is covered inside its own
    body only, so a second `for x in others` reusing the name is still reported.
  - **A trailing `else` that hands the value on is not answering for it.** A clamp ladder ending
    `else { clamped = p }`, or a payoff ending `else { return -(spot - strike) }`, passes a NaN
    to its caller as a NaN. `else { return 0 }` is still reported, as is any chain with no
    `else`, and any `else` of more than one statement. A chain inside `if x.isInfinite { … }` is no longer reported either: both
    infinities compare. In the `else` of that `if`, where a NaN arrives, it still is.
  - **Only files a target may compile are audited.** BusinessMath keeps reference scripts under
    `project/reference/`, one of them a Markdown code fence saved as `.swift`; eight findings in
    them were baselined as though they shipped. With a `Package.swift`, a file outside
    `Sources`, `Source`, `src`, `srcs`, `Tests`, `Plugins`, every target's explicit `path:` and
    every directory holding an `.xcodeproj` or `.xcworkspace` is not audited, and the coverage
    note counts them: `· 14 .swift files outside any SwiftPM target not audited`. **The scope
    errs towards reading.** With no manifest — an Xcode-only project — every file is audited
    as before; with a manifest whose target directories cannot all be read (a computed
    `path:`, a target rooted at or outside the package directory) every file is audited and
    the note says so. The manifest is parsed as text, never resolved or run, and every target
    declaration in it is read wherever it is written, because BusinessMath's own manifest
    builds `var targets` and appends to it. This is `fallback`'s scope alone; no other checker
    reads fewer files than it did.
  - **Not done, and still reported:** a bound established in a function that is called or an
    initialiser that refuses (`ClassifierEvaluation.swift:198`,
    `distributionDiscreteUniform.swift:99`); `x - Double(Int(x.rounded(.down)))` as a fraction
    of one (`ExcelDateFormat.swift:77`); a `var` stepped only by literals; and a divisor that
    comes from a computed property returning literals (ShelfApp `LabelSheetRenderer.swift:85`).
    Conversions of a value whose type is declared in another file are still not examined at
    all, which is most of what SwiftExcelFunctions leaves unreported; the coverage note's
    `integer conversions` count is the number to read a clean result against.

- **`fp-division-unguarded` reads a divisor that is not a plain name, and stops asking for a
  guard on one that cannot be zero.** A survey of the portfolio on 2026-10-09 found 103
  suppressed findings of this rule, in seven repositories, where the divisor was provably
  nonzero and the rule could not see it. With every `fp-safety:disable` marker removed from
  copies of those repositories, 99 of the 103 are no longer reported (BusinessMath 44 of 46,
  MathKit-UI 27 of 27, GameApp 12 of 12, MathKitPro 6 of 6, book-companion
  5 of 5, BioReadoutsKit 4 of 6, SignalKit 1 of 1), and all 46 findings the survey classified as
  real defects are still reported.
  - **A named constant is the literal it names.** A local `let`, a stored `let` with an
    initializer, a `static let` (by bare name, `Self.name` or `Type.name`, for a type declared
    in the file) and a file-scope `let` used outside any type. `var` and `static var` are not
    read, and a nearer declaration of the same name shadows a constant whatever it holds.
  - **Literal arithmetic is folded**, including `/` and shifts: `(365.25 / 12.0 * 86_400.0)`,
    `Double(UInt64(1) << 32)`. It has to be nonzero both as integers and as floating-point, so
    `(1 / 2)` and `(2.0 - 2.0)` are still reported.
  - **`.pi`, the integer maxima, `.greatestFiniteMagnitude` and `.ulpOfOne`** are nonzero.
  - **`max(x, 1)` through a `let`, and `Swift.max`.** `max(x, 0)` is still reported.
  - **Arithmetic on a value a guard dominates:** `n - 1` under `guard n > 1`, `count + 1`,
    `1.0 + exp(x)`, a loop index plus one, the bound of `for _ in 0..<n` inside the loop, and a
    product one of whose factors is at least one in magnitude (`6 * area`, `Double(n) * rate`).
  - **Guard shapes it did not read:** `if abs(x) < 1e-10 { throw … }` and its `else`,
    `guard !(abs(x) < eps)`, a threshold of `Swift.max(1, k)` or of a named constant,
    `guard !xs.isEmpty` reaching `let ys = xs.map { … }`, and `guard bond.isSchedulable` where
    the predicate is declared in the file on the type `bond` is written as.
  - **These shapes are held to dominance, not order.** The older guards count when the
    question was asked anywhere before the division. A bound that arithmetic is then done on
    has to hold where the division is, and nothing may have assigned, redeclared, passed
    `inout` or called an unknown method on the value in between.
- **`max(x, .leastNonzeroMagnitude)` is still reported, and is now tested as such.** So is
  `.leastNormalMagnitude`. The divisor is not zero and the quotient is infinite: the floor
  changes the spelling of the defect. Eighteen of the 103 sites carried one; they are cleared
  because the value under the `max` was already at least one, which makes the floor dead code.
  `max(x, .ulpOfOne)` is accepted — it is the epsilon this rule has always read as a threshold.
- **Four of the 103 are left reported on purpose.** Two divide by `Double(1 << 53)` in a package
  that declares `.watchOS(.v10)`. `Int` is 32 bits on arm64_32, the shift is zero there, and
  `swiftc -target arm64_32-apple-watchos10.0 -O` folds the divisor to `0.0` with no diagnostic.
  An untyped shift is therefore read at 32 bits; `Double(UInt64(1) << 53)` is accepted. Two
  divide by a computed property of another value (`frequency.periodsPerYear`) whose every
  `return` is a nonzero literal: the property is found by name, and a name does not say which
  type's it is.
- **A product of two guarded floating-point values is still reported.** `guard a > 0, b > 0`
  does not make `a * b` nonzero: `1e-200 * 1e-200` underflows to zero.
- **A division is reported on the line of its operator.** It was reported at the first line of
  the expression it belongs to, so two divisions in one multi-line expression shared a line, and
  one marker silenced both. In BusinessMath's `SABRModel.swift` a marker reading "divisor is the
  literal 24" was silencing a division by `Double.pow(fk, oneBeta)` on the line below, while
  that line's own marker did nothing. **A `// fp-safety:disable` marker or a baseline entry on
  the first line of a multi-line expression has to move to the operator's line** when the
  operator is on a later one. Across the 69 portfolio repositories that is one marker
  (`SABRModel.swift:127`, which belongs on 128) and no baseline entry. A single-line division
  keeps its line and its marker; the reported column is now the operator's.
- **An alias is the declaration before the use** (`FallbackGuardFacts`, shared by
  `fp-division-unguarded` and `fallback.*`). `let n = xs.count` was kept in one dictionary per
  function body, last write wins. A second `let n = ys.count` in a closure of the same body
  replaced the first: a guard on `xs.count` stopped reaching `Double(n)`, and — the other way
  round — a guard on the later `n`'s value cleared a division by the earlier one's.

- **Ten values that were true where they were written.** Each was a few lines once found, and
  each hid behind a symptom pointing somewhere else. They are grouped together because they are
  one mistake, not ten — but the axis they varied along was not always the operating system, and
  guessing which axis it was cost more than any individual fix. Six vary by OS, one by the
  distribution's `git`, and three by the *build system*, which is not a platform at all — the
  last of those reproduces on macOS under `--build-system native -c release`, measured, so
  calling it a Linux limitation would have left it in place for every macOS user who passes that
  flag.
  - `doc-code` invoked a hardcoded `/usr/bin/xcrun` as the compiler. `Toolchain` resolved `swiftc`
    from `PATH` for the *flags* while the invocation still went through `xcrun`, so off Darwin
    every documentation checker failed before compiling anything — reported against the article,
    at line 1, as though the documentation were at fault.
  - `libIndexStore` was sought only as `.dylib`, in two separate resolvers.
    `UnreachableCodeAuditor` kept its own copy, so correcting the shared one fixed every
    index-backed checker except the one whose tests were failing.
  - `appendingPathComponent(_:)` is not a pure function off Darwin: corelibs-foundation stats the
    path and appends a trailing slash for an existing directory, so the same call returned a
    different URL before and after a `mkdir`.
  - `Logger` was used outside the `#if canImport(os)` guard that protected its import.
  - `CrossModuleFixture` imported `SwiftUI` and `Combine` and used `@objc` unguarded, so the
    fixture the checker builds could not compile — which presented as the index store being
    unavailable rather than as a fixture problem.
  - The compiler's diagnostic group arrives as an OSC 8 hyperlink on Darwin and a bare slug
    elsewhere, so `[#NoUsage]` and `[#no-usage]` are one finding. Both the printed and recorded
    paths canonicalise it now; normalising one of two values that exist to be compared broke the
    deduplication they were for.
  - A test asserted macOS `git`'s wording of a failure — `unable to read tree (<sha>)` — where
    Linux `git` says `reference is not a tree: <sha>` for the identical condition. It had been
    filed separately as an environmental fault for days. The environment was innocent: a
    third-party tool's prose had been pinned, which makes a Darwin-only test read as portable. It
    asserts exit 128 and the full revision now, which both gits satisfy.
  - `swiftbuild` names its configuration directory `Release-linux-x86_64` where Darwin says
    `Release`, and the output-file-map finder accepted a path component only when it *equalled*
    the configuration name. All 98 maps a Swift 6.4 Linux build writes were found by the walk and
    then discarded by the filter, so the checker reported "No output file map was found in the
    build directory" — accurate about what it could see, wrong about what was there. Eleven
    `WarmBuildTests` failures on 6.4 and none on 6.2, which uses the native build system.
  - The documented install was broken on Swift 6.4, in two different ways and corrected twice:
    the directory (`--show-bin-path`, because swiftbuild writes to `.build/out` and on Linux no
    `.build/release` symlink exists to hide it) and the bundle suffix, which follows the *build
    system* rather than the platform — native writes `.resources`, swiftbuild writes `.bundle`,
    on Linux as on macOS. An instruction naming either suffix is wrong on one of the two
    supported toolchains. The README's *GitHub Actions* example carried the same literal and
    would have failed the same way inside a user's workflow.
  - The native build system writes one `<Module>.dia` under whole-module compilation while its
    output file map goes on naming per-file records that are never created — and never names the
    record it wrote. Units pointed at absent files and a warning present on the cold run was
    reported as unverified on the warm one. The map cannot be used to tell the modes apart: the
    debug and release maps are the same shape and only the filesystem differs, so the premise
    that the choice could be made "from the map, rather than by looking for whichever file
    exists" was true of swiftbuild's maps and never of native's.

- **The scripts that put the tool on a machine were installing it wrong.** `deploy-local.sh`
  copied `quality-gate-swift_*.bundle` — this package's own bundles and nothing else, 40 of 45.
  The five it skipped belong to CorpusKit, VigilKit, Crypto, BusinessMath and SwiftDeterminism,
  which is the wrong five: a prefix filter cannot distinguish "not ours" from "not needed", and a
  dependency's bundle is precisely the one whose absence crashes code the user did not write. It
  copies every bundle now and compares installed against built, refusing a partial install.
  `install-hooks.sh` composed `<toplevel>/.git/hooks`, which in a worktree is a *file* — so it
  died in every worktree, which is where all the work happens, and the installed hook stayed at a
  version predating both the `QG_BIN` override and the cache warming. A hook that honours an
  override only where nobody stands does not honour it.

- **A released artifact that crashed on any checker reading its resources.** `scripts/release.sh`
  packaged `quality-gate` alone, and SwiftPM resolves bundles relative to the executable, so the
  published tarball died with `Fatal error: unable to find bundle named
  quality-gate-swift_ControlMapping`. `--check safety` works without them, which is how it
  survived. The script packages every bundle now, then unpacks the result elsewhere and runs a
  resource-reading checker before publishing.

- **The README's install steps, executed for the first time.** They worked, and copied 40 of 44
  resource bundles — on both platforms. The four left behind are not needed by the command the
  README gives, so the shortfall passed as success. The smoke test asserts the counts match now
  rather than printing them.

- **`release.sh` reconciles the tag prefix and refuses a stale version literal.** Tags carry a
  `v` and CHANGELOG sections do not, so its own precondition could not pass whichever form was
  given. It compares the literal in `QualityGateCLI.swift` to the release being built, because
  `release-readiness` checks CHANGELOG-against-tag parity without ever reading it — which is how
  the binary reported 3.4.0 through a day of deploys past that tag.

- **The git hooks warm the build and test caches before invoking the gate**, so a budget bounds
  how long a check runs rather than how long 120 targets take to compile. They resolve
  `quality-gate` through `PATH` too: anywhere other than one machine the hook found nothing at
  its hardcoded path, printed "skipping" and exited 0 — so a repository with hooks installed was
  not gated, and said so only in a line nobody reads.

- **One test was 65% of the suite and asserted a tautology.** `ComplexityAnalyzer`'s advisory
  test built a bare `Configuration()`, whose root falls back to the working directory, so it ran
  the analyzer over all 659 files here — 667 seconds — to assert that an advisory checker is
  advisory. Over a tree that may hold nothing complex, `.passed` is also what an analyzer that
  found nothing returns, so it held either way. Scoped to a fixture built to score badly, it
  asserts findings *and* a passing status. `MemoryLifecycleGuard` had the same shape, including an
  unfalsifiable `.passed || .warning`. Suite: 1028s to 453s.
- **`xctest-import --fix` writes code that builds, and that this gate accepts.** Used on two
  real suites (SongTool, 16 files and 72 tests; BusinessMathExcel, 50 files and 572), its
  output did not compile in four ways, traded 50 `xctest-import` errors for 84
  `weak-assertion` warnings, and declined 12 files with "12 diagnostic(s) require manual
  intervention" and nothing else. Run again from the pre-migration commits with this change:
  SongTool converts 16 of 16, builds, passes its 72 tests and passes `test-quality` with no
  hand edit; BusinessMathExcel converts 41 of 50, builds, and runs 495 Swift Testing tests
  beside the 77 XCTest ones in the 9 files it declines, each with its reason.
  - **A file is converted whole or not at all.** An `XCTSkip`, an expectation or a `measure`
    block used to be left in place while the rest of the file was rewritten. That file no
    longer imported XCTest, so it did not compile. Such a file is now left exactly as it was,
    and each construct is reported at its line with the reason.
  - **The converted text is audited before it is written.** Every per-file `test-quality`
    rule runs over it. A finding the original did not have stops the file, and is the reason
    given: `Converted, this file would be reported as missing-assertion: Test function
    'doesNotThrow' has no #expect or #require assertions. …` A finding the original already
    had is not the conversion's, and does not stop it.
  - **`XCTAssertNotNil(x)` is `_ = try #require(x)`**, not `#expect(x != nil)`, and the test
    gains `throws`. In a closure or a helper, where `throws` cannot be added without changing
    callers, the file is declined.
  - **A mutating call is bound first.** `XCTAssertTrue(q.next())` on a `var` became
    `#expect(q.next())`, which is "cannot use mutating member on immutable value". It is now
    `let next = q.next()` and `#expect(next)`; calls to its left are bound too, in order.
  - **An unwrap inside an assertion is bound first.** `XCTUnwrap(rows[XCTUnwrap(key)])` became
    `#require` inside `#require`, "recursive expansion of macro".
  - **A fallback is unwrapped, not asserted on.** `XCTAssertTrue((name ?? "").isEmpty)` became
    an `#expect` that `coalesced-assertion` reports. It is now `try #require(name)` bound
    first; a `Bool?` is written `as Bool?`, which is how `#require` asks to be told which of
    its two forms was meant.
  - **A closure's result is bound before a property is read off it.**
    `XCTUnwrap(cells.compactMap { sheet.cell(at: $0)?.formula }.first)` did not compile as a
    `#require`: the macro takes the `?` in the closure for an optional chain.
  - **`XCTAssertThrowsError` keeps its handler wherever it was written.** A closure passed as
    the last argument, not trailing, was dropped with every assertion in it. A `return` in a
    handler that is not the test's last statement now declines the file, because in the `if`
    body the handler becomes it would leave the test.
  - **`do { try f(); XCTFail(…) } catch is E { }` is `#expect(throws: E.self) { try f() }`.**
    Statement by statement it became a test with no `#expect` at all.
  - **A leading skip is a trait.** `try XCTSkipUnless(c, why)`, `try XCTSkipIf(c, why)` and
    `guard c else { throw XCTSkip(why) }` as a test's first statement become
    `@Test(.enabled(if: c, why))`. Any other `XCTSkip` declines the file.
  - **A suite marked `@available` is declined.** Swift Testing refuses `@Suite` on it.
  - **A message built across lines no longer breaks the file.** This is what declined all 12
    files: `"first half " + "second half"` over two lines was interpolated into a one-line
    string literal, which cannot hold a newline, and the result did not parse. It is now
    `Comment(rawValue: …)`. A file that still fails to parse is reported with the line that
    does not.
  - **An expectation is reported once**, at the call that makes it, not at every mention of a
    local that happens to be named `expectation`.
- **`--fix` says which files it left alone, and why.** `FixReport` (`QualityGateCore`) prints
  one line per changed file, then each unchanged file with its reasons under it. Findings the
  fixer was handed and never attempts are counted, not listed.
- **`--fix --dry-run` previews the fix.** It printed each finding's general advice, which for
  `xctest-import` is the same sentence fifty times. `FixableChecker.previewFix` lets a checker
  run its fix without writing; `test-quality` implements it, and the preview lists the files
  it would change and, for the rest, what stops each. The default returns `nil` and the CLI
  prints what it printed before.

- **A checker stopped at its time budget says so, and so does a tool that fails without
  explaining itself.** Under a load average of 150–290 the hook's `build`, `test` and `doc-lint`
  ran out of time and reported something else: `swift build` at exit 124 was
  `build-unparsed-failure` over twenty lines of whatever the compiler had been doing; a stopped
  DocC build was `✗ [doc-lint] FAILED` with no diagnostic at all; a stopped `xcodebuild -list`
  "exited 124 … so there is no scheme to build"; and `swift test` that failed without a test
  failure — a target that would not compile, a package that would not resolve — was `✗ FAILED`
  over nothing. `test-timeout` (#33) named the cut-off and not the budget, the elapsed time, the
  load, or what to do.
  - **One record, four checkers.** `ToolLauncher` (`QualityGateCore`) starts the tool under a
    budget and returns a `ToolRun`: the command, the budget and where it came from, the elapsed
    time, the machine's 1-minute load average and core count when the run ended, and the output.
    `build`, `test`, `doc-lint` and `xcode-build` all launch through it and all report from it.
  - **A stopped run is `<checker>-timeout`, an error, and nothing else.** `build-timeout`,
    `doc-lint-timeout` and `xcode-build-timeout` are new; `test-timeout` gains the same message.
    Each states the checker, the budget (`900s — three times the last successful run (212s), and
    never less than 900s`), the elapsed time, the load (`1-minute load average 187.4 on 10 cores
    (18.7 per core)`), the last twenty lines the tool printed, and the remedy: rerun that checker
    alone when the load is lower, or raise `budgets.<checker>`. It is asked before anything that
    could excuse a non-zero exit, and compiler errors or test failures already printed are kept
    beside it.
  - **A failure nothing could parse carries the same facts** and a sentence saying the budget was
    not the cause. `test-unparsed-failure` and `doc-lint-unparsed-failure` are new;
    `build-unparsed-failure` is reworded. The tool's own `error:` lines are quoted wherever they
    fell, with the indented line that continues them: SwiftPM reports a failed checkout once and
    then prints a screen of progress, so the last twenty lines of a fresh worktree's first build
    inside a hook were twenty lines of `Fetching`, and `error: 'swift-numerics': Couldn’t check
    out revision …: fatal: unable to read tree` had scrolled away. (That failure's cause was the
    hook's `GIT_DIR` reaching SwiftPM's git, fixed in #40; this is what makes the next one
    legible.)
  - **`build` has a budget of its own.** It ran under the process runner's 600 seconds, a default
    chosen for `git rev-parse`. It now follows its last successful build like `test` and
    `doc-lint`: three times that, never less than 900 seconds, 3,600 for a tree with no record.
  - **`budgets:` sets the figure.** `budgets: { test: 1800 }` in `.quality-gate.yml` replaces the
    derived budget for `build`, `test`, `doc-lint` or `xcode-build`, exactly as written. A key
    naming no budgeted checker, or a figure that is not a positive finite number of seconds,
    stops the run at startup; neither is silently ignored.
  - **Budgets do not follow the load.** Considered and declined: a budget that stretches itself
    under contention is a number nobody chose and nobody can read off the configuration, and it
    turns "stopped without saying so" into "took an hour without saying why". The derived budget
    already follows the work. The load is in the message instead.
  - **A stopped run is never replayed from the cache.** The runner refused to store a failure,
    judged on the status the checker wrote — before reconciliation raises `.passed` carrying an
    error to `.failed`. So a result reported as passed over an error was stored, and every later
    run of the same tree replayed it, reconciled it to a failure, and never evicted it; and the
    stopped `swift test` that #33 found reported as a signing warning had been stored and served
    as a dated, labelled pass. The guard now reads the reconciled verdict, and a result carrying
    a `-timeout` finding is not stored under any status and is evicted if found.
  - **Around the edges of `test`.** A stress run no longer overwrites the suite's recorded
    duration with the few seconds its filtered tests took, a stress run that was stopped
    contributes no roster, and a stopped run does not update the flip detector's stored roster —
    the tests it never reached would have read as tests that changed outcome.
  - **A duration record that is not a duration is no record.** `inf` in
    `.build/quality-gate-duration-*` parsed, and three times infinity is a budget the process
    kernel refuses — and, before 1.1.0, obeyed as no deadline at all. `swift-process-kernel` is
    now required at 1.1.0, which refuses a non-finite timeout before anything is started.

- **A dependency's warning is not this package's, under `xcode-build` as under `build`.** The
  gate decided this on 2026-07-04 (`d91124a`): a warning in a dependency checkout does not count
  against the package being checked, and an error does. `build` and `doc-lint` applied it.
  `xcode-build` never did, and the rule would not have matched if it had — it looked for
  `/.build/`, and Xcode keeps a checkout under
  `~/Library/Developer/Xcode/DerivedData/<project>/SourcePackages/checkouts/`. So the same
  diagnostics were dropped by one build checker and counted by the other. mlx-swift 0.32.3's
  Metal shader headers emit `-Wc++17-extensions` at 13 sites; Xcode passes `-w` to a dependency's
  C++ and `-suppress-warnings` to its Swift, and neither to the `metal` compiler. Every clean
  `xcodebuild` of a package that depends on mlx-swift therefore reported 20 warnings in files it
  does not own and cannot edit. GameAI v0.4.0, clean: `0 error(s), 22 warning(s)` before,
  `0 error(s), 0 warning(s)` after.
  - **One definition, three checkers.** `DependencyOrigin` (`QualityGateCore`) says whether a path
    belongs to a dependency, and `build`, `doc-lint`, `xcode-build` and the compile-unit index
    all ask it. Not first-party: `/.build/checkouts/<package>/`, `/.build/artifacts/<package>/`,
    anything else under `/.build/` (unchanged from `d91124a`), and Xcode's
    `/SourcePackages/checkouts/<package>/` and `/SourcePackages/artifacts/<package>/`. Everything
    else counts, so a path the rule does not recognise is reported, not dropped.
  - **Markers, not "is it inside the package root".** Containment is the better question and gives
    the wrong answer three ways: SwiftPM puts checkouts *inside* the root; Xcode puts the
    package's own derived sources *outside* it (`resource_bundle_accessor.swift` and
    `GeneratedAssetSymbols.swift` under `DerivedData/…/Build/Intermediates.noindex/`, build-tool
    plugin output under `DerivedData/…/SourcePackages/plugins/`, macro expansions in a temporary
    directory); and a local path dependency is outside the root and has always counted, on
    purpose. The root is used for the one thing it is right about: a path inside it is judged by
    what follows it, so a package that is itself checked out under `.build/checkouts/` or
    `SourcePackages/checkouts/` still owns its sources.
  - **Local and edited packages are unchanged: they count.** The existing rule already had the
    opinion (`BuildChecker.md`: "Local path dependencies are first-party"), and it is kept.
  - **Errors are never scoped.** A dependency that fails to compile fails the gate and its error
    is shown, by all three checkers.
  - **Nothing is dropped silently.** `build` and `doc-lint` had been scoping warnings out since
    July without saying so. All three now close with a note,
    `gate.dependency-diagnostics-not-counted`: *"20 warnings in dependency mlx-swift were not
    counted; they are not this package's source"*. Several origins are each named with a count.
  - **Not recognised, and still counted:** a dependency's *derived* sources under Xcode
    (`Intermediates.noindex/<dependency>.build/…`) and a dependency's plugin output. Their paths
    have the same shape as the package's own, and telling them apart needs the package graph.
- **`build` no longer reports `WARNING` with no warning in it.** On a clean `.build`, a package
  whose dependency warns got `⚠ [build] WARNING` and one finding: *"[build] reported WARNING
  without a warning-severity finding"*. `BuildChecker.createResult` computed the status from every
  parsed diagnostic and scoped the dependency's warnings out afterwards, while assembling the
  result; reconciliation then found a `.warning` status over no warning and said so. It appeared
  only on a cold build because a warm one does not recompile the dependency and prints nothing to
  mis-count. The scope is now applied first and the status computed from what is left.
  `xcode-build` computes its status the same way, so it cannot acquire the same fault.
- **The `consistency` echo goes with its cause.** That run also carried *"Rule 'xcode-compiler'
  matched ViolationCluster with 61 occurrences"*, derived from the 20 findings above. Nothing in
  `consistency` changed; with no `xcode-compiler` finding in the run there is nothing to match.
- **`weak-assertion` reads XCTest's spelling of the same claim.** `#expect(x != nil)` was
  reported and `XCTAssertNotNil(x)` was not, so a suite still on XCTest reported no weak
  assertions at all. BusinessMathExcel reported 0 before its migration and 84 after: the
  conversion wrote the same 84 claims in the one spelling the rule could read. The rule looked
  only inside `#expect` and `#require` (`TestQualityVisitor.visit(_: MacroExpansionExprSyntax)`).
  - **An XCTest call is reported exactly when the `#expect` it converts to is.** The table is
    `AssertionMapping`'s, so `--fix` neither adds nor removes a finding. Reported:
    `XCTAssertNotNil(x)`; `XCTAssertNotEqual(a, b)` when either operand is the literal `0` or
    `nil`; and `XCTAssert(c)` / `XCTAssertTrue(c)`, once per `!= 0` or `!= nil` at the top level
    of `c`. Same id, same severity (`warning`), same `// TEST-QUALITY:` marker.
  - **Not reported, because the Swift Testing form is not:** `XCTAssertNil(x)` (`== nil`),
    `XCTAssertGreaterThan(x.count, 0)` and `XCTAssert(x.count > 0)` (`> 0`),
    `XCTAssertFalse(x != nil)` (`!(x != nil)`), and `XCTAssertNotEqual(x, 0, accuracy: e)` (a
    tolerance). `x.count > 0` says as little as `x.count != 0`; whether the rule should read it
    is a question about both frameworks, and this change does not answer it for one of them.
  - **`XCTAssertNotNil` on a non-optional value is reported like any other.** The rule reads
    syntax and cannot tell that the check is vacuous, only that it is weak.
  - **Reported alongside `xctest-import`, not instead of it.** One says which framework the
    file uses and is repaired by converting it. The other says what one assertion claims and
    survives the conversion. `skipped-test-inventory` already reads `throw XCTSkip(…)` in the
    same files on the same reasoning.
  - **No other assertion rule reads `XCTAssert*`.** `coalesced-assertion`,
    `assertion-on-constant`, `non-strict-improvement`, `self-referential-expectation`,
    `tolerance-without-magnitude`, `exact-double-equality` and `missing-assertion` still read
    only Swift Testing. A suite on XCTest remains under-reported for those.
  - Measured read-only on the 22 trees under the development directory whose `Tests/` still
    imports XCTest (third-party clones excluded): 255 new findings in 5 of them, every one an
    `XCTAssertNotNil` — AnalysisPackage 205, MathKit-Persistence 40, ReportPackage
    6, SimulatorPackage 2, Botany 2. All five already fail on `xctest-import`, so no passing
    tree starts failing.

### Added

- **Linux is a supported platform, and the job that says so runs on every pull request.** The
  README said "macOS only, today — Linux is not supported and not tested", on the grounds that
  `indexstore-db` includes `<dispatch/dispatch.h>` with no platform guard. The premise was true
  and the conclusion was not: the toolchain ships the header, just not on the default include
  path, so the build needs `-Xcxx -I/usr/lib/swift -Xcxx -I/usr/lib/swift/Block` rather than a
  port of a C++ dependency. 130 failures to 13.
  - **Both toolchains, deliberately.** 6.2 is the manifest's `swift-tools-version` and what the
    README promises; 6.4 is what development runs. Neither is redundant — `ambiguous use of
    'reversed()'` is legal in 6.4 and an error in 6.2, so a 6.4-only job would have reported the
    same green the macOS gate did.
  - **Pull requests, not just pushes.** The job began as `workflow_dispatch` only, reasoning that
    a red X on a public repository about code quality trains readers to ignore the tick. Right
    about the cost, wrong about the risk: nothing dispatched it, and `main` sat unbuildable on
    Linux through fourteen merged pull requests, each with a green pre-push gate, because that
    gate runs the local toolchain and the local toolchain compiled the line CI could not.

- **`brew tap jpurnell/tap && brew install quality-gate`.** `packaging/homebrew/quality-gate.rb`
  installs the artifacts `scripts/release.sh` publishes. `write_exec_script` rather than
  `install_symlink`, because SwiftPM resolves a resource bundle relative to the running executable
  and a symlink in `bin` leaves the executable path where the bundles are not. Its test compares
  `--version` against the formula's own version, which makes it the only place a hand-written
  version literal is checked against the tag that ships it.

- **A committed Xcode scheme, and `scripts/install-xcode-phase.sh`.** Opening `Package.swift`
  generated a scheme per contributor, none in the repository; the committed one builds the
  executable alone rather than all 120 targets. The script adds a Run Script phase so findings
  reach the issue navigator, through the `xcodeproj` gem and refusing without it — a malformed
  project file is worse than an absent build phase. `development-guidelines`' `bootstrap.sh`
  installs it for a new project, so nobody has to remember.

- **`CheckerBudget`: a wall-clock budget derived from what the work last took.**
  `ProcessRunner.run` defaults to 600s, which suits `git rev-parse` and was inherited by callers
  running a whole test suite or a DocC build across 34 targets. The suite outgrew it — measured at
  1028s — and every commit and push then failed at exactly 600.0s having produced no finding,
  which reads as a hung tool rather than a budget. `test` and `doc-lint` size themselves from
  their own history now. `StoreLocator` and `XcodeBuildChecker` still inherit the default.

- **`dependency-advisory`: a pinned version with a published advisory is a finding.** Fourteen
  repositories in the portfolio pinned a version with a published advisory — `swift-nio` before
  2.100.0 in eleven of them — and every one was green, because nothing in the gate looked.
  `dependency-audit` is hygiene and is deliberately offline. This is the checker that looks, and
  it stays offline too (`AnAdvisoryIsADatedFact.md`).
  - **An advisory is a dated fact, so the check reads a file.** The whole OSV `SwiftURL` export
    (64 records on 2026-10-06) is held in a **snapshot** with the date it was fetched and a hash
    of its records. The gate bundles one; a repository may commit its own at
    `.quality-gate/advisories/swifturl.json`; the one fetched later is used and the coverage note
    names it. *This lockfile against that file* is a pure function of the two, so the checker is
    hermetic, runs offline, gives the same answer on any day, and may fail a build. Every finding
    ends with the date its data is from.
  - **What a finding says.** `swift-nio 2.86.0 is affected by GHSA-rj37-6j9x-74q6
    (CVE-2026-28980, HIGH): … Affected: < 2.100.0; fixed in 2.100.0. Pin:
    github.com/apple/swift-nio. Advisory data as of 2026-10-06. [CWE-1395]`, at the pin's line in
    `Package.resolved`, with the update command as the suggested fix. CRITICAL and HIGH are
    errors. MODERATE, LOW and unlabelled are warnings; MODERATE becomes an error at the
    proposal's destination, and `AdvisorySeverity.moderate` is the one line that changes.
    Severity is GitHub's label, not a score recomputed from the CVSS vector.
  - **Matching is local, because the live API is wrong in three ways that were measured.** It
    matches names case-sensitively (`…/marmelroy/zip` returns nothing, `…/marmelroy/Zip` returns
    an advisory); it never returns the records filed under a bare name (`swift-nio-http2`,
    `swift-crypto`, `CocoaMQTT`), which are matched here by last path component under
    `dep-advisory.vulnerable-pin-by-name`; and a two-component bound such as `1.20` has to be
    padded, not failed open. A bound that cannot be parsed makes the range
    `dep-advisory.unevaluable` — never a hit, never clean. So does a branch or bare-revision pin
    on a package some advisory names. `apple/` and `swiftlang/` are one organisation for the
    packages that moved. Real OSV responses, recorded on 2026-10-06, hold the matcher to the API
    wherever the API can answer.
  - **An acknowledgement is a record with an expiry.** `Package.resolved` is JSON and has no line
    above it, so `dependencyAudit.acknowledgedAdvisories` takes `id`, `package`, `reason` and
    `until`. The reason is held to `JustificationValidator` — eight words, no stock phrase — like
    every other justification in the gate. `until` is compared with the **snapshot's** date, not
    the wall clock: the acknowledgement expires when the gate's knowledge moves past it, and the
    same tree with the same snapshot gives the same answer on any day. Accepted ones are recorded
    as overrides and counted; expired ones bring the finding back; unused ones are reported.
  - **No silent success.** No snapshot is `dep-advisory.no-snapshot` with the count of pins not
    checked. A snapshot whose records do not hash to its header is `dep-advisory.snapshot-corrupt`
    and nothing is reported from it. A lockfile that will not parse is reported. The coverage
    note gives every denominator: lockfiles, pins, third-party, evaluable, affected,
    acknowledged, and the snapshot's date, size and origin.
- **`dependency-advisory-freshness`: the snapshot's age, on every run.** Past
  `dependencyAudit.advisorySnapshotMaxAgeDays` (14) it says how many pins were checked only
  against advisories known on the snapshot's date. `.temporal`: a note by default, an error under
  `--include-nonhermetic`.
- **`dependency-advisory-drift`: what the snapshot lacks, asked of live OSV.** Opt-in
  (`--check dependency-advisory-drift`) and `.external`. One `POST /v1/querybatch` per 500
  distinct package versions, at most four, ten seconds and 2 MB each, to an allow-listed host.
  When OSV cannot be reached it is **skipped** with the reason and the number of pins not
  checked — a build does not fail because the network is down unless `--include-nonhermetic`
  asks for that. `dependencyAudit.offlineMode` keeps it off the network entirely, and it says so.
- **`quality-gate advisories refresh [--output <path>] [--allow-shrink]`.** The only writer of a
  snapshot. Reads OSV's `SwiftURL/modified_id.csv` and then each record from `/v1/vulns/{id}`,
  every request bounded; prints what arrived and what was withdrawn since the previous snapshot;
  refuses a result with fewer records than the one it replaces. Nothing is written on any
  failure.
- **CWE-1395 is enforced.** `rule-to-cwe.mapping.json` maps both advisory rules to
  *Dependency on Vulnerable Third-Party Component*, `SecurityRuleManifest` carries them with
  OWASP Mobile M2 and Top 10 A06:2021 and a 180-day review, and `rule-registry.json` lists the
  twelve `dep-advisory.*` ids. CWE-1104 stays a listed gap: whether a package is maintained is
  not in a lockfile.
- **`quality-gate reindex-corpus`.** Rebuilds the corpus's per-project run indexes
  (`telemetry/<project>/index.jsonl`, new in quality-gate-corpus-kit 1.22) from its run files,
  for every project or for one (`--project`). Readers never need it to be correct — a run with
  no index line is read from its own file — they need it to be fast. It is the backfill for
  runs recorded before the index, and the repair for one that readers report as short.

### Changed

- **Every run this gate records is now indexed as it is written.** The dependency on
  quality-gate-corpus-kit moves from 1.19.0 to 1.22.1, whose `TelemetryWriter` appends one line
  per run to the project's index after writing the run file. Nothing here calls it differently.
  A failed append is logged and does not fail the write: the run file is the record.
- **The terminal dashboard no longer holds the corpus.** `quality-gate dashboard` called
  `CorpusReader.loadAll()` — every run of every project, findings included — and its
  interactive mode kept the result for the life of the session and replaced all of it every
  thirty seconds. Against a 3.16 GB corpus that is the shape that put the native dashboard at
  11.9 GB (dashboard-package `e76b4a5`). It now holds `CorpusHistories`: each project's
  history without diagnostics, plus each checker's latest standard-mode result for the findings
  inbox. A refresh compares each project's history signature and re-reads only the projects
  that changed. An acknowledgement reads the one run it is about, whole, at that moment.
  `DashboardApp.run` gains an optional `histories:` parameter; passing `allRuns:` alone still
  works.

  Not addressed: each refresh still calls `CorpusReader.listAvailableLabels()`, which decodes
  every pulse file to list them.


- **`security.ssrf` reports a request, not a parse.** It reported every `URL(string:)` whose
  argument was not a literal: "URL constructed from dynamic input — potential SSRF". Constructing
  a URL is not making a request. Across the 98 gate-configured repositories that was 60 sites, 59
  of them already answered with a `// SECURITY:` sentence, and most of those sentences said the
  same true thing: nothing is fetched from it. A static-site generator that parses link targets
  into `href` values had 29. The only ways to clear a finding were to write the sentence or to
  respell the call as `URLComponents(string:)?.url`, and neither is a fix. Same id, same CWE-918;
  what changed is the sentence (`AURLIsNotARequest.md`, as `security.path-traversal` became "a
  join that reaches a sink" in `TraversalIsAJoin.md`).
  - **A finding needs both halves.** A URL *built* from non-literal input — `URL(string:)`,
    `URL(string:relativeTo:)`, `URLComponents(string:)`, AsyncHTTPClient's
    `HTTPClientRequest(url:)`, `URI(string:)` — **and** a call that opens a connection to it:
    the `URLSession` request methods, `Data` / `String` / `NSData` / `XMLParser(contentsOf:)`,
    `execute(_:)` on an `HTTPClientRequest`, `WKWebView.load(_:)` on a `URLRequest`,
    `WebSocket.connect(to:)`, `NWConnection(to: .url(…))`. Followed through the function's
    bindings, `URLRequest(url:)`, and closures. A file URL by construction is never an operand.
  - **The request is usually in a wrapper, so the rule is package-wide.** Each file contributes
    what its functions do with URL-shaped values; a join finds the parameters and properties that
    are requested. `MJPEGStream(url:)` is a sink because a method of the type hands `url` to
    `dataTask(with:)`; a built URL passed to it is reported where it was built, naming the wrapper
    and the sink behind it. Matching is by name and label, not type.
  - **A checked host is not a finding.** The URL's `host` compared with something other than
    `nil`, tested with `contains` / `hasSuffix` / `hasPrefix`, switched on, or handed to a
    function inside a condition — before the request — clears it; so does handing the URL to a
    function of the package that does one of those. A wrapper that validates before it requests
    is not a sink. `host != nil` and a scheme check are not host checks.
  - **A string that fixes the host is not dynamic.** `"https://api.example.com/users/\(id)"`,
    `"ws://127.0.0.1:\(port)/"` and `"\(Self.baseURL)/x"` with `baseURL` a same-file constant
    holding scheme and host: whoever supplies the rest does not choose the destination. Nor is a
    string that begins with an existing URL's `absoluteString` and continues with a path —
    `"\(base.absoluteString)/v1/x"` is `base.appendingPathComponent(…)` by another spelling, and
    has `base`'s host. Without the separator it is still dynamic: `"\(base.absoluteString)\(suffix)"`
    can extend the host.
  - **A returned URL is followed too.** A function that returns a URL it built is a producer.
    Built from its own input, it is reported at the construction once a caller requests the
    result; built from the string a parameter holds (`func url(_ string: String) -> URL`), each
    caller's argument decides — a literal is nothing, a dynamic string is reported at the call.
    Twenty of the sixty old findings were test helpers of that second shape, given literals.
  - **Not reported:** a URL that is returned, compared, displayed, written into markup, or stored
    where nothing in the package requests it. **Not seen:** anything in another package, a
    connection to a host string (`connect(host:)`), a URL assembled by assignment, a producer
    called as a method on another value.
  - **Severity.** A warning, as before. An **error** when the URL derives from request content,
    an MCP tool argument or bytes from the network — a tripwire: no portfolio site has it.
  - **Where.** On the construction, as before, so an acknowledgement that still answers a finding
    keeps answering it. The message names the input and the sink; one URL sent to two sinks is
    one diagnostic.
  - **Measured**, old and new binary over the 98 gate-configured repositories, each under its own
    configuration, findings and acknowledgements together: **60 → 9**; Ignite at `HEAD`, 29 → 0.
    All nine kept are real requests to an address from non-literal input — one a remote server's
    choice, eight an operator's own. Of the 52 dropped, 38 were never requested, 11 are requested
    behind a host check, 1 has its host in the literal, and 2 are real connections this rule does
    not see (a host string; another package). One finding is new: a URL spelled
    `URLComponents(string:)`, which the old rule could not see. Every site was read; the table is
    the proposal's §4.
  - `ExternalInputFile` gains `bindingSites(at:)` (`FunctionBindings`, `BindingSite`): the
    bindings `scope(at:)` already collected, as syntax with positions, collected once per
    function. `scope(at:)` is built from it.
  - The gate's own `StandardsWatchCommand` allow-lists its host before it fetches, so its
    `// SECURITY:` marker answers a finding the new rule does not make. It stays until this is
    deployed: the pre-commit hook runs the installed binary, whose rule still makes it.

- **The server-surface inventory reads SwiftMCPServer by release, because 5.0.0 changed what the
  same call means.** The inventory encoded 4.x as if it were the library: "`HTTPServerTransport`
  binds `0.0.0.0` and has no host parameter", "the builder cannot set the address", and
  authentication off only when written `nil` or `.none`. SwiftMCPServer 5.0.0 — whose changes came
  from this gate's own findings — binds `127.0.0.1` unless asked for more, made the address a
  setting (`host:` on the transport, `listen(host:)` on the builder, `--host` at launch), and
  replaced `authenticator:`/`oauthServer:` with one required `authentication:` whose "no
  authentication" is spelled `.unauthenticated`. Read with the old facts, every 5.x consumer was
  an all-interfaces listener that is not one, and an explicitly open 5.x server was not seen.
  - **5.x, as now recorded.** A builder or transport that names no host is a loopback listener
    (`frameworkDefault`, as Vapor's is) and is not counted as bound to all interfaces.
    `.listen(host: <literal>)` and `HTTPServerTransport(host: <literal>, …)` bind that literal; a
    non-literal host is an expression, the operator's, exactly as a NIO `bind(host: host)` is.
    `authentication: .unauthenticated` on the transport and `.authentication(.unauthenticated)` on
    the builder are `explicitlyNone`; `.apiKey`, `.oauth`, `.apiKeyOrOAuth`, and the builder's
    `.authenticator(_:)` / `.oauthServer(_:)`, are the new `ListenerAuthentication.authenticated(by:)`
    — reported only when nothing weaker (a default that is off, an environment switch) is visible
    in the target. An enforcing `.authentication(…)` on the builder stands in front of its tools as
    `.authenticator(…)` already did.
  - **4.x, as before.** A builder or transport is `inherited` from the library, every interface,
    hard-coded; counted in the coverage note; the library's finding and not the consumer's.
    `authenticator: nil` to the transport is still reported.
  - **`security.bind-all-interfaces`** reports `.listen(host: "0.0.0.0")` and
    `HTTPServerTransport(host: "0.0.0.0", …)` as a **warning**. Not the error: that is for a
    literal at the socket call, where the type that owns the socket gives a caller no way to
    narrow it. These are arguments to an API whose parameter is the way to narrow it — the shape
    `TournamentWebSocketServer(host: "0.0.0.0")` already had — and `listen(host:)` is itself
    overridden by `--host`, so it is a default in every sense the rule uses the word.
  - **`security.listener-auth-optional`** reports `authentication: .unauthenticated` and
    `.authentication(.unauthenticated)` as a **warning**, worded and graded as `authenticator: nil`
    to a listener type was. 5.0.0 made running open a named choice; the rule asks that the reason
    be named too. `// SECURITY: <reason>` on the line above acknowledges it and is recorded — for
    a builder, that is the line above `.authentication(…)` inside the chain, because the finding
    is placed on the method name and not on the `MCPServer` the chain starts at.
  - **Which release.** `Package.swift`'s requirement, when it admits one major (`from:`, `exact:`,
    `.upToNextMajor`, `.upToNextMinor`, a range inside one major); else the `Package.resolved`
    pin (a branch, a revision, a range across majors, a transitive dependency); else the calls —
    `authenticator:`/`oauthServer:` on the transport compile only before 5.0.0, `host:`,
    `listen(host:)` and `authentication` only from it; else 5.x, **assumed and said to be**. The
    manifest outranks the pin because SwiftPM will not build against a pin the manifest excludes;
    a stale pin is named in the evidence rather than believed. The calls are last, not first,
    because `MCPServer.builder().tools(…).run()` — eight of the nine consumers measured — is
    spelled identically in both generations and binds differently. Both files are read as text
    (`PackageDependencies`); nothing is resolved or built. Anything below major 5 gets the pre-5
    facts.
  - **The coverage note names the release and the evidence**, and what follows from it:
    `SwiftMCPServer read as 4.x (from: "4.4.1" in Package.swift, 4.4.3 in Package.resolved): binds
    0.0.0.0 and takes no host`, or `… read as 5.x (…): binds 127.0.0.1 unless source says
    otherwise; --host at launch is not visible`. The last clause is the limit: a unit file that
    starts a 5.x server with `--host 0.0.0.0` is not source.
  - New public API in `ServerSurface`: `LibraryRelease`, `PackageDependencies`,
    `ServerSurfaceInventory.libraries`, `ListenerAuthentication.authenticated(by:)`, and a
    `dependencies:` parameter on `ServerSurfaceInventory.init(files:targets:guardTypes:dependencies:)`
    and `build(sources:…)`, defaulting to `.unknown`.

  **Measured** with `origin/main`'s gate and this branch's, release builds, on scratch copies of
  each repository's `main` (2026-10-04):

  | Package | Release read as | Before | After |
  |---|---|---|---|
  | SwiftMCPServer 5.0.0 | — (the library: its own `bind(host: bindHost)` is the listener) | 1 listener, 0 all-interfaces, 0 findings, 2 acknowledged | the same, plus **1 new warning**: `ConformanceServer/main.swift:21`, `authentication: .unauthenticated` |
  | businessMathMCP | 4.x — `from: "4.4.1"`, pinned 4.4.3 | 1 listener, 1 all-interfaces | unchanged |
  | GeoSEOMCP | 4.x — `from: "4.4.1"`, pinned 4.4.3 | 1, 1 | unchanged |
  | SearchMCPService | 4.x — `from: "4.4.1"`, pinned 4.4.1 | 1, 1 | unchanged |
  | mcp-server-app | 4.x — `exact: "4.5.0"` | 1, 1 | unchanged |
  | VaultService | 4.x — `from: "4.5.0"` | 2 listeners, 1 all-interfaces; `Main.swift:61` and `WebOptions.swift:161` | unchanged |
  | SportsMCPService | 4.x — `from: "4.5.0"`, no pin committed | 1, 1 | unchanged |
  | GameMCP | 1.x — `from: "1.0.0"`, no pin committed | 2, 2; `MatchHost.swift:142` (`authenticator: nil`) | unchanged |
  | GuidelinesMCPService | 5.x, **assumed** — `path: "../SwiftMCPServer"` | 1, 1 | 1, **0** |
  | NetworkTool | 5.x, **assumed** — `path: "../SwiftMCPServer"` | 1, 1 | 1, **0** |

  The seven that declare a release below 5 are reported exactly as before: that finding was true
  and stays until they upgrade. The two `path:` dependents were wrong before — the checkout they
  build against is 5.0.0 — and are right now, on an assumption the note states. The one new
  finding is real by the rule and was invisible to it: SwiftMCPServer's conformance target opens
  an unauthenticated listener, on loopback, with a comment explaining why and no `// SECURITY:`
  marker to record it.


### Added

- **A reader for the compiler's serialized diagnostics, and an index of a build's compile
  units.** Both are in the `BuildChecker` target, and are the groundwork for `build` reporting
  warnings in files a build did not recompile.
  - `SerializedDiagnosticsReader` decodes a `.dia` file — what each compile job writes beside
    its object file — into the gate's `Diagnostic`, rendering a message as the compiler prints
    it (`text [#Group]`). Malformed input throws; nothing traps.
  - `CompileUnitIndex` reads a build directory's output file maps for one configuration and
    returns the live, first-party compile units and where each records its diagnostics. It
    reads the map, not the directory: a `.dia` left behind by a deleted source file is not a
    unit. Handles the `swiftbuild` layout (per-file records and the `""`-keyed emit-module
    record in debug; the `""`-keyed whole-module record in release) and the native one.
  - The decoder is `TSCUtility.SerializedDiagnostics`, vendored from
    [swift-tools-support-core](https://github.com/swiftlang/swift-tools-support-core) at commit
    `c574915fe88e942e4c4c93376f022daa2ecf05f9` (Apache-2.0 with Runtime Library Exception):
    `Sources/TSCUtility/Bits.swift`, `Bitstream.swift`, `BitstreamReader.swift` and
    `SerializedDiagnostics.swift`, now under `Sources/BuildChecker/SerializedDiagnostics/`.
    `ByteString` became `[UInt8]`, so there is no new package dependency. Every trap in the
    upstream code (`precondition`, `fatalError`, force unwraps, unchecked integer conversions)
    became a thrown error, because this copy reads whatever is on disk; records own their
    fields instead of borrowing an unsafe buffer; and the recursive readers are depth-bounded.
    Source ranges, fix-its and the writer-side declarations were dropped. Each file's header
    keeps the upstream licence notice and lists its changes.
- **`includedCheckers:` adds one opt-in checker to the default run.** It mirrors
  `excludedCheckers:`. Before this, the only way to opt a checker in from config was
  `enabledCheckers: [all]`, which also turned on every convention-gated doc checker
  (`doc-run`, `doc-claims`, `doc-comment-code`, `doc-generated`). The new key is added to
  `enabledCheckers` when that is set. It changes neither `--check all` nor an explicit
  `--check`, and an exclusion still wins over it. It is a new schema key, so an older binary
  rejects a file that uses it: ratchet `minimumGateVersion` when you adopt it.
- **`xcode-build` builds plain Swift packages.** With no workspace or project in the root but
  a `Package.swift`, it runs `xcodebuild` from the package directory with no container
  arguments. A workspace or project still wins when present, so nothing that built before
  builds something different now. Prompted by BioReadoutsKit-HealthKit, whose watchOS-only
  HealthKit adapter the macOS `build` checker has never compiled.
- **What a cipher is keyed with: `security.hardcoded-key` (CWE-321), `security.static-iv`
  (CWE-329, 1204, 323), `security.weak-kdf` (CWE-916) and `security.weak-key-size` (CWE-326), all
  error.** The rest of `ACipherIsItsArguments.md`; `broken-cipher` and `ecb-mode` read the
  algorithm and mode, these read the key, the IV, the round count and the key length.
  - `hardcoded-key`: literal-derived bytes given to `SymmetricKey(data:)`, the key argument of
    `CCCrypt` / `CCCryptorCreate` / `CCHmac`, a `P256` / `P384` / `P521` / `Curve25519` / `_RSA`
    `PrivateKey(raw|pem|derRepresentation:)`, or a CryptoSwift `key:`; and a string literal holding
    a PEM private key *with a body* — a header alone is what a PEM parser matches against.
  - `static-iv`: a `nil` or literal IV to `CCCrypt` / `CCCryptorCreate` when encrypting outside ECB
    (CommonCrypto turns `nil` into zeros) and `AES._CBC.encrypt` with a literal IV (329); a literal
    CryptoSwift `iv:` in a non-CBC mode (1204); a literal `AES.GCM` / `ChaChaPoly` nonce, or one
    held in a `static let` or file-scope `let` and passed to `seal` (323) — random once is still
    once. A literal `kCCDecrypt`, `_CBC.decrypt` and a nonce rebuilding a `SealedBox` are the
    decrypt side and are not reported.
  - `weak-kdf`: `CCKeyDerivationPBKDF` with a literal round count below 210,000 (swift-crypto's
    floor; OWASP's higher figure was not fetched); `unsafeUncheckedRounds:` — a warning, an error
    below the floor; and `SHA256` / `384` / `512.hash` or `CC_SHA*` of a password-named value. A
    digest of a token, key or secret is not reported: a random token has no dictionary.
  - `weak-key-size`: `kSecAttrKeySizeInBits` below 2048 in a dictionary literal that does not ask
    for an EC key; `_RSA` keys below 2048 bits; `SymmetricKey` below 128 bits.
  - "Literal-derived" is syntactic and one file deep: a literal, the same through `Data(…)`,
    `.utf8`, `.data(using:)`, `Data(base64Encoded:)`, or a `let` bound to one. The `let` is found
    lexically (`LetResolver`), so a parameter that shadows a literal constant is not the constant.
    A key copied into a buffer is not followed; the proposal's test 18 pins that miss (TextPackage).
  - Every name-based decision goes through `SensitiveName`: a CryptoSwift label is a key if it
    classifies as key material and an IV if it is a security parameter; a digest's input is a
    password if any identifier in it is password-class, the weak `pin` included.
  - **One literal, one finding.** `hardcoded-secret` (CWE-798) reads a name; `hardcoded-key`
    (321, a child of 798) reads a use. A secret-named literal that is used as a key, or that is a
    PEM private key, is reported by `hardcoded-key` only; with `hardcoded-key` off, or in a test
    target, `hardcoded-secret` reports it as before.
  - **Test targets are not reported.** A known-answer test needs a fixed key and IV, and the
    gate's determinism rules require fixed test inputs; the proposal names `Tests/` as the remedy
    for a test vector, and a remedy has to clear the finding. The security visitor now receives
    the file's target type, as the safety visitor already did.
  - `weakCryptoPolicy: justified` governs `hardcoded-key` and `static-iv` as well, as the proposal
    specifies (a published format can dictate a key). `weak-kdf` and `weak-key-size` are not under
    it; `// SECURITY: <reason>` acknowledges any of the four and is recorded.
  - CWE-321, 326, 329 and 916 move from `gap` to covered; CWE-323 and CWE-1204 are catalogued
    (titles fetched from MITRE, CWE 4.20) and covered.

  **Portfolio, measured with this branch's gate** on scratch copies, every security rule enabled
  (131 package roots; 121 package directories whose git remote is somebody else's excluded):
  `hardcoded-key` 1 — Quorum `quorum-tones/main.swift:279`, a demonstration HMAC share built with
  `Data(repeating:count:)` in an executable, the site the proposal predicted, real by the rule's
  definition and fixable by generating the share; `static-iv` 0, `weak-kdf` 0, `weak-key-size` 0.
  Seven literal keys in test targets (Quorum ×6, swift-oauth ×1) are fixtures and not reported.
  Every other security finding is identical to `main`'s. The three zero-population rules land at
  error as tripwires; `hardcoded-key` lands at error because its one finding is real.
- **A seed is not a secret: `security.weak-prng` (error, CWE-338), `security.seeded-secret`
  (error, CWE-335/336/337), `security.predictable-token` (error, CWE-341) and
  `security.uuid-as-secret` (warning, CWE-340).** A value that has to be unpredictable — named for
  a token, nonce, salt, session, key, challenge, verifier, CSRF value or OTP by `SecurityContext`,
  or written to a header, cookie or query item — and made by something predictable.
  - `weak-prng`: `rand`, `random()`, `drand48` and the `*rand48` family, `rand_r`, any
    GameplayKit source or distribution.
  - `seeded-secret`: `using: &g` or `g.next()` where `g` is bound in the same function to a
    generator given `seed:` / `state:` / `seeds:` or an integer literal, or whose type name says
    it is deterministic (`SplitMix`, `Xoshiro`, `PCG`, `Mock`, `Seeded`…). CWE-336 for a literal
    seed, 337 for a clock or pid seed, 335 otherwise. A generator the function cannot show — a
    parameter, a stored property — is counted, not judged. Not reported in `Tests/`, where a seed
    pins a credential's bytes on purpose (proposal §8).
  - `predictable-token`: only literals and the clock, `getpid()`, `processIdentifier`,
    `hashValue`, `Hasher`, `ObjectIdentifier`. The clock counts only once it is converted —
    interpolated, `Int(…)`, encoded — so `Date()`, `now - start` and `sessionStart = start` are
    times and durations, not tokens.
  - `uuid-as-secret`: only literals and `UUID()`, including as a `??` default and a parameter's
    default value. A warning permanently; `weakCryptoPolicy: justified` clears it with a
    `// Justification:` on the line above, recorded as an override. Not reported in `Tests/`.
  - "The value" is read by a new `SecurityValueSite`: through conversions, encoders,
    interpolation, arithmetic and `map` closures, and through up to three locals, so
    `let bytes = …; return bytes.hexEncoded()` inside `generateToken()` is a token and
    `var g = SystemRandomNumberGenerator()` is known to be making one. A source under some other
    call's label (`issue(name:, now: Date())`) is that call's business.
  - **`stochastic-no-seed` and `stochastic-global-state` stand down** on
    `SystemRandomNumberGenerator`, `.random(in:)` and `arc4random*` where the value is in a
    security context (§3.6): their remedy, an injectable generator, is the defect for a
    credential. They read the context through the same `SecurityValueSite`, so the two checkers
    cannot both claim a line. `StochasticDeterminismAuditor` now depends on `SafetyAuditor`.
    `drand48` keeps both findings.
  - A `security.randomness-coverage` note on every run: values examined, safe, weak,
    predictable, UUID, drawn from an unresolvable generator, and credential-producing functions
    that take their caller's generator.
  - CWE-336, 337 and 340 added to the MITRE 4.20 snapshot and catalogue (fetched from MITRE);
    335, 336, 337, 338, 340 and 341 are covered in the compliance report.

  **Portfolio, measured with this branch's gate** (131 owned package roots, scratch copies,
  third-party clones excluded): `weak-prng` 0, `seeded-secret` 0, `predictable-token` 0 — so all
  three land at error. The first run found 21 `seeded-secret` in SwiftIdentity and both OAuth
  repositories' tests and 4 `predictable-token` on SignalKit/HostAppBKit's training-session clock;
  each was a false positive and the rule was narrowed with a test for it. `uuid-as-secret` 9:
  the four MCP session ids the proposal predicted (SwiftMCPServer ×3, swiftMoE), the swift-sdk
  fork's session id ×2 and OAuth `state`, a book exercise's `token`, and tap-tool's XPC request
  token. Note totals: 59 examined · 35 safe · 10 UUID · 8 unresolved generator · 10 seams. See
  `ASeedIsNotASecret.md`.
- **One external-input source model (`ExternalInput`, `QualityGateCore`) and its SwiftSyntax
  adapter (`ExternalInputFile`, new target `ExternalInputSyntax`).** Five proposals each defined a
  partial copy of "this value came from outside" (`TheGateIsNotYetAggressive.md` §2.2 item 3).
  The model is their union — request content (Vapor accessors, `Content` parameters), MCP tool
  arguments (SwiftMCPServer's `get…` accessors, argument dictionaries), command line (including
  ArgumentParser properties), environment, file bytes, network bytes (URLSession, NIO
  `ByteBuffer`), workbook cells (`CellValue`) and untraced decodes — each kind tagged with its
  reach (network / local / unknown) and the proposals it came from. Propagation is one function
  wide: binding chains up to 8 hops, member access, subscript, conversions, method calls,
  interpolation and operators, with a *direct* flag for "the source under a name". A plain
  parameter is answered as `.parameter` with its index — the extension point for a one-call hop.
  Not tracked, and tested as not tracked: anything across a function boundary (86 of 120 MCP
  integer arguments in businessMathMCP leave the function they arrive in), reassignment,
  properties, a subscript's index, callback parameters. No shipped rule was migrated onto it.
- **A pattern is a program: `security.regex-catastrophic` (error, CWE-1333),
  `security.regex-from-input` (warning, CWE-1333) and `security.predicate-injection` (error,
  CWE-943 and CWE-917).** `RegexStructure` (`QualityGateCore`) reads an ICU pattern far enough to
  find a group quantified by `+`/`*`/`{n,}` whose body repeats with no mandatory literal
  (`(a+)+`, `(\w+\s?)*`) or whose alternatives overlap (`(a|ab)+`, `(\w|\d)+`); `\d+(?:\.\d+)*`
  stays clean. `regex-catastrophic` applies it at `NSRegularExpression(pattern:)`, `Regex(_:)`,
  `of:` passed with `.regularExpression`, regex literals, and same-file `let` constants (reported
  at the literal, once). `regex-from-input` reports a pattern — or an `NSPredicate` `MATCHES`
  operand — that the external-input model traces to a source, naming the kind and the binding
  path; its `// SECURITY:` acknowledgement must also **name a bound** (cap, limit, maximum,
  ceiling, deadline, timeout, "at most") per §2.3. `predicate-injection` reports an
  `NSPredicate`/`NSExpression` format that is interpolated or not a literal, citing 943 for a
  predicate and 917 for an expression, one rule per §2.1. CWE-1333, 943 and 917 move from `gap`
  to covered; all three ids are in this repository's `enabledRules`.

  **Portfolio, measured with this branch's gate** (130 package roots, 11,241 Swift files, copied to
  a scratch directory; third-party clones excluded by remote): `regex-catastrophic` 0;
  `predicate-injection` 1 — SwiftMCPServer `CrossPlatformExpression.swift:18`,
  `NSExpression(format: formula)` reached by businessMathMCP tool arguments, a real defect, so
  the rule lands at error; `regex-from-input` 1 — SwiftExcelFunctions
  `BuiltinTextConversionFunctions.swift:335`, a `REGEXTEST`/`REGEXEXTRACT`/`REGEXREPLACE`
  pattern taken from a worksheet cell, real and a warning by design. Sites whose pattern
  arrives through a parameter of a public helper (ShelfApp's search field, SwiftCLIKit's
  `.pattern(String)`) are not seen: the model is one function wide. See `APatternIsAProgram.md`.
- **The server-surface inventory (`ServerSurface`, new target): what a package exposes to a
  network, as data.** Shared infrastructure from `TheGateIsNotYetAggressive.md` §2.2 item 1 —
  three proposals add columns to it and none built it. Per package, syntactically:
  - **Listeners**, with where they bind: NIO `bind(host:…)` (a host expression resolved to the
    owning type's parameter or property default — `SSHServer.init(host: String = "0.0.0.0")`),
    `NWListener` (its `requiredLocalEndpoint`, or every interface when there is none), Vapor
    `Application.make` (127.0.0.1 unless a `hostname` is assigned), `MCPServer.builder()` and
    library listeners (`HTTPServerTransport`, `SSHServer`) constructed outside their package;
    BSD sockets by hand — a `sockaddr_in`/`sockaddr_in6` whose address is `INADDR_ANY` or
    `in6addr_any`, or any address in a file that calls `listen(2)`.
  - **Handlers**: Vapor routes with method, path and group lineage — guards, authenticators,
    other middleware, `app.middleware.use`, `req.auth.require` — through `grouped`, `group`
    closures and `RouteCollection`s registered in other files (the weaker of two registrations;
    *unknown* when never registered); SwiftMCPServer tools, providers and `MCPHTTPRoute`s with
    the builder's `.authenticator`/`.oauthServer`; SDK `withMethodHandler`; hand-written
    `switch (method, path)` cases in NIOHTTP1 files; `channelRead` on handlers a bootstrap
    installs; WebSocket upgrades.
  - **Settings**: every host literal chosen in source, and every authentication switch — an
    authenticator defaulting to `nil`/`.none`, a flag defaulting to `false`, a flag read from the
    environment, an authenticator passed as `nil` to a listener type.
  - Columns for the later proposals (`bodyCeiling`, `admission`, `credential`, `cors`,
    `responseHeaders`, `errorDetail`) are named keys set by site, so adding one reshapes nothing.
  - Not seen, and said so in the DocC: route composition across helper functions, dynamic
    registration, `if request.path ==` dispatch (pinned as a miss), anything decided at deploy.
  - Built from per-file facts collected in the safety walk's existing parse — one more visitor,
    no second parse — and independent of file order.

  Measured on 109 owned packages: 21 have a listener or a handler — 23 listeners (NIO 7,
  `MCPServer.builder` 9, Vapor 3, `NWListener` 2, `HTTPServerTransport` 1, BSD sockets 1) and 387
  handlers. AccountingApp 6 routes, OptimizerApp 9, site-audit 31 (10 behind a guard or `require`, 16 behind
  only an authenticator, 5 behind middleware the inventory cannot classify); 267 MCP tool rows
  across the builder-based servers, one (VaultService) with its authenticator in source;
  SwiftMCPServer's 11 dispatch cases.
- **`security.bind-all-interfaces` (CWE-1327) and `security.listener-auth-optional`
  (CWE-1188): the inventory's first consumers.** `AHandlerThatAnyoneCanCall.md` §3.1,
  reconciled with `AHandlerSaysWhoMayCallIt.md` per §2.1 of the assessment: one bind rule, the
  authenticator *parameter* rule, and the fail-open *function* rule reduced to the one case only
  it could see — a flag read from the environment.
  - `bind-all-interfaces` is an **error** for `"0.0.0.0"`, `"::"`, `"[::]"` or `""` at a `bind`
    or a `requiredLocalEndpoint = .hostPort(…)`, and for `INADDR_ANY`/`in6addr_any` in a socket
    address, where no caller can narrow it; a **warning** for
    the same literal as a `host`-named default (`@Option` included), a `hostname` assignment, or a
    `host:`/`bindAddress:` argument that reaches a listener, and for an `NWListener` with no
    endpoint. Compared, listed, subscripted and commented literals choose nothing.
  - `listener-auth-optional` is a **warning**, target-wide: an authenticator, `authMode` or
    `authRequired`-style flag defaulting to off, or read from the environment, in a target that
    opens a listener; an authenticator passed as `nil` to a listener type anywhere. Names are
    exact — `author`, `authorization` (a client's credential) and an empty `apiKeys` list, which
    rejects everyone, are not authentication left off.
  - Both report through `SecurityVisitor.report(_:)`, so a `// SECURITY:` reason is validated
    and recorded. A `security.server-surface-coverage` note states the inventory every run,
    zeros included. A listener inherited from SwiftMCPServer is the library's finding, not each
    consumer's. Test targets are skipped.
  - CWE-1327 and CWE-1188 move from `gap` to covered; CWE-306 stays a gap until a handler rule
    reaches it. First rules with an `owaspAPI` column that plainly applies (API8, API2); no Top 10
    2021 column, because MITRE's view lists neither CWE.

  **Portfolio, measured with this branch's gate** (109 owned packages, scratch copies): 14
  findings, no false positives. `bind-all-interfaces` 7 — SwiftMCPServer
  `HTTPServerTransport.swift:215` (error, real), swiftMoE `HTTPServer.swift:61` (error, real: a
  hand-written BSD-socket server on `INADDR_ANY` whose log line says `localhost` — no `grep` for
  `ServerBootstrap(` or `"0.0.0.0"` finds it, and the first measurement of this rule did not
  either), SwiftCLIKit `SSHServer.swift:59` (real),
  GameServer, GameTournament ×2 and VaultService `WebOptions.swift:161` (intended, to be
  acknowledged). `listener-auth-optional` 7 — SwiftMCPServer `HTTPServerTransport.swift:108`,
  `:109`, SwiftCLIKit `SSHConfiguration.swift:46`, GameMCP `MatchHost.swift:142` (real); the
  `MCP_AUTH_REQUIRED` switch at SwiftMCPServer `MCPServer.swift:585`,
  `APIKeyAuthenticator.swift:212` and VaultService `Main.swift:61` (intended, to be acknowledged).
  `server-surface.unprotected-handler` is not implemented: its population is in the hundreds.

- **A cipher is its arguments: `security.broken-cipher`, `security.ecb-mode` (error, CWE-327)
  and `security.homemade-digest` (warning, CWE-1240).** `security.weak-crypto` reads callee
  names; `CCCrypt(kCCEncrypt, kCCAlgorithmDES, kCCOptionECBMode, …)` calls a function whose
  name is fine, and produced no finding.
  - `broken-cipher` reports the constant wherever it appears — `kCCAlgorithmDES`, `3DES`,
    `RC4`, `RC2`, `CAST`, `Blowfish`, `kCCModeRC4` — and CryptoSwift `Blowfish(key:…)` /
    `Rabbit(key:…)`. A qualified reference is one finding, not two.
  - `ecb-mode` reports `kCCOptionECBMode`, `kCCModeECB`, CryptoSwift `ECB()`, and `.ECB` /
    `.ecb` passed as `blockMode:` (only there: `.ecb` is an ordinary case name elsewhere).
  - Neither reports inside a CommonCrypto call whose operation is literally `kCCDecrypt`: the
    algorithm and mode on the decrypt side were chosen by whoever encrypted. This is what keeps
    TextPackage's AES-128-ECB `.itl` reader quiet; the proposal excludes decrypt from `static-iv`
    for the same reason.
  - `homemade-digest` reports a function whose name claims a digest (`hash`, `digest`, `hmac`,
    `mac`, `checksum`, `sha…`, as whole words) and which takes a secret-named parameter, when its
    body names no primitive — read from identifier tokens, so a comment that says "SHA-256" or
    "bcrypt" calls nothing. Delegating to another digest-named function clears it; so does a
    *weak* primitive, which is `weak-crypto`'s finding at the call — one defect, one finding.
  - `weakCryptoPolicy: justified` now governs the two cipher rules as well as `weak-crypto`. A
    `// Justification:` on the line above must pass `JustificationValidator` — the bar
    `// SECURITY:` is held to — and is recorded as an override. Before, `weak-crypto` accepted
    any line containing the marker and recorded nothing.
  - CWE-327 and CWE-1240 move from `gap` to covered in the compliance report.

  **Portfolio, measured with this branch's gate** (94 owned packages, third-party clones
  excluded): `broken-cipher` 0, `ecb-mode` 0, `homemade-digest` 1 — SwiftMCPServer's
  `APIKeyAuthenticator.hashKey`, an XOR fold documented as SHA-256 on the API-key path, a real
  defect. The one `weak-crypto` justification in the portfolio (SwiftExcelFunctions,
  ECMA-376) passes the stronger bar. See `ACipherIsItsArguments.md`.
- **`security.xml-external-entities` (error, CWE-611) and `security.xml-entity-expansion`
  (CWE-776): an XML entity is a file read.** On macOS, `XMLDocument(data:)` with no options loads
  every external entity that does not need the network, so a document that declares
  `<!ENTITY x SYSTEM "file:///…">` gets that file's bytes as its text. No `XMLNode` option stops
  internal expansion: 512 bytes of nested entities expanded to 10⁹ bytes in 1.6 s. `XMLParser`
  refused both in every configuration probed. The portfolio is safe only because it happened to
  use `XMLParser`.

  `xml-external-entities` reports at **error**:
  - `shouldResolveExternalEntities` set to anything but the literal `false`.
  - `externalEntityResolvingPolicy` set to anything but `.never`. This includes `.noNetwork`,
    because a local file is what XXE reads.
  - An `XMLDocument(data:|contentsOf:|xmlString:)` whose `options:` is absent, or is a literal
    without `.nodeLoadExternalEntitiesNever`.
  - `.nodeLoadExternalEntitiesAlways` / `…SameOriginOnly` anywhere. Inside a parse call's options
    this is still one diagnostic for the call.
  - The libxml2 flags `XML_PARSE_NOENT`, `DTDLOAD`, `DTDATTR`, `DTDVALID`, `XINCLUDE`, and
    `xmlSubstituteEntitiesDefault(<non-zero>)`.

  It reports at **warning**:
  - Options the rule cannot see.
  - A `parser(_:resolveExternalEntityName:systemID:)` delegate whose body is not `nil`.

  `xml-entity-expansion` reports `XML_PARSE_HUGE` at **error**. It reports an `XMLDocument` parse
  with no `"<!DOCTYPE"`/`"<!ENTITY"` refusal before it (a `guard`, or an `if` that exits) at
  **warning**, and that half stays a warning: no option clears it, and the rule cannot see trust.

  Both rules report through `report(_:)`, so a `// SECURITY:` reason is validated and recorded as
  an override like every other security rule's. They are on by default, like every security rule
  when `security.enabledRules` is empty, and are added to this repository's own allow-list. A new
  `security.xml-coverage` note states what was examined:
  *examined N XML parse sites · X XMLParser · D XMLDocument · L libxml2 · K configured to load
  external entities · J acknowledged*. The CWE catalogue's 611 and 776 rows move from `gap` to
  enforced.

  **Error on arrival, measured.** The release build ran over copies of 107 of the author's own
  package roots, with forks of third-party code and book samples excluded by origin. It examined
  7,864 files and found **0** findings for either rule. The coverage notes add up to 9 XML
  parse sites, all `XMLParser`: SwiftXLSX 6, SwiftExcelFunctions 1, site-audit 1, ShelfApp 1.
  There were 0 `XMLDocument` and 0 libxml2 sites, which matches the proposal's hand count
  exactly. A tripwire that finds nothing has nothing to stage. See `AnEntityIsAFileRead.md`.
- **Trust has more than three off switches: `security.tls-disabled` widened, four rules beside
  it.** The rule matched `disableEvaluation`, `allowsExpiredCertificates` and
  `allowsExpiredRoots`. None of them appears in any owned repository, and none is URLSession,
  Network.framework, SwiftNIO or AsyncHTTPClient API. The one way certificate validation *is*
  switched off in owned code is NIOSSL's `tlsConfig.certificateVerification = .none`, behind a
  "trust self-signed certificates" flag in three SwiftMCPClient transports. The rule had never
  heard of it.

  | Rule | CWE | Severity | Detects |
  |---|---|---|---|
  | `security.tls-disabled` (widened) | 295, 298 | error | a client's `certificateVerification` set or passed as `.none` / `.none(…)`, including either arm of a ternary and a typed `CertificateVerification` local; `SecTrustSetExceptions`; Alamofire's `DisabledTrustEvaluator` |
  | `security.tls-no-hostname` | 297 | error | `.noHostnameVerification` on a *client* configuration; `validateHost: false` on an evaluator; `SecPolicyCreateSSL(true, nil)`; a basic X.509 policy given to `SecTrustSetPolicies` |
  | `security.trust-handler-accepts-all` | 295 | error | A `urlSession`/`webView` handler with a `URLAuthenticationChallenge` parameter that answers `.useCredential` with `URLCredential(trust:)` and uses the result of no `SecTrustEvaluate*` / `evaluate` call (`_ =`, `try?` and bare statements count as unused); a `sec_protocol_options_set_verify_block` closure that only ever completes `true` |
  | `security.trust-anchors-widened` | 295 | warning | `SecTrustSetAnchorCertificatesOnly(_, false)`. A warning permanently: it undoes pinning, which is a defect only when pinning was the point |
  | `security.ats-disabled` | 319 | error / warning | `Info.plist` App Transport Security exceptions: `NSAllowsArbitraryLoads` (error; a warning when a key that makes the system ignore it is present), web-content and media arbitrary loads, an exception domain allowing cleartext HTTP, an exception domain's minimum TLS below 1.2 (warnings) |

  The Swift rules report through `SecurityVisitor.report(_:)`, so a `// SECURITY:` reason is
  validated and recorded like every other security acknowledgement. A property list keeps no
  comments, so `ats-disabled` is acknowledged per domain with the new
  `security.atsAllowedInsecureDomains`, recorded as an override. There is deliberately no
  acknowledgement for the global key.

  `ats-disabled` is CWE-319, not 295. ATS decides whether cleartext and weak TLS are
  *permitted*, and switching it off leaves certificate validation on an `https` request intact.
  The plist pass reads every `Info.plist` and `*-Info.plist` that `SourceWalker` reaches. The
  walk now returns them as `propertyLists`, so `Pods/`, `.build/`, git-ignored trees and nested
  packages are skipped for the same reasons a `.swift` file there is. The safety checker's
  cache fingerprint includes them through
  `SourceCacheInputs.wholeSourceAndPropertyLists`; leaving them out would let an edited
  `Info.plist` replay a stale pass.

  **Two departures from the proposal, both from reading the libraries rather than recalling
  them.**
  - A *server* configuration is exempt from both mode findings. On a server
    `certificateVerification` governs client certificates. `.none` is NIOSSL's own server
    default, and VaultService and SwiftMCPServer both build one. `.noHostnameVerification` is what
    NIOSSL's `makeServerConfigurationWithMTLS` sets. A receiver initialised from
    `makeServerConfiguration…` / `forServer…`, or a call so named, is a server.
  - `performDefaultValidation: false` is not a hostname finding. Alamofire documents
    `validateHost` as validating the host "even if `performDefaultValidation` is `false`", and
    its evaluators do exactly that. Run against Alamofire's own tests, the label produced 27
    findings, and in none of them was the host left unchecked.

  CWE-297 moves from `gap` to `enforced` in the CWE catalogue. 295 and 319 were already
  covered. Titles were checked against the committed MITRE 4.20 snapshot. Proposal:
  `TrustHasMoreThanThreeOffSwitches.md`.

  **Measured before choosing severities.** The branch's safety checker ran read-only
  (`--foreign`, every rule on) over every directory under the development root with a
  `Package.swift` or `.xcodeproj`. Archived projects, playgrounds, `.build` and worktrees were
  excluded. That was 253 owned or unremoted roots and 204 third-party clones.
  - **Owned: 8 findings, all accurate.**
    - `tls-disabled` ×3 in SwiftMCPClient (`HTTPSSETransport.swift:394`,
      `StreamableHTTPTransport.swift:685`, `WebSocketTransport.swift:66`). These are the
      proposal's three: a "trust self-signed certificates" flag that verifies nothing. They are
      real defects with a one-line fix (`additionalTrustRoots`, keep `.fullVerification`).
    - `ats-disabled` ×5. Four copies of the *iOS Programming* 6th edition Photorama solution, and
      an unremoted copy of KexpTVStream. In each `NSAllowsArbitraryLoads` really is `true`.
      Neither tree adopts the gate.
    - `tls-no-hostname`, `trust-handler-accepts-all` and `trust-anchors-widened`: 0. VaultService,
      SwiftMCPServer, swift-oauth, site-audit and GeoSEOMCP build NIOSSL *server* configurations
      with the defaults and implement no URLSession trust delegate.
  - **Third-party, as false-positive evidence.**
    - `ats-disabled` ×6, all accurate: KexpTVStream, NetNewsWire for Mac and iOS, OpenEmu,
      seeso-appletv, and TCA's case studies.
    - `tls-disabled` ×3, Alamofire's tests of `DisabledTrustEvaluator`.
    - `tls-no-hostname` ×17, all accurate. One is Alamofire's own `SecPolicyCreateSSL(true,
      nil)`, the policy it uses when told not to validate the host. Sixteen are its tests'
      `validateHost: false`.
    - The 27 `performDefaultValidation: false` findings described above were wrong and are gone.

  Every finding is accurate, so the destination severities apply on arrival: error, with
  `trust-anchors-widened` a warning. A rule called `tls-disabled` that stayed silent about
  disabled TLS should not then spend a release being polite about it.
  SwiftMCPClient's three are the expected red.
- **`security.archive-path-escape` (error, CWE-22) and `security.archive-symlink` (error,
  CWE-59): zip-slip, as a tripwire.** An archive entry's name is a claim its author made.
  `archive-path-escape` reports that name joined onto a destination (`appendingPathComponent`,
  `appending(path:)`, `appending(component:)`, `URL(fileURLWithPath:relativeTo:)`, or
  `NSString.appendingPathComponent`) inside a loop over an archive, and then written in the
  same loop (`write(to:)`, `createFile`, `createDirectory`, `FileHandle(forWriting…)`,
  `copyItem`, `moveItem`, `createSymbolicLink`, `extract`, or `fopen` with a write mode).
  A loop is "over an archive" in one of two ways. A `for` loop or `forEach`/`map` closure counts
  when the identifiers of its sequence (and of that sequence's declaration) contain an archive
  word: `zip`, `archive`, `unarchive`, `unzip`, `tar`, `tarball`, `minizip` or `cpio`, as whole
  camel-case words, so `target` is not `tar`. A `while`/`repeat` loop counts when it calls a
  minizip or libarchive cursor. It also reports `unzip -:` and `tar -P` / `--absolute-paths` /
  `--insecure` / `--absolute-names`. Each is correlated to its executable by variable, so
  unzip's `-P` (a password) is not tar's.

  The rule is cleared by a check before the write on the joined path. `isContained(in:)` or a
  function in `security.containmentCheckers` clears it on its own, because both standardise by
  contract. `pathComponents.starts(with:)` or a separated prefix clears it only on a path
  that was standardised, since `a/b/../../etc` has components that start with `a`. A finding
  says which half is missing. Where `path-traversal` would report the same join, only the archive
  rule reports.

  `archive-symlink` reports `createSymbolicLink` in an archive loop whose target the entry chose,
  with no such check on the target. It also reports `symlinksValidWithin: .rootFS` and
  `allowUncontainedSymlinks: true`, which switch ZIPFoundation's own check off.

  Both are on by default, like every `security.*` rule (an empty `enabledRules` enables all),
  and both are enabled in this repository's allow-list. They are new ids, so the deployed
  binary has no old mechanism for the name to bind to. CWE-59 moves from `gap` to `enforced`.
  **Measured before release:** the branch binary ran `--check safety` with every rule enabled
  over scratch copies of 131 of the author's package roots (9,133 Swift files; third-party
  clones excluded by remote) and found **zero findings**. The first run found 20, all one
  false positive: `development-guidelines/setup.swift` loops over literal directory names, one
  of them `"05_99_ARCHIVE"`. Now only identifiers count as vocabulary, and a regression test
  pins it. The rules fire on the
  real defect: marmelroy/Zip 2.1.2's `unzipFile` (`Zip.swift:179`, GHSA-g454-wj9r-jpg4).
  ZIPFoundation's extraction code is clean, because it uses `isContained(in:)`. Its one finding is a test
  that passes `allowUncontainedSymlinks: true` deliberately. That also confirms the spelling,
  which the proposal had marked unverified. The proposal's size and decompression rules are
  Phase 3 and not part of this change. See `AnArchiveDescribesItself.md` §4.1, §4.2.
- **`SensitiveName` and `SecurityContext` in `QualityGateCore`: one sensitive-name matcher and
  one security-context predicate** (`ideas/TheGateIsNotYetAggressive.md` §2.1 last row, §2.2
  item 5). This is shared infrastructure for the Wave B rules, and adds no rules itself.
  - `SensitiveName.classify(_:restrictedTo:additionalTerms:)` splits an identifier or key in
    any spelling (`apiKey`, `API_KEY`, `x-api-key`, `auth.token`, `"api_key"`) into whole
    words. It matches terms as runs of whole words, never as substrings: `tokenizer`,
    `secretary`, `keyboard`, `passwordless` and `apiKeyboard` match nothing. It answers three
    questions:
    - `namesSecret`: a secret word anywhere in the name, which is what the shipped rules ask.
    - `headCategory`: whether the secret is the head of the name. `accessToken` is a token;
      `tokenCount` and `inputTokens` are not. `PublicIsAClaimAboutTheValue` needs this.
    - `descriptor`: `keyName`, `sessionExpiry`, `maxTokens`. `ASeedIsNotASecret` needs this.
  - The vocabulary is the union of every list the gate shipped or a proposal defined. It
    has 48 terms in five categories: credential, password, key material, security
    parameter and personal data. Every term records its origin, and `key`, `state` and
    `pin` are weak.
  - `SecurityContext.evaluate(_:)` is `ASeedIsNotASecret` §3.1, made syntax-free and
    decidable. A value is in a security context when its binding, argument label or
    returning function carries a strong security word and no descriptor. A weak word
    counts only inside an auth- or crypto-named function or type. Separately, the value
    argument of a header, cookie or query sink is always in context. An enclosing scope
    alone is not enough.
  - Tested by 36 table-driven tests covering every term, the substring traps, both clauses
    of the predicate and the proposals' own corpus cases.

- **`--fix` for `xctest-import`: a test file converted from XCTest to Swift Testing, in place.**
  `TestQualityAuditor` is now a `FixableChecker`. The conversion works on the syntax tree, so
  a fixture string that contains an XCTest file is never rewritten. That was the failure of
  the script behind `1edc66e`. Each file is checked before it is written:
  - **No test may be orphaned.** The "before" count is taken independently of the
    conversion, because a test that loses its `@Test` stops running without failing.
  - **The result must parse.**
  - **The gate's own `exact-double-equality` detector must pass the output.** A converted
    exact `XCTAssertEqual` on `Double` becomes `a.isEqual(to: b)`: the same claim, named.

  `XCTSkip`, expectations, `measure`, and nil checks that can never fail are left in place and
  returned unfixed with an instruction each. See *Migrating to Swift Testing with --fix*.

  **Validated on SwiftExcelFunctions before its migration** (130 files, 2,018 tests):
  - All 2,018 tests converted, and the result builds with no warnings once the residue is
    decided: 39 `XCTSkip`s and one vacuous `XCTAssertNotNil`, plus one cross-file `try`
    inside `#require` that the compiler named.
  - Its tests behave as the hand migration's did, apart from the eleven deep-recursion
    tests that overflow the cooperative pool's stack. The article explains why no source
    check can see that.

  The validation found four defects before this shipped, each now a regression test:
  - Tests in an `extension` of the suite were missed, and the first orphan check, counted
    from the conversion itself, missed them too.
  - `try` on a named comparison covered only its left side.
  - Optional operands could not take `isEqual(to:)`.
  - Two untyped array literals were ambiguous to `#expect`.
- **CWE is a fourth catalogue, and the gate can now say which weaknesses it covers.** Until now
  CWE lived in one place — `SecurityRuleManifest`, ten `security.*` rules drawn from the OWASP
  *Mobile* Top 10 — and every other rule that is plainly about a named weakness was untagged.
  `force-unwrap`, `fallback.int-conversion-unguarded`, `pointer-escape.*`, `liveness.unbounded-wait`:
  none of them said so anywhere a report could read.

  `cwe.catalog.json` and `rule-to-cwe.mapping.json` go through the machinery that already maps
  rules to SOC 2, ISO 27001 and HIPAA, so nothing new validates them: a mapping to a rule that
  does not exist, or to a CWE the catalogue does not list, is the same `control-mapping` error it
  always was. 69 rules were mapped to 38 weaknesses when this entry was written; 70 now, with
  `pointer-escape.assigned-to-outer-member` (below) mapped to CWE-825 like its siblings.

  The half that matters is the other one. The catalogue also lists **48 weaknesses no rule
  reaches** — XXE, deserialisation, integer overflow, unchecked loop bounds, output encoding,
  missing authentication and the rest — and `quality-gate compliance` reports each as `gap`, on
  every run. Two more are listed as out of static reach. The absence of a rule is now a line in
  a report rather than something a person has to notice.

  Every id and title was fetched from cwe.mitre.org (CWE 4.20) on 2026-10-01; none is from
  memory. Ids MITRE marks *Discouraged* or *Prohibited* for mapping are not used.

### Added

- **`pointer-escape.assigned-to-outer-member` (error, CWE-825): a pointer stored into a field of
  an outer variable that is read after the with-block returns.** SwiftZIP's zlib path set
  `stream.next_in = srcBuf.baseAddress` inside `withUnsafeMutableBufferPointer` and called
  `deflate(&stream, …)` after it — undefined behaviour that passed the gate, because the
  auditor only modelled a *bare* outer variable, `self.x` and `Type.x` as assignment targets.
  `stream.next_in`, `outer.a.b` and `buf[0]` fell through as "unknown".

  Storing a field is how C APIs are driven, so the rule is conditional. It reports when the root
  is not a local of the enclosing function (parameter, property, global — it outlives the call),
  or when the scope declaring the root references it after the call of the block that *lent*
  the pointer, or anywhere in a loop between the two. References to a disjoint field
  (`stream.total_out` after `stream.next_in`) and plain overwrites do not count; `&stream`, a
  bare `stream` and `stream.method()` do. A `defer` written before the block is not counted, so
  the correct shape's `defer { inflateEnd(&stream) }` stays clean — a known gap, chosen. The
  full rule is in the auditor's doc comment and the guide.

  **Measured.** SwiftZIP before its fix (`Deflate.swift` as shipped in 0.8.0): **4 findings**,
  lines 136 and 143 (`compressWithZlib`) and 189 and 194 (`decompressWithZlib`); `ZlibStream`,
  which nests the call inside both blocks, is clean, as is SwiftZIP after its fix. swiftMoE,
  GameAI, SwiftCLIKit, VaultService, BusinessMath and firmware-package, plus swift-nio and
  swift-collections as heavy third-party users of `withUnsafe*`: **no new finding**. The one
  false positive the first measurement found (GameAI, `dest[i] = floatBuf[i]` — an element
  copy) is fixed below and pinned by a test.

- **`security.path-containment-by-prefix` (error, CWE-22 and CWE-187).** A containment check
  written `path.hasPrefix(base)` admits `/base-evil`, and a prefix test does not follow a
  symbolic link out of the directory. It is reported where it decides something — a `guard`,
  `if` or `while` condition, or a one-expression predicate closure — and not where it computes a
  relative path. GameAI had it four times (fixed), VaultService and GraphStorePackage have it, and
  two of the comments beside it read *"CWE-22 prefix guard"*. A separator added through a local
  (`let prefix = root.hasSuffix("/") ? root : root + "/"`), a loop over literal prefixes, and a
  name that merely contains a path word (`base64SentinelPrefix`) are not reported, nor is a
  segment that is a generated identifier (`UUID().uuidString`, a process's unique string) — each was a
  false positive in the portfolio measurement before release. Measured across 80 repositories
  with this release: **29 findings in 10 repositories**, every one read and every one the
  pattern — and every one fixed in its repository before release, along with the security
  findings that `// SAFETY:` had been answering. A comparison of this gate against 3.3.0 across
  80 repositories then reports **no new security finding anywhere**.

### Changed

- **`fp-division-unguarded` judges the division, not its spelling.** Two changes that ship
  together, because either alone is worse than neither (`ALocalIsNotAGuard.md`).
  - *A `let` carries the evidence of its initializer.* `x / Double(n)` was examined and
    `let d = Double(n); x / d` was not: binding a conversion to a name demoted it to "inferred",
    and the rule reads only direct evidence. A divisor escaped by having a name. Now both are
    examined. A local bound from a file-local function's return type is still not followed, and
    arithmetic (`let d = a - b`) is still not evidence on either side of the `=`.
  - *A guard is read in the spellings people write, and in order.* The rule's own guard
    collector is retired; it now reads the one `fallback.*` already used. Newly recognised:
    `xs.isEmpty == false`, `xs.isEmpty ? 0 : s / Double(xs.count)` and `if xs.isEmpty { return }`
    (any `isEmpty` is a question about `count`); `n >= 1`, `4 <= n`, `0 < n`; `d == 0 ? 0 : x / d`
    and `if span <= 0 { … } else { … / span }`; a guard on `values.count` clearing a division by
    `let count = Double(values.count)`; and a divisor of `max(n, 1)`. **Newly reported:** a
    division whose only check comes *after* it. The old collector was order-blind, so
    `let r = x / Double(n); if n > 0 { return r }` passed.
  - Severity is unchanged (warning). Expect findings to move in both directions on arrival: a
    conversion-bound divisor with no guard is new, and a `// fp-safety:disable` on a line whose
    guard is now read no longer suppresses anything and can be deleted.
- **`fp-division-unguarded` examines a division by a parameter** (`ParametersDivideToo.md`).
  `func f(x: Double, d: Double) -> Double { x / d }` was never looked at: parameters were not
  bound at all, so a division by one was examined only when its numerator happened to be a
  literal or a conversion. The Guide's first example of a flagged division was not flagged. A
  type written in a signature — `Double`, `Float`, `CGFloat`, `Float16`, `Float80`, `Decimal`,
  through `inout` / `borrowing` / `consuming`, with or without a default — is now divisor
  evidence in functions, initializers, subscripts and typed closures. Warning, as before.
  - *The guard belongs in the function that divides.* Any check before the division counts,
    `precondition` and `assert` included; a documented `- Precondition:` alone does not. For a
    helper whose callers have all checked, the intended answer is `assert`, not a marker.
  - *Deliberately not moved:* a parameter in the numerator is not evidence (`x / (a - b)` stays
    unexamined), `fp-equality` does not read a signature, and generic parameters, typealiases
    and stored properties below their use are as they were.
  - *A declaration of `/` or `/=` is not a use of it* and is not examined.
- **`fallback.*` reads the same facts, tightened.** The shared collector used to record "safe to
  divide by" for `x != e` and `x > e` with *any* `e`. `segLen > n` is a comparison, not a
  threshold, and it was clearing divisions by `segLen` by coincidence. `!=` and `==` now need a
  zero on the other side; `>` / `<` need a literal (bare, or in a conversion such as `T(0)`), a
  product of literals, or `.ulpOfOne` / `.leastNonzeroMagnitude` / `.leastNormalMagnitude`; `>=`
  needs a literal above zero. It also gains what the division rule gained — `isEmpty`, `>=`,
  `== 0`, `<= 0` — so a quotient by a count that was checked for emptiness is no longer a new
  place for a NaN to come from.
- **`task-captures-self-no-isolation` and `dispatch-queue-in-actor` apply inside unannotated
  extensions of `@MainActor` types and actors declared in the same package.** An extension took
  its isolation from its own attribute list, so an extension of an actor was never isolated,
  an extension of a `@MainActor` class was isolated only if it repeated the attribute, and even
  then implicit-`self` property access was invisible because the property set was empty. A
  pre-pass now reads every type declaration in the run, and an extension resolves the type it
  extends by name: its own module first, then the modules its file imports. A rule widening:
  code that passed can now fail.
  - Unknown means unchanged. A type declared in the SDK or a dependency, a module the file does
    not import, a typealias, and a name whose declarations disagree on isolation all leave the
    extension non-isolated, as before. So does an attribute that may name another global actor.
  - `nonisolated extension` (SE-0449) is honoured; a type nested in an isolated extension does
    not inherit.
  - Not covered: isolation inherited from a superclass or a `@MainActor` protocol, default
    main-actor isolation (SE-0466), and custom global actors.
- **`SyntaxScope`, a new target, holds the lexical-scope code.** `LexicalScope` and the
  pattern-name finder move out of `RecursionAuditor` unchanged, joined by
  `visibleBindings(at:)`, which answers "what local names can code at this node see?" by
  walking up to the enclosing type. SwiftSyntax only. `RecursionAuditor` depends on it and
  behaves as before; its suite is unchanged. 120 targets, 60 source and 60 test.
  It has a DocC catalogue, so `doc-lint` checks its symbol links and the master plan's roster
  takes its description from the abstract, where a placeholder stood at first.
- **`task-captures-self-no-isolation` recognises `self?.` and `self!.` receivers.** Previously
  only `self.` and stored-property names. `Task { [weak self] in self?.sync() }` passed while
  `Task { self.sync() }` was reported, though a weak capture changes how long the object lives
  and not when the body runs. A rule widening: code that passed can now fail. An awaited call
  through `self?` is still left alone. The guide's suppression list no longer recommends
  `await self.method()`, which the same guide explains is not a fix.
- **`--strict` fails on every warning the summary counts.** The summary counted warning
  *diagnostics*; the exit code read checker *statuses*. Nineteen checkers compute their status
  from errors alone, so a warning from one of them (`recursion`, `consistency` above its
  threshold, and others) was printed, counted, and did not gate — unless the repository
  configured any override at all, which recomputed the status as a side effect.
  BioReadoutsKit-HRBLE printed `0 error(s), 4 warning(s)` under `--strict` and exited 0. Proposal:
  `plans/proposals/StrictMeansTheExitCode.md` in the companion repository.
  - `CheckResult.reconciled()` raises a result's status to what its diagnostics say: `.passed`
    carrying a warning becomes `.warning`. It never lowers, and `.skipped` and `.failed` are
    left alone. The runner applies it to every result, fresh or replayed from cache, and the
    CLI applies it to the post-run `consistency` result.
  - `RunTally` computes the counts and the verdict once. The terminal summary, the JSON summary
    and the exit code all read it, and under `--strict` the verdict reads `warnings` — the same
    stored number the summary prints. The verdict line names it:
    `❌ Quality Gate: FAILED (--strict: 4 warnings)`.
  - A `.warning` status with no warning-severity finding gains one,
    `gate.status-without-finding`, so that run no longer fails `--strict` over a summary that
    prints `0 warning(s)`. `consistency` was its one producer and now emits its own warning,
    `consistency-below-threshold`, when the score is under the threshold. The `consistency-score`
    note is unchanged; telemetry parses it. With any override configured, a below-threshold
    `consistency` result used to be recomputed to `.passed`; it now stays `.warning`.
  - **A warning on a skipped checker counts.** `doc-code` and `doc-comment-code` skip with a
    `module-unavailable` warning when the module they compile against is not built. The status
    stays `SKIPPED`, but the warning is in the count, so **`quality-gate --strict --check doc-code`
    on a cold `.build` now fails**; it used to exit 0 having examined no fence. Run `build`
    first. The decision is one constant, `RunTally.countsWarningsOnSkippedResults`.
  - The baseline ledger reconciles before it reads a result's status, so a warning that
    `quality-gate adopt` recorded on a checker reporting `PASSED` is covered as debt instead of
    gating under `--strict` with its record unread.
  - Statuses in telemetry move from `passed` to `warning` for the errors-only checkers that
    warn, so per-checker pass rates step on the day this deploys. No schema change. JSON field
    names are unchanged: `warnings` is the number of checkers that warned, `totalWarnings` the
    number of warning findings.
  - Not changed: `safety` and `concurrency` still fail on warnings without `--strict`. A
    warning the compiler did not re-emit on a warm build is still not seen.
- **A checker that carries an error fails, whatever status it reported.** The remaining rows of
  `CheckResult.reconciled()`: a `.passed` or `.warning` result with an error-severity diagnostic
  becomes `.failed`. `1 error(s)` above `✅ Quality Gate: PASSED` is the same disagreement as a
  counted warning that does not gate. **This is the one part of the `--strict` work that changes
  a run without `--strict`**: such a run now exits 1 and, without `--continue-on-failure`, stops
  at that checker. A skipped result is left alone. It is its own commit so it can be reverted
  without the rest; the portfolio count of such results (the proposal's §4.3 (b)) has not been
  measured.
- **`--check a,b` works, and a selection the gate cannot honour is an error.** `--check a,b`
  arrived as the one id `a,b`, matched nothing, printed `No checkers enabled. Nothing to do.`
  and exited 0. That is the form `coding_rules.md` documents for the security audit
  (`--check safety,fp-safety,stochastic-determinism`), so every audit run as written examined
  nothing.
  - Values of `--check`, `--exclude`, `enabledCheckers`, `excludedCheckers` and
    `includedCheckers` are split on commas. `--check a,b`, `--check a b` and
    `--check a --check b` mean the same thing.
  - An id in `--check` or `--exclude` that names no checker exits **64** and names the id, with
    the nearest real id when one is close. Nothing runs: `--check recursion --check bogus` used
    to run `recursion` alone and pass.
  - An unknown id in `enabledCheckers` exits 1, when that list is what selects. An unknown id in
    `excludedCheckers` or `includedCheckers` is a notice on stderr.
  - An empty selection is never exit 0: 64 when `--exclude` emptied it, 1 when the
    configuration or a `--profile` did.
  - **`--exclude` now narrows an explicit `--check`.** `--check a b --exclude b` runs `a`; it
    used to run both. `excludedCheckers` in the configuration still does not refuse a checker
    named with `--check`.
  - `--check disk-clean` keeps its message and exit 1. `--exclude disk-clean` is accepted with
    a notice.

- **A compiler warning makes `build` and `xcode-build` report WARNING, not PASSED.** A
  successful build with warnings was counted in the summary while the checker's line stayed
  green, so a run whose job is zero warnings could read as clean. The run still passes
  without `--strict` and fails under it, the same as every other checker that warns.
  Caveats: an incremental build re-emits a warning only when its file recompiles, so the
  status appears on the run that compiles the file. Local path dependencies' warnings
  count too (SwiftPM hides only remote dependencies'); use `vendorPaths` for those.
  The first caveat no longer holds for `build` — see *Fixed*, "`build` reports compiler
  warnings in files the build did not recompile". It still holds for `xcode-build`.
- **A warning printed by two compile jobs is counted once.** Emit-module and the compile job
  both report a warning in a declaration, so two deprecation warnings were counted as four.
  `build` findings are now keyed on path, line, column, severity and message. Expect counts to
  fall where they were doubled.
- **`security.homemade-digest` names secrets through `SensitiveName`.** Its local list
  (`password`, `passwd`, `passphrase`, `pin`, `secret`, `token`, `key`, `apikey`, `credential`)
  is gone; a parameter is secret-named when it names a strong credential, password or
  key-material term, or the weak `pin` / `key` the old list carried. Portfolio findings before and
  after: the same one (SwiftMCPServer `APIKeyAuthenticator.swift:176`, `hashKey`).

- **`security.hardcoded-secret` and `keychain-secrets` now use `SensitiveName`.** Both keep
  the words they shipped with, selected by origin. Widening them to the union vocabulary
  was measured and declined: over the portfolio it added 19 `hardcoded-secret` findings,
  all of them OAuth constants, header names, a regex and test fixtures, and removed none.
  - `hardcoded-secret` matches whole words instead of `name.lowercased().contains(pattern)`.
    `tokenizer`, `BPETokenizer`, `secretary`, `secretly`, `credentialed` and
    `kSecReturnData` are no longer credentials. `token1`, `secret123` and run-together
    `accesstoken` still are, because letters and digits now split.
  - `keychain-secrets` finds compounds as whole-word runs, not substrings of the joined
    name, so `apiKeyboardLayout` is no longer a secret. `token1` now is.
    - Plurals behave as before: `apiKeys` and `access_tokens` match. `tokens` and
      `maxTokens` do not.
    - An `extraPatterns` compound such as `license_key` now matches `licenseKey`.
  - `secretPatterns` is now additive. Listing fewer words no longer removes any, so a
    security rule cannot be weakened by configuration.
  - **Portfolio sweep:** 101 first-party packages, `safety` + `keychain-secrets` +
    `logging`, run before and after on read-only copies. The findings are identical.
  - **Predicate sweep:** the old and new predicates were run over all 111,209 distinct
    identifiers and string literals in those packages.
    - Every `hardcoded-secret` name the new code drops is a substring false positive from
      the list above.
    - Its three additions are hyphenated strings, which can't be Swift identifiers.
    - `keychain-secrets` gains 14 digit-suffixed names (`token1`, `secret123`) and loses none.

- **A `// SECURITY:` acknowledgement must give a reason, and is always recorded.** Any security
  finding used to be silenced by the bare marker on its line or the one above — no reason
  required — and nine of the ten rules returned without a trace, so the exemption appeared in
  no report and no telemetry. Every security rule now reports through one path: the text after
  the marker is checked with `JustificationValidator`, the same eight-word, no-boilerplate bar
  `concurrency.*` justifications already meet. A reason that passes is recorded as a
  `DiagnosticOverride`. One that does not leaves the finding standing at its own severity, with
  a sentence naming the marker's line and why it was refused.

  **This will turn repositories red.** Across the 98 repositories carrying `.quality-gate.yml`,
  about 110 `// SECURITY:` comments exist and **39 are shorter than eight words** — two read
  *"CWE-22 prefix guard"*, which is the `hasPrefix` containment check the CWE sweep identifies
  as itself defective. Each will be reported on its next run with the line and the reason.
  Rewrite the sentence; the finding was always there.
- **`// SAFETY:` no longer silences security rules.** `SafetyAuditor` passed
  `safetyExemptions + ["// SECURITY:"]` to the security visitor, so a marker written to excuse a
  force unwrap also excused a hard-coded secret on the same line. The security visitor now
  accepts `// SECURITY:` only. Two existing tests asserted the old behaviour and now assert the
  new one.

- **`security.path-traversal` reports a join, not every dynamic path.** It flagged any
  `FileManager` call whose path was not a literal: **238** findings in this repository, nearly
  all existence probes or paths received whole, and following its own `suggestedFix` did not
  silence it — so it was switched off here and could not be left on anywhere it was not noise.
  It now reports a segment someone else chose (not a literal, not a loop variable over literals,
  not a name just listed from the directory) joined onto a directory and then read, written,
  listed, created or removed; existence probes are no longer sinks. A sound containment check on
  the joined path clears it — `pathComponents.starts(with:)`, `isContained(in:)`, a prefix test
  *with* the separator, or a function in the new `security.containmentCheckers` list, as a
  condition or as a throwing statement. Here: **238 → 11**. Both rules stay out of this
  repository's `enabledRules` until the release is deployed: the pre-commit hook runs the
  deployed binary, whose `path-traversal` is the old one.

- **`SecurityRule` carries a CWE list and three OWASP columns.** `cwe: String` became `cwes:
  [String]` (primary first; `cwe` remains as the primary), and `owaspCategory` — documented as
  the Mobile list — became `owaspMobile`, beside new `owaspTop10` and `owaspAPI`. Every one of
  the 22 security proposals dated 2026-10-01 had to work around the old shape: server rules have
  no honest Mobile category, and some rules are more than one weakness. The ten shipped rules'
  Top 10 categories are taken from MITRE's OWASP Top Ten 2021 view, not assigned.
  `security.tls-disabled` gains CWE-298 (*Improper Validation of Certificate Expiration*) for its
  `allowsExpired…` forms. The Mobile M4 title is now spelled as OWASP spells it. The Semgrep
  export emits every CWE and column. `owaspCategory` is deprecated, not removed.
- **The CWE catalogue lists the whole problem, not the first draft of it.** It held 88 ids and
  reported 48 gaps. It now holds 177 — every weakness `CWEApplicabilitySweep.md` classifies as
  statically checkable and every CWE the 22 proposals map a rule to — and reports **137 gaps**,
  39 covered, 1 out of reach. Titles and mapping status come from MITRE's catalogue (4.20), and
  `cwe-4.20.snapshot.json` is committed beside it so a test holds every title to MITRE's and
  refuses any id MITRE discourages or prohibits for mapping (CWE-1426 and CWE-114 were excluded
  on that ground). CWE-307 moves from out-of-reach to gap: a rule for it is now proposed.
- **`logging.missing-privacy` suggests `.private` first.** It read *"Add privacy: .public or
  privacy: .private"*, and the portfolio took the first word: 758 `.public` against 10
  `.private`.

- **`security.weak-crypto` is CWE-328, not 327.** The rule matches MD5 and SHA-1 and nothing
  else; 328 is *Use of Weak Hash*, 327 is its parent class. The diagnostic's message changes
  accordingly.
- **`security.insecure-keychain` is CWE-922, not 311.** MITRE marks 311 (*Missing Encryption of
  Sensitive Data*) discouraged for mapping, and it is not the defect: a keychain item with
  `kSecAttrAccessibleAlways` is encrypted, and readable while the device is locked. The
  diagnostic's message changes accordingly.
- **A security diagnostic takes its CWE from the manifest.** Both messages above spelled the
  number in a string literal, so the manifest, the message and now the mapping were three places
  to state one fact. `SecurityRuleManifest.cwe(for:)` is the one the message reads, and a test
  holds the manifest and the mapping to each other.

### Fixed

- **`security.ssrf`: a host carried into a value and compared is now read as a host check.** A
  same-origin check written by copying scheme, host and port out of each URL into a small
  `Equatable` value and comparing the two — `guard Origin(endpoint) == Origin(base) else { throw … }`
  — was reported as "no check on its host", and its author had to respell a correct check as
  `endpoint.host?.lowercased() == expectedHost` to satisfy the rule. The rule read two things: the
  host compared directly, and the URL handed to a validator. It now also reads a **value made from
  the host that is then compared or switched on** (`AURLIsNotARequest.md` §12):
  - a URL handed whole to an initialiser or function that **carries** its parameter's host — one
    that stores it in a property, passes it to `self.init`, or returns a value or string made
    from it. Carriers are computed by the package-wide join, as validators are, so the type may
    be in another file; a function that compares two carried values (`sameOrigin(_:as:)`) is a
    validator;
  - the host given directly to an initialiser or a tuple — `Endpoint(host: url.host) == expected`,
    `(url.scheme, url.host, url.port) == …` — or interpolated into a string that is compared;
  - any of those bound to a name first, and the host itself bound through more than one name
    (`let host = url.host`, then `let lowered = host.lowercased()` — one step was followed before,
    two were not);
  - a question asked of `URLComponents(url: url, …)` or `URLRequest(url: url)`, which is now a
    question about `url`.

  What still clears nothing, each pinned by a test: the host logged; the host or a value carrying
  it bound and never compared; a carried value compared with `nil`; `url.host != nil`; a scheme
  check, direct or carried (`SchemeOnly(url) == SchemeOnly(base)`); a comparison made after the
  request. Measured on the 98 gate-configured repositories with the previous binary and this one:
  no `security.ssrf` finding appears and none disappears — the one site that prompted this had
  already been respelled — so the change is exercised by its fixtures and by a scratch copy of
  that site in its original form.
- **`security.ssrf`: connections to a host *string* were measured and are deliberately not
  reported.** `connect(host:port:)`, `RedisConfiguration(hostname:)`, `NWConnection(host:port:)`
  and a `URLComponents` whose `host` is assigned have no URL at the sink, and the redesign listed
  two such connections as misses. A census of the portfolio found 12 outbound host-string
  connections and 44 component-host assignments; every non-literal host is one the operator
  configured (three database and cache hosts from the environment; a client library whose callers
  are a text field and a command-line argument) and **none** is chosen by a request. A rule would
  report nothing at its error tier and only intended behaviour below it, so none was written; the
  design that was considered and the table it was held against are `AURLIsNotARequest.md` §11.
- **`xcode-build` failed inside a git hook and passed when run by hand.** Twice on 2026-10-06
  a push from a linked worktree was refused by its own pre-push hook with `Checker failed:
  Configuration error: xcodebuild -list failed: … Could not resolve package dependencies:
  Couldn’t check out revision ‘1abee275…’`, and `quality-gate --check xcode-build` in the
  same directory a minute later passed. git exports `GIT_DIR` to every hook of a linked
  worktree; the checker spawned `xcodebuild` inheriting it; and `xcodebuild` resolves package
  dependencies by running git, which obeyed it and tried to check each dependency out of the
  project's own repository. It needs *unresolved* packages, so it showed only in a fresh
  worktree and one run by hand "fixed" it.
  - **Measured, one variable at a time**, on a scratch package with one unresolved
    dependency, for both `xcodebuild -list` and `swift build`: `GIT_DIR` gives the message
    above (`fatal: unable to read tree`); `GIT_WORK_TREE` gives `Failed to clone repository …
    working tree … already exists`; an absolute `GIT_INDEX_FILE` on its own lets the tool
    **exit 0** and leaves the hooked repository's index holding the dependency's 70 files
    where the project's 6 had been; `GIT_PREFIX`, `GIT_EXEC_PATH` and `GIT_EDITOR` do nothing.
    An ordinary clone's hooks do not set `GIT_DIR`, which is why this was a worktree bug.
  - **It was never only `xcode-build`.** `swift build` and `swift test` fail identically. They
    had not, because `.build` was usually resolved by the time a hook ran, whereas
    `xcodebuild` resolves into DerivedData, which a new worktree does not have.
  - **One shared rule, `ChildProcessEnvironment.withoutGitRepositoryScope(_:)`** in
    `QualityGateCore`, now supplies the environment for every build tool the gate launches:
    `xcode-build` (all three `xcodebuild` launches), `build`, `test`, `doc-lint`,
    `swift-version`'s verification build, `unreachable`'s `swift package describe`, and the
    index-store builds. It removes fourteen variables: the thirteen that name a repository,
    its work tree, its index or its object store — `GIT_DIR`, `GIT_WORK_TREE`, `GIT_INDEX_FILE`,
    `GIT_PREFIX`, `GIT_COMMON_DIR`, `GIT_OBJECT_DIRECTORY`,
    `GIT_ALTERNATE_OBJECT_DIRECTORIES`, `GIT_QUARANTINE_PATH`, `GIT_IMPLICIT_WORK_TREE`,
    `GIT_GRAFT_FILE`, `GIT_SHALLOW_FILE`, `GIT_NO_REPLACE_OBJECTS`, `GIT_REPLACE_REF_BASE` —
    and `GIT_EXEC_PATH`, which is scoped to the git binary that ran the hook rather than to
    the one the tool will run. It keeps everything else, deliberately including
    `GIT_SSH_COMMAND`, `GIT_ASKPASS` and `GIT_CONFIG_*`: stripping `GIT_*` wholesale would
    trade "could not check out revision" for "could not authenticate" on a CI runner with a
    deploy key. `TestRunner.childEnvironment` composes it with the `QG_NO_INDEX_BUILD` removal
    it already did; `CorpusGitTransport.scrubbed` and `CorpusWriteQueue.scrubbed`, which each
    spelled out five of the fourteen, now call it.
  - **The failure is legible now.** A failed `xcodebuild -list` used to be thrown, and arrived
    as `Checker failed: Configuration error:` beside `0ms` — three statements, none true. It
    is a finding: `xcode-build-package-resolution` when the output shows a resolution failure,
    `xcode-build-list-failed` otherwise, saying what was run, where, how it exited, and that
    nothing was compiled.

- **A stale index unit beside a fresh one was read as though it were current.** The freshness
  check compared the *newest* unit with the *newest* source, which establishes that a build ran
  after the last edit and nothing about any other unit. A build adds to an index store and
  nothing prunes it: a unit is named after its output path, so one source compiled for two
  build variants has two units, and a variant that stops being built leaves its units behind.
  swiftbuild compiles an executable target twice when a test target imports it; remove the
  import and the `-testable` units stay, describing the source as of their last build. Ignite's
  store held one from 27 August beside that day's, the note read "1m newer than the newest
  source", and `unreachable` reported a deleted enum case at `QRCodeError.swift:11:10` — a line
  holding a different declaration. Reproduced in a scratch package: four of six deleted symbols
  reported, at the line their neighbour had moved up to.
  - **Why only four of six.** `IndexStoreDB.symbols(inFilePath:)` reads one record per file,
    from whichever unit the database enumerates first — a hash of the unit's name. With a stale
    unit beside a fresh one the symbol list is the stale one about half the time, which also
    means symbols *added* since are missing from it. `occurrences(ofUSR:)` reads every unit, so
    a symbol that moved was reported at both lines.
  - **Why deleting the unit file did not help.** IndexStoreDB learns of a removed unit only by
    comparing two scans made in one process. A gate run makes one, so the persistent
    `quality-gate-indexdb-*` database kept everything an earlier run had ingested from it.
  - **Units are now judged one by one.** `IndexStoreSession` takes a census
    (`IndexUnitCurrency`): a unit is *stale* when its main source was modified after it was
    written, *superseded* when a newer unit exists for the same source, module and platform,
    *orphaned* when its source is gone. The session opens IndexStoreDB in explicit-output-units
    mode and declares only the current units; an undeclared unit is not ingested and, where an
    earlier run already ingested it, not visible to any query. Nothing is deleted, the database
    layout is unchanged, and existing databases need no migration. All six index-backed
    checkers inherit this through `SharedIndexStore`.
  - **Units for different platforms do not supersede each other.** Each sees references the
    other's `#if os(…)` hides; dropping the older would report what only it calls as
    unreachable. Deployment versions, and an older toolchain's `macosx12.0.0` for `macos12.0`,
    are not a different platform.
  - **A source with units and no current one is a barrier, not clutter.** Ignoring its stale
    unit removes its references as well as its definitions, so `unreachable` refuses to run
    (`unreachable.index.stale-barrier`, naming the files) rather than report what only that
    file calls. The store-wide comparison cannot see this state.
  - **A finding is read against the source before it is made.** `unreachable` withholds a
    finding whose recorded line no longer mentions the symbol
    (`IndexedDeclaration.appears(indexedName:inSourceLine:)`) and counts it in an
    `unreachable.index.source-mismatch` note. It also prefers, among a symbol's definition
    occurrences, the one the source agrees with.
  - **The note says what was not read.** `…index.age` now ends `16 compiled from source: 10
    read, 6 ignored (6 stale, 0 superseded, 0 orphaned).` If the units could not be examined
    individually it says that instead, and every unit is read as before.
  - **`IndexStoreSession.init(storePath:libPath:)` is now `async`**, because the census reads
    units through `libIndexStore`'s own reader, which loads through an actor. There is no
    synchronous overload: one would open the store without a census. `IndexStoreInfra` gains a
    dependency on indexstore-db's `IndexStore` product, which was already in the package graph.
  - Cost, measured on this repository's store (2,810 units, 2,574 current). Opening a session
    against a warm database, in isolation: ~0.06s before, ~0.33s after — the census reads
    every unit (~0.1s) and each current unit is registered (~0.2s). A cold ingest is cheaper
    than before, 2.4s against 3.8s, because ignored units are never ingested. End to end,
    `--check unreachable --no-cache`, binaries alternated three times each on a machine under
    heavy load: 32.6s / 26.0s / 17.4s before, 39.0s / 17.1s / 19.1s after. The run-to-run
    spread is larger than the difference, so the honest statement is that 0.27s could not be
    seen in it, not that it is not there.

 **`fallback.*` reads the guards top-level code makes.** `fp-division-unguarded` learned this in
- **`build` no longer replays a warning that was fixed.** Reading the compiler's recorded
  diagnostics (*`build` reports compiler warnings in files the build did not recompile*, below)
  assumed a record is about its own source. It is not only that: every primary file of a compile batch that contains a macro expansion receives the
  batch's diagnostics, so a warning in one Swift Testing file is also written into the records
  of the four or five files compiled beside it. Fix the warning and only that file's unit is
  recompiled; the sibling records keep it, at a line that no longer holds the code, and each of
  them is *current* by the existing rule. Three sessions hit it in a day (swift-oauth,
  SwiftMCPClient, GraphPackage), and the workaround in each was to `touch` unrelated files —
  the checker telling people to defeat incremental builds. Reproduced with a real build: 60
  test files, four warnings in one, fixed; five sibling records went on reporting all four.
  - **The rule.** A recorded diagnostic is evidence about the file it points at *as it was when
    the record was written*. One whose file was modified after the record holding it was
    written is discarded, with its notes. A warning inside a macro expansion is located in a
    generated buffer the compiler never rewrites, so it is judged by the expansion site its
    note names. The file's own unit, recompiled after the edit, is the authority for the file.
  - **Why the file's date and not its record's.** A file is recompiled whenever something it
    depends on changes, without being edited; what a sibling recorded about it is then still
    true, and a rule that preferred the newer record would have dropped it. Across the 115
    built packages here, 12 hold 38 recorded warnings: 26 in the file's own record, 6 in a
    sibling's and also in the file's own, 3 in a macro buffer, and 3 in a sibling's only — all
    three older than the file they point at, which is this defect, live.
  - **The coverage note says what was discarded**: *"4 recorded diagnostic(s) discarded as
    stale: the file each points at changed after the record holding it was written."* Counted
    once each, however many sibling records held it.
  - **What it still cannot see.** A cross-file diagnostic that is still true, about a file
    edited since in a way that did not make the build recompile the unit that recorded it, is
    discarded until that unit is next compiled. And a tool that rewrites a file while keeping
    an older modification date defeats the comparison.
- **`build.warnings-unverified` no longer fires for a build that is gone.** A build directory
  outlives the builds that wrote it: a renamed target, or a variant directory an older
  toolchain named differently (`ShowcaseCLI-3E4BF3A074D2020-testable-t.build`, from August),
  leaves an output file map that still names sources that exist. Its units looked live, nothing
  ever refreshed their records, and the first edit to one of those sources made the checker
  say it could not verify — on every run, failing `--strict`, until `.build` was deleted.
  Before that edit it was worse and quieter: the orphan's records were *read*, and its units
  doubled the count (one package listed 163 where a clean build has 87).
  - A unit now counts only if **the build that just ran names its output file map**. Both
    build systems write that down — swiftbuild in the build description
    (`XCBuildData/<id>.xcbuilddata/manifest.json`), the native one in `<configuration>.yaml` —
    so it costs no SwiftPM invocation; `swift package describe`, which the proposal suggested,
    was not needed. Orphans are neither read nor counted as unread, and the coverage note names
    them: *"3 compile unit(s) in 1 output file map(s) ignored as orphaned"*.
  - **Nothing is called an orphan on a guess.** With no description on disk, or one that names
    none of the configuration's maps, every map is live, as before. A live unit whose record is
    missing or unreadable still warns.
  - This closes the "target removed from `Package.swift`" gap `BuildChecker.md` listed under
    *What It Does Not See*, in the loud direction too: such a target's warnings are no longer
    replayed.
- **A path in `.quality-gate.yml` is never used as a literal it was not meant to be.** Two
  repositories set `consistency.corpusPath: ${ORG_JUDGEMENT_CORPUS:-}` to keep an absolute path
  out of the file. Nothing in the gate expands that. `Configuration` decoded it as a string
  (`Configuration.swift`, `ConsistencyCheckerConfig.init(from:)`), `TelemetryEmission.emit` handed
  it to `CorpusPath(basePath:)` as read, and the writer created a directory *literally named*
  `${ORG_JUDGEMENT_CORPUS:-}` inside each checkout — 131 files in one, over 480 in the other,
  every run from 2026-09-12 on. The corpus received nothing. `consistency` then found that directory,
  which exists because the gate made it, found no pulse in it, and printed `✓ PASSED` over a note
  reading "consistency check skipped". Exporting the variable changed nothing: it was never read.
  - **Refused, not expanded.** Across all 99 `.quality-gate.yml` files in the portfolio those two
    lines were the only values containing `$` or `~`. Nothing relies on expansion, so adding it
    would be new behaviour with its own quiet failures — a variable set in a terminal and absent in
    a hook, a default that differs per machine — in exchange for no existing use. `$VAR`, `${VAR}`,
    `${VAR:-default}`, `$(command)`, a leading `~`, and an empty value are each a configuration
    error naming the key, the value and the fix. The run stops before any checker: exit 1,
    `Nothing was run.`
  - **One rule, every path-valued key.** `Configuration.pathValues` is the single list —
    `corpusPath` (both sections), `guidelinesPath`, `masterPlanPath`, `changelogPath`, `readmePath`,
    `kernelPath`, `artifactPath`, `advisorySnapshotPath`, `vendorPaths`, `excludePatterns`, the `excludePaths` /
    `additionalPaths` / `exemptFiles` / `allowedFiles` lists, `xcodeBuild.project` / `.workspace`,
    `plugins[].run`, and the `doc-code` / `doc-generated` paths. It is computed from the current
    values rather than recorded during decoding, so `--telemetry-corpus-path '$X'` is judged too.
  - **The gate does not write telemetry into the repository it is checking.** A *relative*
    `corpusPath` that resolves inside the repository and is not gitignored is the same error. An
    error rather than a warning because the alternative is to write: a warning would be printed
    beside a run that had already dirtied the tree. A relative path git ignores — the documented
    `corpusPath: .ijs-corpus` — still works; so does an absolute path, which an author wrote out in
    full. git is asked about a file the gate would write (`<corpus>/telemetry/probe.json`), since a
    `corpus/` rule does not match a directory that does not exist yet.
  - **Every corpus reader and writer resolves through `CorpusLocation`.** The run, the telemetry
    writer, the skip recorder and the six subcommands that read `consistency.corpusPath` no longer
    hand it to `CorpusPath` themselves. A relative value now resolves against the project root
    rather than the process directory; in a resident run those are the same directory.
  - **`consistency` that compared nothing is `SKIPPED`, never `PASSED`.** No `corpusPath`, a path
    that does not resolve to a directory, a corpus with no pulse, no recent telemetry, and an audit
    that threw each returned `.passed` under a message saying it had skipped. Each is now
    `.skipped` with `Not checked: … Nothing was compared; this is not a pass.` — the answer
    `status` already gives for a missing plan. They stay notes, so nothing here fails `--strict`:
    on a CI runner the owner's absolute corpus path is absent by design. Rule ids are unchanged.
  - **Not fixed here, and worth knowing:** a `.quality-gate.yml` that fails to *decode* is still
    logged and replaced by defaults (`QualityGateCLI.run`, "Using defaults"), which is why the
    refusal above is a check after loading rather than a thrown decoding error — thrown, it would
    have become a silent run on defaults.

- **A test run that is cut off at the time limit fails.** It could be reported as
  `Ad-hoc code signing failed (tests passed)` — a warning — and a non-strict hook then let the
  commit through on a run that never finished. Three things had to line up, and on this package
  under load they did: the kernel's timeout exit code is non-zero like any failure; a bundle that
  finished before the cut-off had printed a "passed" summary; and the output contained the words
  "codesign failed", which here is the name of a test. A timeout is now asked about first and is
  an error (`test-timeout`), and the signing heuristic reads toolchain lines, never a line that
  reports on a test. `build` gets the same precedence. Found on this repository's own commit hook
  at 600.04 s with the machine's load above 130; the same warning had been seen twice that week
  and read as a signing quirk.
- **`fallback.*` reads the guards top-level code makes.** `fp-division-unguarded` learned this in
  3.4.0's follow-ups; `fallback.*` has its own visitor, and its file scope still held no facts.
  A script that wrote `guard tenor.isFinite, tenor >= 0, tenor < 1_000 else { exit(1) }` and then
  `Int(tenor)` was reported as converting an unbounded value. Both rules now ask one collector
  what a file's top-level code established, so they cannot disagree about it again. A guard
  inside a function or inside a member of a file-scope type still answers only for that body.
- **The `// SECURITY:` marker on the standards-watch fetch is gone.** The URL there is checked
  against an allow-list of hosts on the line that builds it, which `security.ssrf` now reads as
  the answer it is. The marker stayed one deploy longer than the rule change because the hooks
  run the installed binary.
- **`unreachable` treats the members of a `public extension` as exported.** `public extension`
  makes its members public with no keyword on any of them, and the liveness facts read only a
  declaration's own modifiers — so in a library whose API is written that way, the API was
  reported as unreachable from any entry point. Found on a site-generator library: 107 of its 155
  findings were its own modifiers, colours and font weights. A member that narrows its access
  (`private`, `fileprivate`, `internal`, `package`) is still not exported; a member of a type
  nested in the extension keeps that type's default; a local function stays local; an enum
  nested in a public extension exports its cases.
- **Seven `fp-safety:disable` markers in this package suppressed nothing, and are gone.** Four
  became decorative when `ALocalIsNotAGuard` taught the rule to read `isEmpty` and `max(…, 1)`;
  three more — two duration conversions dividing by `1e18` and a per-project mean behind an
  `isEmpty` check — turned out to be the same once the first four were removed and the rest were
  tried. They stayed until the new binary was installed, because the hooks run the installed one.
- **`fp-division-unguarded` reads the guards top-level code makes.** The file scope held no
  record of them, so `let mean = count > 0 ? sum / count : 0` in a script, a `main.swift` or a
  playground page was reported, and the repairs on offer were to move the code into a function or
  put the bound inline. Top-level statements are now read like any other body, in order, through
  aliases. A guard inside a function or inside a member of a file-scope type still answers only
  for that body. Found fixing BusinessMath ahead of `ALocalIsNotAGuard`, where an example that
  was already guarded had to become a function to say so.
- **A parameter did not shadow.** A name bound `Double` in an outer scope stayed `Double`
  inside a function that redeclared it `Int`, so `func f(total: Int, rate: Int) { total / rate }`
  in a type with a stored `rate: Double` was integer division reported as floating-point. A
  parameter, an untyped closure parameter and a local annotated with another type now shadow.
- **A subscript's implicit getter was not a scope**, so a guard inside
  `subscript(d: Double) -> Double { guard d != 0 … }` was never read and the guarded division
  was reported.
- **`fallback.*` read `inout Double` as an unknown type.** The parameter reader is now shared
  with the division rule and unwraps ownership specifiers, so `Int(x)` on an `inout Double` is
  examined.
- **A ternary condition on the right of an assignment was not read as a condition.** In
  `rate = interval > 0 ? 60_000 / interval : 0` the element left of `interval` is `=`, which the
  guard collector took for part of a larger operand, so the check was dropped. Latent in
  `fallback.*`; it would have been seven false `fp-division-unguarded` findings in one consumer
  once the division rule moved onto the same collector.
- **`task-captures-self-no-isolation` reports the property, not its namesake.** The rule matched
  any identifier in the Task closure spelled like a stored property, with no notion of what the
  name was bound to. A capture-list entry (`[log]`, `[log = self.log]`), a parameter, a local
  bound before or inside the Task, an `if let` / `guard let` / `for` / `case let` binding, a
  nested or enclosing closure's parameter, and a member of another base (`AppLog.device`,
  `peer.device`) were all reported as touching actor state. Bindings are now resolved first,
  using the scope code shared with `RecursionAuditor`. Lexical order and scope are honoured: a
  read before a later `let` of the same name, and a `let` in a sibling block, are still the
  property. `self.x` is always the member. A narrowing — it removes findings that were never
  true — with one addition: shorthand `if let x` *inside* the Task reads the property and is
  reported.
  - The suggested fix no longer says "named apart from the properties". That described the
    rule's blind spot as though it were policy; the guide keeps it as advice.
- **`nonisolated` members and actor statics are no longer treated as isolated.**
  `dispatch-queue-in-actor` and `task-captures-self-no-isolation` gave every member its type's
  isolation unless it carried `@MainActor`; the `nonisolated` modifier was never read, nor
  `static` inside an actor, and a property or subscript body always inherited. A member's own
  declaration now decides, for functions, initializers, properties and subscripts alike. A
  `static` member of a `@MainActor` type stays isolated. One shape is kept on purpose:
  `Task { @MainActor in self.x = 1 }` in a `nonisolated` member of a `@MainActor` type was
  reported only because the member was mistaken for isolated, and is still reported, because
  the closure is.
- **`main-actor-deinit-touches-state` has the same correction.** Its walker matched names the
  same way, so `let x = 1; print(x)` in a deinit, a closure parameter, and `Registry.x` were
  reported when the class had a stored `x`. It now uses the same binding-aware walk.
  `self.x`, a bare `x` that nothing shadows, and a property used as the base of another member
  (`task?.cancel()`) are reported as before.
- **`isolated deinit` is accepted in `@MainActor` classes and is the recommended fix.**
  `concurrency.main-actor-deinit-touches-state` read only the enclosing type's isolation, so
  a deinit the language had isolated (`isolated deinit`, or `@MainActor deinit` — SE-0371) was
  reported like a plain one, and the only spelling the rule accepted was `nonisolated(unsafe)`.
  It now reads the deinit's own modifiers and attributes. `nonisolated deinit` and a plain
  `deinit` are reported as before. No severity change and no new rule id.
  - The message said a plain deinit "will trap at runtime". It does not; it runs on whichever
    thread drops the last reference, and the hazard is a race on state shared with main-actor
    code. The message says that now, and the suggested fix names `isolated deinit` first.
  - `lifecycle-task-no-deinit` suggested "Add a deinit that calls X.cancel()", which on a
    `@MainActor` class produced exactly the deinit the concurrency rule reports. On a
    `@MainActor` class it now suggests an `isolated deinit`, and calls through an optional
    handle as `X?.cancel()`. Other classes keep the old text.
- **A deinit's body has the deinit's isolation, not the type's.** The analyzer treated every
  deinit body as isolated like its type, so `task-captures-self-no-isolation` and
  `dispatch-queue-in-actor` ran inside a plain deinit — which is nonisolated — as though it
  were actor code. A plain or `nonisolated` deinit body is now nonisolated; an `isolated deinit`
  takes the type's isolation and a `@MainActor deinit` the main actor's.
- **`build` reports compiler warnings in files the build did not recompile.** An incremental
  `swift build` prints a diagnostic only for the files it compiles, so a warm build directory
  reported zero warnings: the same tree gave `WARNING`, `PASSED`, `WARNING` on three runs,
  depending on which files each run happened to rebuild, and `--strict --no-cache` exited 0 over
  warnings that a clean build printed. After a successful build the checker now also reads the
  serialized diagnostics (`.dia`) the compiler recorded for every first-party compile unit, found
  through the build's output file maps, and reports the union. A unit counts only if a current
  map names it and its source exists (a deleted file's record is not replayed), a record older
  than its source is not trusted, and nothing is read after a failed build. Works on the
  `swiftbuild` debug and release layouts and the native one.
  - When a unit's record is missing, unreadable or stale — or no output file map is found at
    all — the result carries `build.warnings-unverified`, a warning, instead of passing: *"N of
    M compile units were up to date and their recorded diagnostics could not be read"*.
  - Every successful result carries the note `build.diagnostic-coverage`: *"9 Swift compile
    unit(s): 1 compiled by this run, 8 read from recorded diagnostics."*
  - Not covered: warnings with no source location, C-family compile units (reported only when
    recompiled, as before), `xcode-build`, and a target removed from `Package.swift` whose build
    products remain.
  - The `.dia` reader and the compile-unit index are described under *Added*, with the
    provenance of the vendored code.
- **Compiler messages no longer carry half an escape sequence.** The compiler wraps a
  diagnostic's group in an OSC 8 hyperlink, and only colour escapes were stripped, so every
  report format printed
  `[#]8;;https://docs.swift.org/compiler/documentation/diagnostics/no-usage\NoUsage]8;;\]`.
  It now reads `[#NoUsage]`. This changes the message text of `build` and `xcode-build`
  findings: a baseline or override keyed on the old text needs re-recording.
- **`build` is no longer replayed from the result cache.** Its fingerprint omitted two real
  inputs. The build directory: whether a `PASSED` or a `WARNING` was stored depended on what
  `.build` looked like when the entry was written. And local path dependencies: a warning fixed
  in a sibling package was reported, *"Replayed from cache"*, on every default run until the
  build directory was deleted. `build` now runs every time — a no-op build is a few seconds,
  and the build system tracks every input the cache did not. Existing `build` entries expire on
  their own, since the gate binary's hash is in every fingerprint. `test` still uses the same
  fingerprint and has the same path-dependency hole; that is not fixed here.
- **`--no-cache` repairs the cache instead of leaving it alone.** The flag skipped the load and
  the store alike, so the run that proved an entry stale left it in place and the next default
  run replayed it. It now means *do not read*: every checker runs, a passing result replaces
  the stored entry, and a failing one removes it (failures are still never stored). Help text:
  *"Ignore cached results: run every checker and replace its cached entry. Does not force a
  clean build — it does not need to."*
- **A query item or header is a security sink only when its name says so.** The randomness
  rules (`weak-prng`, `seeded-secret`, `predictable-token`, `uuid-as-secret`) put every value
  written to a header, cookie or URL query item in a security context
  (`ASeedIsNotASecret` §3.1(b)). The pre-deploy portfolio run found what that costs:
  MathKitMarketData's Yahoo Finance URL sends `period1` and `period2`, two timestamps that
  are a date range, and both were reported as `security.predictable-token` at error.
  `SecurityContext.sinkCarriesSecurityValue(named:)` now decides from the sink's name when it is
  a string literal: `token`, `nonce`, `Authorization`, `Cookie`, `X-API-Key`, `X-CSRF-Token`
  are contexts; `period1`, `interval`, `Content-Type`, `If-Modified-Since` are not. A weak word
  alone (`state`) is not enough. A name that is not a literal cannot be read and stays in
  context. `SinkMatch` gains `nameArgumentIndex`. The repo was missed by the rule's own
  measurement because it lives under `Playgrounds/`, which that run excluded.
- **Under `--strict`, a run that warned printed `✅ Quality Gate: PASSED` and exited 1.** The
  exit code counted `.warning` under `--strict`, but the terminal summary and the JSON
  `summary.status` looked only at `.failed`. Both now apply the CLI's rule. The terminal line
  reads `❌ Quality Gate: FAILED (--strict: a checker warned)` when warnings alone caused it.
- **`complexity` costed two non-loops as O(n).** An implicit member (`case .first:`,
  `return .last`) has no receiver, so it is an enum case or a static member, never a
  collection method. And `map` on an `as?` result is `Optional.map`, which runs once. Both
  were matched by name alone. In BioReadoutsKit-HealthKit each one made a function read as
  O(n²) from its caller. Collection `first` and `map` are still costed as before.
- **`xcode-build` reported "nothing to build" as PASSED.** It now reports SKIPPED. Configured
  with a scheme and a watchOS destination on a plain package, it printed
  `✓ [xcode-build] PASSED (0ms)` having compiled nothing.
- **`pointer-escape` no longer reports an assignment as a return, or an element as a pointer.**
  A with-block whose last statement was an assignment (`{ buffer, count in …; count = 0 }`,
  `{ _ = f(ptr) }`) had that statement treated as the implicit return value, so a closure
  returning `()` was reported under `return-from-with-block`. And `buf[i]` was treated as the
  buffer itself, where it is one element — a value, like `.pointee`; a range subscript
  (`buf[0..<n]`) is still a pointer, since the slice refers to the same memory. Across
  swift-collections and swift-nio this removes **46 findings**, every one read and every one
  of these two shapes; nothing that was a real escape is lost.
- **`pointer-escape` now analyses with-blocks nested in a `repeat` loop, in a `let`
  initialiser, or behind `try`.** `let n = chunk.withUnsafeMutableBufferPointer { … }` inside
  `repeat { … } while` — `ZlibStream`'s shape — was never visited, so nothing inside it could be
  reported. `self.a.b = ptr` and `self[i] = ptr` are now `stored-in-property` like `self.x`.
- **`control-mapping` logs when it cannot list its own resources.** Its `try?` carried a
  three-line `// silent:` justification that the logging auditor does not read, so the gate
  reported it. It now catches and logs, as `decode` beside it already did, and still returns
  no mappings.
- **Four containment checks in the gate admitted a sibling directory.** The new rule found
  them on its first run. `DocCommentCodeAuditor.owningModule` matched the project root as a
  string, so `/pkgSources/Evil/a.swift` was assigned to module `Evil` of package `/pkg`.
  `DocLinter`'s context narrowing took every file of module `FooBar` for a diagnostic in `Foo`.
  `GenerateManifest` and `DocLinter` guarded joins with `hasPrefix`. All four compare whole
  components now, each with a test where one was possible. The dashboard's pulse directory is
  named by a label that can come from a pulse file in the corpus; a label that is not a single
  directory name is refused rather than written to.
- **`rule-registry.json` was missing 21 rule ids the gate emits** — `fallback.*`, `liveness.*`,
  `bounded-io.*`, `gpu.*`, `fatal-error`, `precondition`, `assertion-failure`, `newline-split`,
  `unasserted-optional-unwrap`, `hig.secure-field`. The registry exists so a mapping cannot cite
  a rule that does not exist; a registry that does not list a rule that *does* makes that rule
  unmappable, and nothing reported it because nothing had tried.

### Known

- **`build`'s warm-run verification is weaker on Linux.** Eleven `WarmBuildTests` cases fail
  there, in the path that reads recorded diagnostics for units a build did not recompile. Three
  explanations were tested and discarded: no output file map (225 are named in the manifest, 450
  exist on disk), the paths not being double-quoted in llbuild's YAML (all 225 are), and the build
  configuration not being threaded through (it is). The cause is not known, and is recorded as
  unknown rather than given a label that would read as understanding.

## [3.4.0] - 2026-09-30

**A passing verdict now means the whole roster ran.** A minor rather than a patch because that
changes what a green run *means* on any adopted repository, and because a new checker and Linux
support arrived alongside it.

### Fixed

- **The baseline ledger is applied before the stop decision, not after it.** This is the release.

  `CheckerRunner` stops at the first checker returning `.failed` when `continueOnFailure` is off,
  and it judges the result the `transform` hook returns. Overrides went through that hook; the
  ledger did not — it ran afterwards, over the finished result set. So in any repository holding a
  baseline, the checker carrying adopted debt **failed during the run and truncated it**, every
  checker ordered after it never executed, and the ledger then rewrote that checker's verdict to
  `.passed`. The run reported success over an unexamined majority.

  BusinessMath showed it as `24 of 46 checkers · 22 NOT REACHED` under a tick. It now reports
  `46 of 46`, and an adopted repository with no new findings **exits 0** instead of blocking.

  Three things make this the worst shape a defect in this tool can take. It appears only in
  repositories that have run `adopt`, so it cannot be reproduced in a clean one — BusinessMath,
  SwiftExcelFunctions and SwiftCLIKit all adopted ledgers the same day and all three were exposed
  at once. Its output is *reassuring*: a tick printed directly above a line reading "0 findings
  from them means nothing". And the obvious recovery, `--check <one>`, works for the wrong reason —
  a single-checker run has nothing after it to skip, so it cannot truncate at all.

  Two commits, and the order matters. `41ff038` fixed the **reporter**: truncation is asked
  before `allPassed`, an all-green truncated run reports INCOMPLETE, and `hasFailure` gains the
  same condition so such a run cannot exit 0. That was correct and insufficient — the runner still
  truncated, so `--continue-on-failure` remained mandatory to see past adopted debt. `6856db0`
  fixed the **cause**: `BaselineLedger.applying(to:now:)` transforms a single result, so it
  composes into the runner's per-result transform beside the override processor, upstream of the
  stop decision. `summarise(_:)` counts dispositions by diagnostic origin off the
  already-transformed results, so the summary cannot disagree with what the runner acted on.
  `apply(ledger:to:now:)` keeps its signature and calls both.

  Verified in deployed shape — the hook's own invocation, with the early exit enabled rather than
  disabled by `--continue-on-failure`, which cannot detect a truncation bug at all:

  | binary | `--check all` on BusinessMath |
  |---|---|
  | 3.3.0 | `✅ PASSED` · 17 of 46 · 24 NOT REACHED |
  | 3.4.0 | `✅ PASSED` · **46 of 46** · 0 errors, 0 warnings |

  The test that matters is the control, `newFindingStillTruncates`. Without it, "the ledger runs
  before the stop decision" and "the stop decision is broken" produce identical green output.
  Its first form asserted `outcome.truncation != nil`, which this tool's own weak-assertion rule
  flagged — correctly, since that also passes when the runner stops at the *wrong* checker. It now
  asserts `stoppedAt` and `unreached` by value.

- **Eight Linux build failures cleared** — not the port finished. None of these are compilable on
  macOS, so no local build could have predicted any of them: a split Foundation, the last unguarded Darwin import, four files a
  rewrite could not see because `Logger(` wrapped across a line, an ambiguous `Logger` where two
  packages both export one, bundled resources enumerated through an API only one Foundation has,
  a buffer nothing wrote through, an autoreleasepool with no runtime to drain, and acceptance
  tests that could not locate the binary they exercise.

- **Findings this release's own changes introduced**, plus one they exposed.

### Added

- **`xctest-import`** — `import XCTest` in test code is an error. This package's tests are Swift
  Testing: 3,602 `@Test` and 6,338 `#expect` against six files that still imported XCTest. The
  convention held by habit because nothing checked it, and **all six exceptions were in the test
  suite of the auditor for test quality** — the one place the rule was not kept.

  It fires only on test code (a path containing `/Tests/`, or a file named `…Tests.swift`): a
  helper target that links XCTest deliberately is not this rule's business, and flagging it is how
  a rule teaches people to switch it off. It reports at the import rather than at each assertion,
  because the import is the decision and 270 assertion sites would be a list rather than a task.
  Its suggested fix carries the whole mapping, since the migration is mechanical.

  The six files are converted: 222 test functions, ~270 assertions, `XCTUnwrap` → `#require`,
  eleven `XCTestCase` classes → `@Suite` structs.

- **A CI job that makes "it does not build on Linux" falsifiable — and it is still red.** Linux
  is **not** supported as of this release; the README's "macOS only, today" stands unchanged and
  earns it. What this release adds is the job, and eight cleared failures behind it.

  Where the port actually stands, measured rather than hedged: **the library and the test target
  both compile on Linux, and the full suite runs — and 130 of 3,411 tests fail.** 58 of those are
  the four documentation checkers (`doc-code`, `doc-run`, `doc-claims`, `doc-comment-code`), which
  all shell out to `swiftc` and fail as a group because toolchain and module search paths differ
  in a container. Most of the rest are index-store locators looking for Xcode DerivedData, which
  has no Linux equivalent. There is a tail beyond that which has not been characterised.

  That is the point of having the job: the port's state is now a number one can read instead of a
  claim one asserts. "Compiles and runs, 130 failing, 58 from one mechanism" is a position. "Should
  work" is what this tool exists to catch.

  103 files
  wrote `#if canImport(os) / import os / #endif` and then used `Logger` unguarded — a guard that
  covers the import and not the use, so on Linux the type is simply absent. Each guard becomes a
  plain `import QualityGateLogging`, which re-exports Apple's `os` where it exists and supplies an
  equivalent where it does not, so none of the 287 call sites or 443 privacy interpolations change.

  Two files were left alone deliberately: `NarrativeChain` and `IndexTestCoverage` already guard
  the declaration *and* every use inline, and `LoggingVisitor` names `Logger` only inside a string
  literal it suggests to other projects. A rewrite that treated a fix message as a call site would
  have been the checker misreading itself.

  The job remains `workflow_dispatch` only, deliberately, until it is green: a red X on every push
  to a public repository whose subject is code quality is worse than no signal, because it teaches
  the reader to ignore the tick. The trigger becomes `push` in the same commit that turns it green,
  not as a tidy-up nobody schedules — so the trigger itself records whether the port has landed.

### Changed

- **Every dependency resolves from a public URL.** This package was public and could not be built
  by anyone but its author — four dependencies were private, so `swift build` after following the
  README failed with "could not read Username for github.com". The CI canary was not flaky; it was
  the only honest signal in the repository. `quality-gate-types` and `quality-gate-corpus-kit` are
  public and MIT; `SwiftCLIKit` is published as `jpurnell/swift-cli-kit`; `SwiftMCPServer` is
  removed outright, having been left behind by the 3.2.0 removal while building nothing.

- **The README's four blocking claims are corrected** — macOS 14+ against a manifest declaring
  `.macOS(.v15)`, Swift 6.0+ against `swift-tools-version: 6.2`, an install that copied the binary
  without its resource bundles so the tool crashed on the README's own first example, and a
  dependency pinned `from: "2.0.1"`, which SemVer resolves below 3.x.

- Dependency floors: `quality-gate-types` 1.7.0, `quality-gate-corpus-kit` 1.20.0,
  `swift-cli-kit` 1.4.2, BusinessMath 3.0.0-alpha.9.

- **The parameter carrying an index build's fallback reason is documented.** It was undocumented,
  so the barrier it feeds could not say why its own index was partial.


## [3.3.0] - 2026-09-29

### Added

- **`unreachable` refuses to answer against an index built without the test targets.** A plain
  `swift build` compiles the library alone, so a symbol only a test suite calls has no references
  in the store and reads as `unreachable from any entry point` — a false positive whose suggested
  remedy is deleting live code, and one indistinguishable in form from a true finding.

  **It is insurance, not a diagnosis.** It was written after SwiftXLSX's CI reported
  `SharedStringsParser.parse(data:)` — which six tests call — as unreachable, on the theory that
  the index there lacked its test units. That theory is wrong: the detection added here returns
  *true* on that same runner, so the checker runs and this barrier never fires. Whatever produced
  that finding is still unexplained, and it has not recurred in four runs. What remains true
  independently is that an index without test units cannot answer the question, and nothing
  previously said so.

  A barrier rather than a downgrade, for the reason the stale-index barrier already is: findings
  and an advisory line together invite the reader to act on the findings.

  The index build already fell back to sources-only when the test build failed, and recorded the
  reason with `logger.info` — which reaches no report. The reason is now carried into the barrier,
  so the run says why its own index is partial instead of recommending a command the gate had
  already run.

  A package with no test sources, or a store whose units cannot be read, leaves the question
  unanswered and changes nothing: a barrier must not be raised over a question nobody asked.

- **`fallback`, a new checker: the places where a value that is not a number gets an answer.**
  A NaN is never raised. It is carried, and every comparison with it answers *no*. Three rules
  and one question, each from a class of defect a campaign in BusinessMath found and no existing checker could
  see, because nothing is wrong with the code until the value arrives.

  | rule | severity | what it finds |
  | --- | --- | --- |
  | `fallback.int-conversion-unguarded` | error | `Int(x)` traps on `.nan`, `.infinity` and `1e300` |
  | `fallback.clamp-absorbs-nan` | warning | `max(a, min(b, x))` returns `b` for a NaN |
  | `fallback.classification-omits-nan` | warning | `if x > 0 … else if x < 0 …` sorts a NaN into the last arm, or none |
  | `fallback.guard-returns-a-value` | note | `guard stdDev > 0 else { return 0 }` answers for a NaN |
  | `fallback.justification-empty` | warning | `// fallback-justified:` with no reason |

  **The conversion** is accepted when the enclosing function, before it, bounds the value's
  magnitude in the conditions of a `guard` — which a NaN cannot pass — or bounds it anywhere and
  also tests `isFinite`. `Int(exactly:)` is always accepted. `isFinite` alone is not: `1e300` is
  finite.

  **The clamp** depends on argument order, which was measured rather than assumed.
  `Swift.min` and `Swift.max` return their first argument when either is a NaN, so six of the
  eight ways of writing a clamp return a bound and two propagate. The two are accepted.

  **The classification** covers a chain with no trailing `else` as well as one with. The
  proposal specified only the second; two of its three named defects are the first.

  **The guard** is a question and not a verdict, and it never fails a run. Whether `0` is the
  right answer is domain knowledge: the campaign's hardest case was two textually identical
  guards four lines apart, one correct and one maximally wrong. It is answered by naming the
  fallback in the documentation's `- Returns:` clause, by refusing (`nil`, `throw`, `.nan`), or
  by `// fallback-justified: <reason>` on the line above — recorded as an override, not dropped.

  **Its precision is below the bar its proposal set, and that is not yet resolved.** The
  proposal asked for 25% or better. The triage that would measure it was never committed, so
  the only evidence is indirect: of the 132 guards reported before the campaign, the campaign
  changed 22. That is a floor of 17%, not a measurement. 110 remain, 51 of them in
  `Simulation`, where most are densities that are zero outside their support.

  Types are read from syntax, in one file, and the rules keep *floating-point* apart from *able
  to be NaN*: `let n = Double(count)` is the first and not the second.

  **Measured against real code three times, and wrong the first two.**

  | | conversions | clamps | classifications | guards (note) |
  | --- | --- | --- | --- | --- |
  | BusinessMath before the campaign (`464cf939`) | 45 | 18 | 18 | 132 |
  | BusinessMath after it (`917127b5`) | 44 | 11 | 15 | 110 |
  | SwiftExcelFunctions | 92 | 0 | 0 | 1 |
  | this repository | 8 | 0 | 2 | 0 |

  Every site the proposal names is found at `464cf939`: 14 of 14.

  - The first draft required `isFinite` beside every bound and flagged
    `guard shape > 0, shape <= 1_000_000 else { return nil }`, which is correct.
  - The clamp and classification rules passed all 31 of their first tests and **found none of
    the sites they were named after.** The fixtures had been written from the description of
    each defect. The real code starts an accumulator with `var s = T(0)`, sums with
    `reduce(0.0)`, and takes its value out of `enumerated()`.
  - The second draft read `values.count` as floating-point because the file declared its own
    `count: Double`, treated a quotient with an already-tested divisor as a new source of NaN,
    and called `values.max() ?? 1.0` finite because it ignored the operand it knew nothing
    about.

  The campaign's own crash fixes do not clear the conversion rule, and should not.
  `DiscountCurve.bootstrap` now filters on `isFinite` and still calls `Int(entry.tenor)`.

  The checker lives in the `FloatingPointSafetyAuditor` target, with its own `--check` id.
  Design: `plans/proposals/AFallbackIsAnAnswer.md` in the companion. `FallbackConfig`, which
  the proposal names, is not built: no rule turned out to need configuring.

### Fixed

- **Ten sites in this repository that the new rules found**, nine of them in the dashboard.
  Eight are conversions. Four views each carried a private `Int((value * 100).rounded())`, and each would
  have stopped the dashboard on a NaN pass rate. They now share `WholePercent`, which returns
  no value for a rate that is not a number. An unknown pass rate is shown as `—` and drawn in
  neither colour, not as `0%` in red: a project whose rate is unknown has not failed
  everything. The gauge is also clamped to its width, which a rate above 1 used to overflow.

  The eighth is the sparkline, which took its extremes with `max()` and `min()` over a series
  that might hold a NaN — where the result is whichever element the comparison left standing —
  and then converted a quotient of them. A point that is not a number is now drawn as a gap.

  The other two are one chain written twice: `if z > 2.576 … else if z >= 1.96 … else`, which
  drew an anomaly whose z-score could not be computed in the colour of the mildest kind. Both
  views now share `ZScoreSeverity`, which has a case for it.

- **`gate-ref` input**, so a gate change can be verified on real CI before it reaches every
  repository. The build step cloned this repo's default branch unconditionally, which meant
  pointing a caller at `...@some-branch` swapped only the workflow YAML while the *binary* still
  came from `main`. A checker fix was therefore untestable until after it shipped — and an
  attempt to test one returns a confident verdict about code that was never in the run. That
  happened twice while fixing the search-path bug below, in both directions: a correct fix read
  as disproved, and a stale cached binary read as a pass.

### Fixed

- **The cached gate binary was never invalidated by a change to this repo.** The key hashed
  `.github/workflows/*.yml` in the **caller's** checkout, so a consumer could keep restoring a
  months-old binary and report green against a gate that had since changed. It is now keyed to
  the gate revision, resolved with `git ls-remote` before the cache is consulted.

- **`doc-code` and `doc-comment-code` reported `no such module '<Module>'` against the
  documentation when the module was built in the `Modules/` layout.** `ArticleDiscovery`
  searches two SwiftPM layouts — `.build/debug/<Module>.swiftmodule` and
  `.build/debug/Modules/<Module>.swiftmodule` — and returned `base` for both, so a module found
  one level down got `-I .build/debug` and could not be imported. The compiler's answer for that
  is `no such module`, which is indistinguishable from a missing dependency in the prose, and 21
  such errors were filed against SwiftXLSX's documentation on CI while the same commit passed 45
  of 45 locally.

  The two-layout search exists precisely to stop this, and returning the wrong one of the two
  defeated it. Invisible on any machine whose build system writes the flat layout — which is
  every machine this was developed on, and why it survived to be found by a hosted runner.

  The existing "no built module, so nothing was examined" warning did not fire and was right not
  to: the module *was* found. That guard covers absence; this was misdirection.
- **The doc auditors typechecked against a compiler that could not load the module they
  imported, and reported it as a documentation defect.** `Toolchain.probe()` resolved the
  compiler with `xcrun -f swiftc`, which answers with *Xcode's* toolchain. On a CI job that
  installs its own, `swift build` resolves a different compiler from `PATH` — so the module was
  written by one and read by another. The diagnostic for that is `no such module '<Module>'`,
  which is indistinguishable from a missing dependency in the documentation, and the natural
  response is to mark the block illustrative: a false clean, manufactured by the gate.

  Found on SwiftXLSX, whose CI reported 21 errors across `doc-code` and `doc-comment-code`
  while the same commit passed 45 of 45 locally. The runner had two compilers — 6.2.1 installed
  onto `PATH`, 6.3.3 inside Xcode 26.6 — and `xcrun --toolchain "swift 6.2.1"` silently
  answered with 6.3.3, because that is not a toolchain identifier.

  `Toolchain.swiftcOnPath` now resolves `swiftc` from `PATH` first, so the flags come from
  whichever compiler `swift build` itself ran. **`PATH` order alone is not the rule**:
  `/usr/bin/swiftc` is a shim present on every Mac and first on `PATH`, and the directory two
  levels above it is `/usr`, holding neither the testing plugins nor `ManifestAPI`. Accepting it
  would have dropped `-plugin-path` and `-I <ManifestAPI>` from every compile and failed every
  documented `@Test` block on `no such module 'Testing'` — the same bug pointed the other way.
  So candidates are scanned until one is a real toolchain root, and a `PATH` offering only shims
  resolves to `nil`, leaving `xcrun` to answer as before. That is why this is a no-op on a
  developer's Mac and a fix on CI.

### Changed

- **The reusable workflow no longer installs a second toolchain.** Xcode's own compiler builds
  and audits, so there is only one in the job. It had pinned Swift 6.2 onto `PATH` while Xcode
  supplied 6.3.3 — the divergence the fix above is about.

  6.4 was tried first, to match what the fleet develops against, and is not installable:
  `swift-actions/setup-swift` answers `Version "6.4" is not available`. Pinning 6.3.3 explicitly
  would work today and rot the moment the runner image moves, which is exactly how the 6.2 pin
  outlived its own correctness. Taking the toolchain from Xcode leaves no version string here to
  drift: `xcode-version: latest-stable` decides it in one place, and both halves use whatever it
  decides. The cache key no longer names a Swift version for the same reason.

## [3.2.1] - 2026-09-21

### Fixed

- **`release-readiness` could not see a pre-release version, and reported every one as
  untagged.** The CHANGELOG and README readers matched `v?(\d+\.\d+(?:\.\d+)?)`, which
  captures `1.0.0` out of `1.0.0-alpha.1`, while the tag side normalised `v1.0.0-alpha.1` to
  `1.0.0-alpha.1` by stripping only the `v`. **The two sides disagreed about the same
  release**, so the tag set never contained what the CHANGELOG asked for and the rule fired no
  matter how the release was tagged.

  Found in two projects at once: SwiftExcelFunctions could not cut `1.0.0-alpha.1`, and
  BusinessMath — already published at `3.0.0-alpha.7` — fails the identical check today, which
  means its alpha tags reached the remote around this gate rather than through it.

  The suffix deliberately stops at whitespace, so `## [1.0.0] - 2026-09-21` still reads `1.0.0`
  and not the date beside it. `ReleasePreflight`'s `version:` reader was widened to match, since
  the three readers must agree about what a version string is or they disagree about the same
  release.

  **Not changed:** `exact: "…"` as a labelled argument is still unmatched — only the
  `.exact("…")` call form is read, and BusinessMath's README uses the former and goes
  unchecked. Teaching the reader that spelling would newly check READMEs across every
  repository at once, which is a behaviour change nobody has measured and is separate from the
  identifier this fix is about.


### Fixed

- **Two DocC guides carried fenced examples that could not compile**, and only a stale `.build`
  was hiding it. Both trace to one cause: v3.2.0 removed `IJSMCPServer`, and with it the last
  target consuming the `SwiftMCPServer` product. `SwiftMCPServer` and its transitive `Logging`
  (`swift-mcp-sdk` → `swift-log`) stopped being built — but both modules stayed in `.build`, so
  `doc-code` went on typechecking fences against modules this package no longer builds. **The
  release shipped green on a cache.**

  - `MCPReadinessAuditorGuide.md` — its four fences are counter-examples of *the reader's* code
    (`// ERROR: mcp-arg-not-in-schema`), importing a module this package deliberately does not
    depend on; the auditor scans source text for `import SwiftMCPServer` and never links it. Each
    is now marked `<!-- docs:illustrative -->`. All four, not the one that failed: the article
    compiles as a single concatenated program, so exempting only the first fence moves the
    barrier to the second and reports the same count of nothing.
  - `ConcurrencyAuditorGuide.md` — no opt-out needed, so none was taken. The fence contrasts a
    flagged first-party `@preconcurrency import` against an accepted third-party one, and the
    third-party example was `Logging`. `SwiftSyntax` is a genuine third-party dependency of that
    target, so the example now compiles *and* the ✅ line asserts something true here.

  What did not catch it: the gate, on every commit and push through the release. A green local
  build cannot rule out a module that exists only in `.build`, and nothing asks whether an import
  still resolves to something the manifest still builds. That is the same failure v3.2.0 recorded
  for five test files and `IJSSensor` — **one week later, in a different place, the cache outlived
  the manifest again.** The only reason it surfaced is that the cache was wiped deliberately
  before judging anything, after an OS update.

### Known

- **`SwiftMCPServer` is declared in `Package.swift` with no target consuming its product**, left
  orphaned by the same v3.2.0 removal. It still resolves — dragging `swift-mcp-sdk`, `swift-log`
  and a NIO/certificates tree into `Package.resolved` — while building nothing. `dependency-audit`
  does not currently ask this question of *package* dependencies, only of imports. Recorded rather
  than removed: dropping it is a manifest change that deserves its own commit.

## [3.2.0] - 2026-09-19

The first release since 3.1.2 on 2026-09-03, which is the point: 24 entries had accumulated,
including whole new rules, while the binary went on reporting `3.1.2`. **Nothing depends on this
package by version any more** — step 3 of the judgment split removed the last SPM consumer — so
this release exists to stop a version naming rules it does not contain. That gap is also why
`minimumGateVersion` is a *date* in every config.

### Removed
- **`IJSMCPServer` leaves this package** for `jpurnell/mcp-server-app` at `macOS(.v14)`. It had
  to: example runs **macOS 14.8.9**, this package's floor is macOS 15, and the binary built
  there and then failed at dyld. Nothing in its six files needed macOS 15.

  It was **copied on 2026-09-18 and not removed**, and the two halves diverged the same day — the
  copy left here kept the port-as-corpus-path defect the new one had fixed. So a session that
  spent two commits arguing against "two implementations free to drift" produced one. The
  deployed binary was always the fixed one; the repository was what was wrong.

  Worth stating because of what did *not* catch it: the manifest, the status roster and the
  target-count tripwire all agreed with each other throughout, because all three derive from the
  manifest and the manifest was the thing that was wrong. **Three derived numbers cannot catch a
  wrong source.** `114 targets`, down from 116 across steps 3 and 4.


### Fixed

- **`dep-hallucinated-import` could not recognise a hyphenated target's own module.** SwiftPM
  mangles a target name that is not a valid Swift identifier — every character outside
  `[A-Za-z0-9_]` becomes `_` — so a target declared `mcp-server-app` compiles as the module
  `mcp_server_app`. The checker compared imports against the *declared* spelling only, which
  meant **a hyphenated target could never satisfy its own import**: `@testable import
  mcp_server_app` was reported as hallucinated in the very package that declares it.

  Not an edge case. Executable targets carry hyphens as a matter of course, because the target
  name is usually the binary name, so this was one warning waiting in every such package.

  Both spellings are now registered rather than only the mangled one — the manifest's own
  `dependencies: ["mcp-server-app"]` uses the declared name and a consumer's `import` uses the
  mangled one, so registering one would have traded this false positive for another. The
  mangling follows SwiftPM's actual rule (any invalid identifier character) rather than
  special-casing the hyphen, and a test covers a dotted-and-spaced name that a
  hyphen-only fix would still have missed.

  Found by gating a new repository for the first time, which is the only way it could have
  been: every existing repository here has identifier-safe target names.


### Changed

- **`dashboard-package` no longer depends on this package at all** — the third and fourth
  steps of `SeparatingTheJudgmentLayer.md`, which also extracted `mcp-server-app`.

  The dashboard's manifest carried `branch: "main"` on this package and explained itself as
  forced: this package pins `indexstore-db` to a branch, SPM forbids a stable-versioned package
  from carrying branch dependencies, so no `from:` requirement could resolve — leaving the
  dashboard unversionable by its own consumers and without a reproducible build. That comment
  named the wrong remedy. Tagging `indexstore-db` was never available (it publishes only
  `swift-DEVELOPMENT-SNAPSHOT-*`); the remedy was to stop depending on the gate.

  Three things moved, and **each was a dependency that turned out not to be real**:

  | Moved | To | The edge that was not there |
  |---|---|---|
  | `JudgmentWorkbench` | corpus-kit 1.18.0 | declared `QualityGateCore`, used nothing from it — `CheckResult`, `Diagnostic`, `DiagnosticOverride` all live in `QualityGateTypes` and reached it via `@_exported import` |
  | `StringProtocol.lines` | quality-gate-types 1.6.0 | a *general string helper* that had become part of this package's public surface by accident; the dashboard's Markdown renderer stopped compiling the moment the gate dependency went |
  | `latestStandardResults(of:)` | corpus-kit 1.19.0, onto `TimestampedRun` | the one function the terminal dashboard and the SwiftUI app genuinely shared; it is a corpus reading, not a rendering |

  `DashboardLoader` — everything else in it being presentation — went to the dashboard package
  with its two test files.

  `mcp-server-app` is now its own package at `platforms: [.macOS(.v14)]`, with **zero source
  changes**: every import it had was already external. That is a deployment fix, not a tidy-up
  — its host runs macOS 14.8.9, this package requires macOS 15, and the binary built there and
  then failed at dyld.

### Fixed

- **Five test files imported `IJSSensor`, a module retired in corpus-kit 1.17.0.** They compiled
  only against a stale `IJSSensor.swiftmodule` left in `.build`; a clean checkout — CI, or any
  fresh clone — would have failed. Found while moving two of those files, not by a checker.
  Worth recording as the failure mode a green local build cannot rule out: the artifact outlived
  the module by a week, and nothing asked whether the name still resolved to anything.

### Testing

- The manifest target-count tripwire moved **116 → 115**. It is asserted rather than computed on
  purpose — it exists to catch the manifest parser silently disagreeing with `swift package
  describe` — so it is expected to be edited when the manifest genuinely changes, and it caught
  this one. The count drops by one rather than two because `JudgmentWorkbenchTests` stays here
  holding the golden half while its source target leaves.
- **The `JudgmentWorkbench` suite is split by what each half can prove where.** The unit tests —
  rule registry, marker text surgery, inbox extraction — moved with the sources to corpus-kit.
  The **golden re-audit** tests stay here, where they drive `IdiomAuditor`, `SmellPack` and
  `CustomRulesChecker` end to end to show that the marker `MarkerWriter` writes is the one those
  auditors actually honour on the next run. Moving them with the sources would have meant
  asserting the convention against a copy of itself. Their `@testable` is now a plain `import`,
  which is a small check in itself that the move did not quietly widen anything.


### Added

- **`ambient-calendar-in-test` now has a production counterpart, and it found nine defects here.**
  The test rule could only ever see the *mirror* of a defect: three of the four cases that
  motivated it were found through a test that copied the production call, by a checker that
  scanned `Tests/` and structurally could not reach the original. `temporal-ambient-calendar`
  (swift-vigil 0.8.0, scoped to files outside `Tests/`) looks where the defect is.

  Pointed at this repository's own `Sources/`, it reported twelve. Nine were real:

  | Site | What moved |
  | --- | --- |
  | `PulseRefiner+Stratification.swift:15` | `daysSinceLastRun` decides a project's **tier**; the same corpus classified differently west of UTC |
  | `PulseRefiner.swift:44` | the 90-day lookback window's start |
  | `PulseRefiner.swift:240` | a UTC zone laid over `Calendar.current` — the *system* stayed the runner's, so a Japanese or Buddhist locale bucketed the same instant into a different year |
  | `TestQualityAuditor.swift:1045` | a parse pinned to UTC feeding an **ambient** diff — the half-fix, which is worse than neither |
  | `ConsistencyChecker.swift:131` | the 30-day metadata read window |
  | `StatusValidator.swift:142` | plan staleness, counted in the runner's zone against a UTC parse |
  | `ListOverridesTool.swift:61` | the `since_days` window an MCP client asks for |
  | `Calibrate.swift:95` | the calibration window's start |
  | `Dashboard.swift:105` | `isoWeekLabel` — its **twin** in `PulseRefiner` pinned UTC and this one did not, so two modules feeding one dashboard could label the same instant differently |

  All nine now use `Calendar.gregorianUTC`, or `Calendar.iso8601UTC` for the two that compute
  week numbers, both from SwiftDeterminism 1.3.0. The gate had been telling every other
  repository to reach for those names; it is now taking its own advice rather than defining a
  tenth private copy.

### Fixed

- **`ambient-calendar-in-test` spares a time zone pinned *before* the calendar.** The carve-out
  scanned forward only from the `Calendar(identifier:)` statement. That is right for a fresh
  binding — nothing above `var calendar = Calendar(…)` can pin a value that does not exist yet —
  and wrong the moment the calendar is assigned into a receiver that was already there:

  ```swift
  formatter.dateFormat = "yyyy-MM-dd"
  formatter.timeZone = TimeZone(identifier: "UTC")       // the pin
  formatter.locale = Locale(identifier: "en_US_POSIX")
  formatter.calendar = Calendar(identifier: .gregorian)  // reported anyway
  ```

  The order is the `DateFormatter` idiom, not an accident, so the pin lands first nearly every
  time. Three of the twelve findings above were this shape, against code doing the careful thing
  — `ControlMappingValidator.todayISO`, `ControlMappingValidator.daysBetween` and
  `StandardsWatchCommand.todayUTC`, all untouched.

  The distinction is now explicit rather than accidental: a binding keeps the forward-only scan,
  a pre-existing receiver gets the whole block. A test pins the other direction too — a receiver
  with no pin anywhere is still reported, so "assigned into a receiver" did not quietly become
  the carve-out itself. Same fix in swift-vigil 0.8.1, which shares the design.

  This is the second time this rule's carve-outs have been wrong in the direction of false
  positives, after the sibling-argument gap that reported eleven findings against SwiftZIP. Both
  were found by running the rule against real code rather than fixtures, which is the only way
  either was going to surface.

### Added

- **`coalesced-assertion` promoted to `error` and reverted the same day.** The promotion was
  justified on the five repositories named in its proposal, all reporting zero. Five was the
  wrong denominator: the corpus knows **78 projects** pushing gate telemetry and **75** running
  `test-quality`, and a query over their newest runs found **113 findings across 19 projects** —
  `comparison_package` 20, `SwiftMCPClient` 13, `LetterApp` 12, `AccountingApp` 11, `SwiftZIP` 11 and
  fourteen more. `SwiftMCPServer`'s own gate blocked a push within the hour.

  ADR-001 requires measuring per consuming repository; this measured a proposal's list instead.
  The rule is back at `warning` and re-promotion is gated on a corpus query returning zero rather
  than on a hand sweep. `ambient-calendar-in-test` stays at `error` — 18 findings in two projects,
  being cleared separately.

  Worth recording because the correction is cheap and was available all along: the scan that
  found the 19 projects took about a second against data the corpus already stores. That is the
  argument for `ijs_query_findings` in
  `plans/proposals/CorpusQueryMCP_FindingsAndCapabilities.md`.

- **`coalesced-assertion` and `ambient-calendar-in-test` promoted to `error`.** They shipped at
  `warning` on 2026-09-14 and were promoted on 2026-09-16, which is the rollout ADR-001
  prescribes rather than an exception to it. The release measured **54 findings across the five
  consuming repositories**; two working days later the population was **zero**, and every
  repository got there by repair — 40 coalesced assertions became `try #require` bindings, 14
  ambient readings became fixed calendars. Not one line marker and not one file marker was
  needed, which is the strongest thing that can be said for a proxy rule: given a window to act,
  people fixed the code rather than silenced the checker.

  The release also found the rules wrong 26 times — 17 `coalesced-assertion`, 9
  `ambient-calendar-in-test` — and every carve-out either rule carries comes from those. At
  `error` on day one those 26 would have been build failures, and the fix anyone reaches for
  then is the marker, not the carve-out.

- **Two more `test-quality` rules, both `warning` for one release.** Proposal:
  `plans/completed/TestQualityAuditor_CoalescingAndAmbientCalendar.md` (companion).

  `coalesced-assertion` — `#expect(abs((ma[k] ?? 0) - 100.0) < 1e-6)` fabricates a literal for
  a value that may be missing. When the key is absent the failure is about arithmetic rather
  than about lookup, and in the shapes where the fabricated value satisfies the comparison
  there is no failure at all; either way the assertion has stopped being about the optional.
  BusinessMath grew 211 of these over roughly two years and every one was found by a human
  reading tests, which is the whole argument for a rule — there is nothing left to find and
  everything left to prevent.

  `ambient-calendar-in-test` — `Calendar.current` makes a fiscal-year assertion depend on
  where CI runs. `Calendar(identifier:)` is included because it *looks* fixed: pinning the
  calendar system reads as diligence, so the site survives review, but the initialiser takes
  no time zone and the value carries `TimeZone.current`.

  **Warning severity is the design, not hesitation.** The gate is shared with five
  repositories and only one has been swept; a rule that blocks all five on its first run
  cannot be evaluated before it has already cost someone a morning. Promotion to `error` is a
  separate change, made once each consumer has seen its own population.

  The proposal named four items and two shipped. `Date()` was dropped from
  `ambient-calendar-in-test` during its adversarial review — separating a *timestamp* reading
  from a *calendar date* reading needs dataflow, not syntax, and would have been wrong in both
  directions — which also avoided a head-on collision with `hardcoded-date`, whose suggested
  fix is literally "Use `Date()`". The boundary now stated in both rules: a timestamp wants
  `Date()`, a calendar date wants a fixed calendar. A third item was withdrawn on
  reconciliation because `assertion-on-constant` already owns it and owns it better, and a
  fourth — "fix the checker's nested-scope bug" — was reproduced against the shipping binary
  and does not occur; the auditor already handles the case, and the workaround markers written
  for it had outlived their cause.

- **`ambient-calendar-in-test` spares a calendar whose time zone is pinned.** The warning
  release did its job on its first outing: measuring the four other consuming repositories
  found **9 of 23 ambient sites were correct code** — `var calendar = Calendar(identifier:
  .gregorian)` followed by `calendar.timeZone = …`, which pins the calendar system in the
  initialiser and the only remaining ambient part in the next statement. There is no
  initialiser taking both, so the two-statement form is the idiom rather than a smell. A rule
  wrong two times in five teaches people to suppress it, and a suppressed rule protects
  nothing.

  The carve-out follows the pin rather than the spelling, because the corpus writes it three
  ways: on a plain binding, inside an `if let` (`TimeZone(secondsFromGMT:)` is failable and
  these projects do not force-unwrap), and on a `DateComponents` the calendar was assigned
  into. It looks for `<name>.timeZone = …` anywhere in a later statement of the same block —
  local structure, not the value-following analysis that got `Date()` dropped from this rule.

  **`Calendar.current` gets no such carve-out**, and the boundary is the point: pinning a zone
  fixes half of an ambient calendar. The calendar *system* is still the runner's, so the same
  instant yields a different year under a Japanese or Buddhist locale. The carve-out belongs
  to the initialiser, which is the thing that pins the system.

- **A file-scoped suppression marker, `// TEST-QUALITY-FILE: <rule-id> — <reason>`.** A suite
  whose *subject* is the flagged shape — one that exists to prove behaviour across time zones
  reads the ambient calendar in every test, on purpose — needed either forty copies of a line
  marker or `excludePatterns`, and `excludePatterns` would have hidden every other
  test-quality rule in the same file, including the ones that would find a real defect there.
  The marker keeps the three properties that stop it becoming a blanket escape hatch: it must
  **name** the rule, it records an override **per suppressed site** so the count stays visible
  in the report, and it applies only to the semantic rules and never to the five syntactic
  ones, whose findings are defects rather than judgements.

- **Seven semantic rules for `test-quality`**, aimed at tests that pass while testing
  nothing — where the flaw is not in the assertion's syntax. Proposal:
  `plans/proposals/TestQualityAuditor_SemanticRules.md` (companion).

  On by default: `unasserted-optional-unwrap` (error) — `guard let x = f() else { return }`
  inside a `@Test`, which reports success having run no assertions when `f()` returns nil;
  `self-referential-expectation` (error) — an expected value that restates the body of the
  function under test; `non-strict-improvement` (warning) — `#expect(new <= old)` in a test
  whose name claims an improvement an unchanged implementation also satisfies; and
  `skipped-test-inventory` (**note**) — every test that does not run, with its stated reason
  and its `git blame` age.

  Opt-in, because each arrives red on a corpus that passes the gate today:
  `tolerance-without-magnitude` (384 findings), `unvaried-parameter` (129),
  `assertion-on-constant` (73). A rule that is red on arrival gets switched off rather than
  acted on — the lesson `property-coverage` and `doc-code` already paid for. Enable by rule
  id in `enabledCheckers`.

  Every rule was measured against a 557-file corpus, and the corpus changed five of the
  seven. `unasserted-optional-unwrap` first reported 66; `continue` is not a test exit, a
  `return` carrying a value answers a closure rather than abandoning a test, and a guard
  inside a nested `func` is out of scope — narrowed, it reports 24, clustered in the GPU
  paths the rule was written for. `non-strict-improvement` exempts a comparison against a
  literal, which removed the bounds-check false positives entirely.

- **Suppression for the semantic rules must name the rule.** A bare `// TEST-QUALITY:`
  suppresses the five original rules; the new ones require `// TEST-QUALITY: <rule-id> —
  <reason>`. The corpus carries 73 lines of `#expect(true) // TEST-QUALITY: <reason>` written
  to satisfy `missing-assertion` — every one of them exactly what `assertion-on-constant`
  exists to find. Under a blanket marker the new rule would have reported zero findings on a
  corpus containing seventy-three, and looked like a working rule while doing it.

### Fixed

- **`doc-code` and `doc-comment-code` recognise a module from *any* other compiler as a
  barrier, not only an older one.** The 2026-09-02 fix matched "compiled module was created
  by an **older** version of the compiler". On 2026-09-15 Xcode 27.0 replaced Xcode-beta
  (`swiftlang-6.4.0.33.1` → `6.4.0.34.1`), and a build-number change says "a **different**
  version of the compiler '6.4.0.33.1'". Nothing matched, so every unrebuilt project filed
  it as an ordinary compile error with the hint to fix the example or mark it illustrative:
  65 of 74 corpus projects red, 353 `doc-code` and 1,008 `doc-comment-code` findings, zero
  of them real and zero reported as barriers.

  The match now stops at "compiled module was created by", before the direction. The
  09-02 commit said both directions were matched; its test used a hand-written string, and
  the second phrasing it listed was a different message altogether. The test now carries the
  verbatim 09-15 message.

  Two things a rebuild needs to know, because both surfaced while clearing it: plain
  `swift build` does not refresh an **executable** target's `.swiftmodule` (only
  `swift build --build-tests` does), and a barrier is still an error — this fix makes the
  finding say *rebuild*, it does not make a stale build pass. The daily portfolio sweep, which
  never builds, now reports these projects as stale builds rather than failures.

- **Ten sites in this repository's own tests, found by the two new rules on their first run.**
  Nine `coalesced-assertion` — `#expect(abs((result?.mean ?? 0) - 0.5) < 0.001)` and
  `?? -1` variants across `TrendAnalysisTests`, `PulseStatisticsTests`, `WeightedScoringTests`
  and `ProjectFactsExtractorTests` — are now `try #require` bindings, so a missing value fails
  by naming itself instead of failing an arithmetic comparison it was never about. One
  `ambient-calendar-in-test` in `StatusAuditorTests` was a real zone defect rather than a
  stylistic one: the test built "200 days ago" through `Calendar.current` and rendered it with
  `ISO8601DateFormatter`, which formats in GMT, so the day it read back was produced in a
  different zone from the one that built it. It now offsets by elapsed time and touches no
  calendar at all.

  The carve-outs were measured on the same run. A rule matching `??` and stopping there would
  have reported twenty-six findings here, of which seventeen are correct code: fourteen
  fallbacks inside search predicates, and three spellings of `?? false`.

- **`test-quality` failed on any diagnostic, whatever its severity.** Status was
  `diagnostics.isEmpty ? .passed : .failed`, which was invisible while every rule emitted an
  error or a warning. It now matches what `OverrideProcessor` already documents: any error
  fails, any warning warns, notes alone pass. Without this, `skipped-test-inventory` — whose
  whole purpose is to report without gating — would have blocked every commit in any
  repository that has ever disabled a test.

- **Comparisons with arithmetic on either side were invisible to the new rules.** The parser
  leaves a `SequenceExprSyntax` flat, so `scaled(x, y, z) == x * y / z` is seven elements,
  not three. The reader required exactly three and returned nil for everything else — the
  rules built on it would have reported nothing on precisely the assertions most worth
  reading. It now splits at the first comparison operator, and splits `&&`/`||` into
  conjuncts first, which removed a bounds-check false positive that reached the corpus.

- **Three silent skips in this repository's own tests.** `PersistentIndexDatabaseTests` opened
  three tests with `guard let store = localStore() else { return }`, reporting success on a
  clean checkout having asserted nothing — the shape the new rule was written to find, in the
  repository that ships it. The condition was real; it is now an `.enabled(if:)` trait, so the
  framework records a skip instead of counting one as a pass, and `#require` fails loudly if
  the invariant breaks. `ConsistencyCheckerTests` gained a `#require` in place of an
  `#expect`-then-`guard` pair that said the same thing twice.

### Changed

- **A checker that could not read a file has not checked it.** Eighty-seven `// silent:`
  suppressions removed across the codebase, from 89 to 2, with no behaviour change — every
  fallback, `continue` and return value is preserved. What changes is that a degraded run can
  now say so.

  Most were one idiom repeated: `guard let source = try? String(contentsOfFile: path, …)
  else { continue }`, which dropped any file that would not open and then reported **passed**.
  The gate already refuses that mistake at checker granularity — `NOT REACHED — 0 findings
  from them means nothing` — and the same sentence was true per file with nothing saying it.
  Fifteen checkers now route through `SourceFileReader`, which reports the skip and names who
  lost coverage.

  Six suppressions hid a wrong answer rather than a quiet one: dead-code provenance selecting
  an older session summary because a stat failure sorted a file last; `privacy-manifest`
  silently not applying because an `Info.plist` would not open; a corpus with a remote
  reporting "no remote" when git failed to spawn; `doc-code` attributing findings from
  `.build/checkouts` to the project when git could not list ignored paths; and stress mode
  reporting "no race found" when every invocation failed to run.

- **Regex patterns compile once.** `RegionScanner`, `SelfContradictionRule` and
  `PropertyCoverage` recompiled literal patterns on every call behind `try?`. Each is now a
  static compiled in a `do/catch` that reports failure — cheaper, and the "this cannot throw"
  claim is no longer load-bearing.

### Fixed

- **The gate's own index flag reached the program it was testing.** `quality-gate ci` sets
  `QG_NO_INDEX_BUILD=1` on its own process; `TestRunner` spawned `swift test` inheriting the
  whole environment, so `StoreLocator` refused to build the test fixtures' index stores and
  `UnreachableCodeAuditor` degraded to AST-only inside the test process. Seven cross-module
  expectations failed with nothing connecting them to a variable set three layers up.

  It only appears on a *cold* fixture: a warm `.build` short-circuits before the flag is
  consulted, and the fixture's `.build` is gitignored — so it exists on a dev machine always
  and in a clean checkout never. Local hooks could not have caught this by construction; the
  first self-hosted CI run did.

- **`quality-gate-corpus-kit` was declared over SSH.** CI authenticates private dependencies
  by rewriting `https://github.com/` through a token, and that rewrite cannot touch an SSH
  remote, so this one dependency was unauthenticatable in CI regardless of token scope.

- **SARIF upload needs `actions: read` on private repositories.** codeql-action reads the
  workflow run to stamp its upload; without that permission the step failed *after* validating
  and fingerprinting the SARIF, with an error that reads like a code-scanning entitlement
  problem and is not one. Also moved `upload-sarif` from v3 to v4, and marked the step
  `continue-on-error` since code scanning itself requires GitHub Advanced Security, which a
  personal account cannot buy.

### Removed

- **The dashboard's GUI tier moved to `dashboard-package`.** `QualityGateCLI` depended on
  `IJSDashboardUI`, so building `quality-gate` required SwiftUI, AVKit and Xcode's
  `PreviewsMacros` plugin. The whole coupling was one optional call site — `--native`, calling
  `IJSDashboardUI.launch` once — and it put three private BusinessMath repositories into every
  consumer's dependency token to draw charts the CLI never drew.

  The gate now resolves **4 private dependencies instead of 7** and builds with Command Line
  Tools alone: verified at 11m39s on a 2013 Mac Pro with no Xcode installed.

  **Breaking:** `quality-gate dashboard --native` is gone. The native window is the
  `IJSDashboardApp` binary in the new package; terminal, JSON and HTML output are unchanged.


## [3.1.2] - 2026-09-03

### Fixed

- **`xcode-build` asked every project to build for the Mac.** The destination defaulted to
  `generic/platform=macOS` unconditionally. GameApp declares one scheme per platform —
  `iConquer_iOS`, `iConquer_macOS`, `iConquer_tvOS`, `iConquer_visionOS` — and
  `preferredScheme` finds no scheme matching the container name `GameApp`, so it took
  `schemes.first` (`iConquer_iOS`) and asked xcodebuild for a Mac. The result was
  `xcodebuild exited 70`, a wall of destination noise, and not one file reference.

  The destination now comes from the chosen scheme's own `SUPPORTED_PLATFORMS`, read via
  `-showBuildSettings`. An explicit `destinations:` still wins — the author has said what
  they want. When the settings cannot be read the old macOS default stands, because a
  checker that guesses here fails a project for a reason it invented.

  Device families resolve to their **simulator** destination. `generic/platform=iOS`
  demands a signing identity, and a checker answering "does this compile" has no business
  requiring a development team — it failed GameApp with `Signing for "iConquer_iOS"
  requires a development team`, which is true, irrelevant, and fatal on any machine without
  the team configured, including every CI runner. Chosen over forcing
  `CODE_SIGNING_ALLOWED=NO`, which would override the project's own settings to ask the
  same question.

  **Cost: 16-32s per run.** Reading the settings means a second `xcodebuild` spawn on top
  of the `-list` used for scheme discovery, and `-showBuildSettings` is not fast — measured
  at 16s, 17s and 32s across three projects, one of which returns an empty array for its
  trouble. Pinning `destinations:` in a project's `.quality-gate.yml` skips the query
  entirely, the same way `scheme:` skips `-list`; that is the lever for a project that
  wants the time back.

  **This makes iOS projects build for the first time.** Any that were failing this way have
  not been compiled by the gate at all, so the next sweep may surface real errors that were
  masked. Those are discoveries, not regressions — the first one found was a dependency
  advertising an iOS floor it could not honour, and it had been green on the host for
  months.

### Added

- **`xcodeBuild.skipPluginValidation`**, default off. Xcode validates a package plugin
  interactively before letting it run and a gate cannot answer that prompt, so a project
  depending on such a package failed with `exit code 1 but produced no further output` —
  a message naming nothing and pointing nowhere. Enabling it says the project accepts
  running its dependencies' build-time plugin code unvalidated, which is why it is a
  per-project decision and not a default.

### Fixed

- **A module built by another compiler was reported as a documentation defect.** `doc-code` and
  `doc-comment-code` compile fences against `.build/debug` without running `swift build` first —
  deliberately, so they read a finished build rather than racing one. Nothing verified that build
  was usable. After an `xcode-select` switch on 2026-09-01, every project whose `.build` predated
  the new toolchain produced `compiled module was created by an older version of the compiler`,
  and the reporter rephrased the cascade behind it as claims about the author's prose: an
  unresolvable `some Protocol` in a signature puts every parameter out of scope, and
  `cannot find 'decoder' in scope` was reported as *"references 'decoder', which nothing in the
  fence defines"* — against fences that were correct. **605 findings across 57 projects, none of
  them real.** One package read as broken for four days on documentation nobody had touched.

  `ArticleAuditor.reduce` now treats a module/compiler version mismatch as a **barrier**, the
  same class as `no such module`: both carry a source location naming the `import` line, and both
  have a real problem that is the build. Both directions are matched — a toolchain moves forward
  when a beta is adopted and backward when it is abandoned.

  A barrier now also **suppresses the cascade behind it**, which is where the damage was. The
  barrier's own located error is kept, so `no such module`'s deliberate report-it-twice contract
  survives: the reader still gets one line to edit, and it says `rebuild` rather than naming
  innocent ones.

  This is the fifth phrasing added to a check whose own test file already warned that *"the
  compiler has at least four ways to say it could not proceed, and the one this package produces
  was not the one being matched."*

## [3.1.1] - 2026-09-02

### Fixed

- **`pointer-escape.return-from-with-block` flagged a borrowed argument.** The return path
  asked *does a tracked pointer appear anywhere in this expression*, when the rule is about what
  **leaves** the block. `return read(into: raw)` returns an `Int`; the pointer went in as a
  borrow. Every syscall wrapper written in the obvious way was reported, and the fixes it
  invited — hoisting the call into a `var` outside the block, splitting one line into three —
  were worse code written to satisfy a checker.

  `isPointerExpression` now classifies the call rather than scanning it: a method that consumes
  a buffer to produce a value returns the value, a member reached through the pointer returns
  the pointer, an initializer may keep what it is handed, and an ordinary function returns
  whatever it returns. Effect markers are unwrapped first — `try f(p)` took the broad path, so
  the same code passed unthrown and failed thrown.

  **Coverage is unchanged.** Handing a pointer to a function whose contract is unknown is still
  reported by `passed-as-inout`'s conservative fallback, and `allowedEscapeFunctions` remains
  the way to say a named function borrows rather than keeps.

### Changed

- **`task-captures-self-no-isolation` says what the problem is, and stops prescribing a fix the
  compiler rejects.** It advised `await self.method()`. A non-detached `Task` inherits its
  actor's isolation — since Swift 5.5 — so awaiting a *synchronous* isolated member is redundant
  and the compiler answers `warning: no 'async' operations occur within 'await' expression`. A
  rule whose remedy trades an error for a warning teaches people to stop reading it.

  The finding is an **ordering** hazard, not a data race: the work is deferred, and what it
  finds when it runs may not be what the author was looking at. The message and the guide now
  say that, and name the three fixes that work — do the isolated work before the `Task`,
  snapshot into locals named apart from the properties, or move a multi-step sequence into one
  isolated method the `Task` awaits.

  The rule itself is unchanged. A narrowing was proposed and rejected: it would also have
  stopped the rule flagging `self.someMethod()` inside a `Task`, which is the shape of every
  real defect it has found.


- **`main-actor-deinit-touches-state` contradicted `task-no-deinit`.**
  `collectStoredProperties` skipped `static` but not `nonisolated`, so a property
  declared outside the type's isolation still counted as isolated state. That made the
  pair unsatisfiable: one rule asks for a `deinit` that cancels a stored `Task`, the
  other forbids a `deinit` that touches isolated state, and `nonisolated(unsafe)` — the
  declaration that resolves it — was ignored. Nonisolated properties are now skipped, as
  static ones already were; a deinit touching an ordinary isolated property still fails.


- **`a11y.swiftui.hardcoded-color-string` flagged computed colours.** It fired when *any*
  component argument was a literal, so `Color(hue: temperature, saturation: 1, brightness: 1)`
  — a visualisation ramp whose hue carries the data — was reported as a hardcoded colour
  bypassing Dark Mode. It now requires *every* component to be a literal, which is what
  "hardcoded" means and what the suggested fix assumes.
- **`fp-division-unguarded` flagged a converted literal.** `isNonZeroLiteral` recognised
  `1000` but not `Float(1000)`, so `Float(level) / Float(1000)` was reported as needing a
  zero guard on a divisor that cannot be zero — a guard no one can write meaningfully. A
  single-argument numeric conversion is now unwrapped and the literal inside judged, so
  `Float(0)` and `Double(count)` are still flagged.


- **`a11y.swiftui.color-only-differentiation` missed the strongest companion there is.**
  The rule accepted a state-varying `.opacity`, `.font`, `.fontWeight` or
  `Image(systemName:)` as proof that colour was not the only signal, but not a
  state-varying `Text`. A button reading "Results saved for Justin" versus "Save results
  for Justin" was reported for signalling by colour alone while stating its state in
  plain language — the one form a colour-blind reader gets with no inference at all.
- **`a11y.swiftui.fixed-font-size` flagged `@ScaledMetric`.** `.font(.system(size:))` was
  reported regardless of what the size argument was, so the sanctioned way to keep a
  designed point size while growing with Dynamic Type looked identical to a hard literal.
  A size that reads a `@ScaledMetric` property in the same file is now accepted; a
  literal, or a plain `let`, still is not.


- **`xcode-build` built a dependency instead of the app under test.** `discoverScheme`
  returned `schemes.first`. With Swift package dependencies, `xcodebuild -list` reports
  a scheme per resolved package beside the project's own, and a dependency often sorts
  first: `SampleApp 4` lists `["BusinessMath", "BusinessMath-Package", "SampleApp 4"]`.
  The checker built `BusinessMath`, which compiles cleanly, exited 0, and reported
  `✓ PASSED` for an app whose sources it never touched. Verified by appending a type
  error to a file in the app target: `xcodebuild` exits 65 with 15 errors while the
  checker passed in 4.3s. It now prefers the scheme named after the project or
  workspace, falls back to the first, and the same broken build fails in 10.9s with the
  compiler's own message.
- **A failing `xcodebuild` could pass if its output was unparseable.** `anyBuildFailed`
  required a nonzero exit *and* a parsed `.error` diagnostic, so a compiler message in
  a format `parseBuildOutput` does not recognise would have been reported as a pass.
  The exit code now decides the verdict on its own; parsing decides only what to show.
  A failure with nothing parseable now reports the exit code, the destination, and the
  tail of xcodebuild's output rather than nothing at all.


- **`doc-lint.catalogue-excluded` read manifest comments as declarations.** The
  detector scanned `Package.swift` textually without skipping comments, so a
  comment *mentioning* `exclude:` was reported as an exclusion.

  Found the day it shipped, against `SwiftMCPServer` — whose manifest carries
  "DO NOT add `exclude: [\"SwiftMCPServer.docc\"]` here" above a paragraph
  explaining that excluding a catalogue silently empties the documentation. The
  rule read that warning as the act it warns against, so the one repository that
  had diagnosed the problem most carefully was the one reported as committing it.
  Exactly backwards.

  Comments are now stripped before the scan. The stripper is naive by design — it
  does not track string literals, so a `//` inside a quoted path would truncate
  that line. A manifest path containing `//` is not a thing, and parsing Swift to
  lint a documentation declaration is more machinery than this check is worth.

  Three tests: a line comment, a block comment, and a real exclusion sitting next
  to a comment that mentions a different one.

  The stripper's first version split on a `"\n"` literal, which is the CRLF defect
  this package's own `safety` checker exists to catch — and it caught it, blocking
  the commit. `"\r\n"` is a single `Character` in Swift, so a literal `"\n"` never
  matches it and a file written on Windows returns as one element holding the whole
  document. It splits on `\.isNewline` now.

### Reverted

- **`doc-comment-code` is opt-in again.** It was promoted into the default set
  earlier the same night and is reverted here, because the survey that justified
  the promotion did not cover the fleet it claimed to.

  The promoting commit recorded "39 gate-configured repositories surveyed, 5 red,
  60 errors, all repaired first". The 39 was real; the "all" was not. That survey
  globbed `Swift/*/.quality-gate.yml` — one directory, one level deep — while
  `find` over the same tree returns **86**. The 47 it missed were every repository
  living in a subdirectory: `Tools/`, `harbor/`, `Playgrounds/Math/`, `Embedded/`,
  `Princeton/`.

  The blind spot was not random with respect to the answer. A full sweep after the
  flip found **12 red repositories carrying 162 errors**, and every one was in a
  subdirectory — five in `Tools/`, which is where this package itself lives. The
  sampled 39 were green precisely because they were the top-level packages that
  had already had attention paid to them.

  | Repository | Errors |
  | :--- | ---: |
  | `Playgrounds/Math/MathKitMarketData` | 61 |
  | `Tools/SwiftCLIKit` | 49 |
  | `Ignite` | 17 (declined via `excludedCheckers`) |
  | `Tools/SwiftMCPServer` | 10 |
  | `harbor/BioReadoutsKit` | 8 |
  | `Tools/swiftOAuth` | 8 |
  | `Tools/SwiftDeterminism` | 7 |
  | `harbor/HarborKit` | 6 |
  | `Tools/SwiftMCPClient` | 5 |
  | `harbor/EdgeSDK-Swift`, `harbor/BioReadoutsKit-HealthKit` | 3 each |
  | `harbor/HarborWatchKit`, `harbor/BioReadoutsKit-Polar` | 1 each |

  The bar `doc-code` met is unchanged and still right: adopt the convention by
  repairing the documentation, never by relaxing the rule. This rule has not met
  it yet. Re-promoting takes a survey enumerated with `find` rather than a glob,
  invoked as `--check build --check doc-comment-code`, and the 12 reds repaired
  first. `MathKitPro`, `trace-package` and `book-companion` were
  repaired during the attempt and stay repaired.

  **Kept from the attempt**, because both stand on their own: `excludedCheckers`
  and the `module-unavailable` warning. The latter is what made the full sweep
  trustworthy — a survey run without `build` reports SKIPPED on a cold `.build`
  and reads as clean, which is how three repositories looked green on the first
  pass and were red on the second.

### Changed

- **The pre-push hook runs `--check all` rather than the default set**, and
  `scripts/install-hooks.sh` can now update a hook it previously wrote.

  The default set omits the three checkers that are opt-in on convention —
  `doc-run`, `doc-claims`, `doc-generated` — and `xcode-build`, which opts out on
  cost. A push is the last cheap moment to correct that omission, and the omission
  was not theoretical: four iConquer repositories carried `doc-run` failures for
  two months — one crash, three hangs, one non-deterministic article — while every
  local gate run reported 0 errors and 0 warnings. Nothing was wrong with the
  checker. It was never selected, and the CI that does pass `checks: "all"` was
  disabled on two of the four and absent on a third.

  The installer previously refused to touch an existing hook and exited 1. That
  made it write-once: every repository that had ever run it was pinned to whatever
  the hook said that day, and a correction here reached none of them — which is
  precisely how the pre-push hook stayed on the default set across the fleet. It
  now recognises its own marker and updates in place; a hook it did not write is
  still refused unless `--force` is passed.

  `pre-commit` deliberately stays on the default set. Commits are frequent and the
  fast set is the right trade there; the push is where completeness is worth
  paying for. Cost where it is cheap: `xcode-build` is 1ms on a SwiftPM package
  with no project to build, and `doc-run` is ~0.65s per article — 36s for this
  package's 56 articles, each compiled and executed twice.

### Changed

- **`doc-comment-code` is in the default checker set.** It shipped opt-in because
  16 of this repository's 20 `///` fences failed the day it was written, and a
  gate that is red on arrival gets skipped. Promotion was gated on the fleet, not
  on this package: 39 gate-configured repositories surveyed, 5 red, 60 errors,
  all repaired first — with **zero** `<!-- docs:illustrative -->` markers, on the
  same terms `doc-code` met. `--full` is unrelated and still means "the slow ones
  too".

  The errors were not all one thing, which is the part worth keeping. Most were
  ordinary breakage — fences naming values nothing defined, one that called
  `countLeaves(...)` with `...` as the argument. Two other shapes recurred:
  **platform-gated types** (`PolarBleApiAdapter`, `HKHealthStoreAdapter`), which
  exist and are complete but are compiled behind `#if canImport(...)` for iOS or
  watchOS and so are absent on the macOS where documentation builds; and
  **quoted declarations**, fences showing the shape of the very type they were
  attached to, which cannot compile without fabricating a redeclaration. The
  first were fixed by parameterising the example, the second by converting to
  DocC symbol links.

### Added

- **`excludedCheckers`** in `.quality-gate.yml` — the config form of `--exclude`,
  unioned with the flag. It applies to the default set and to `all`, and
  deliberately **not** to an explicit `--check <id>`: naming a checker is a
  request to see what it says, and a config file should not silently refuse that,
  or the excluded package becomes unexaminable and the exclusion stops being
  reviewable.

  It exists for a package a checker cannot evaluate at all. `Ignite` is the case
  and currently the only one: it depends on swift-markdown, whose C target
  `cmark_gfm_extensions` the fence compile cannot reach, so compilation stops at
  that barrier before a single fence is read — 16 of its 17 findings are that
  barrier restated. The entry records "this checker cannot evaluate this
  package", which is true. It does not record "this package's documentation is
  fine", which is unknown, and stays unknown until the fence compile learns to
  feed a package's C-target module maps to the compiler. That is the real fix and
  is not this change.

### Changed

- **`doc-code.module-unavailable` and `doc-comment-code.module-unavailable` are
  warnings, not notes.** With no built module under `.build/debug` neither checker
  examines a single fence — but a note never reaches the summary line, so the run
  printed `PASSED` having looked at nothing. That is the vacuous pass `doc-lint`
  was already hardened against, and `doc-code` has been default-on while quietly
  capable of it.

  A warning rather than an error, because the two cases differ: a missing
  catalogue is a fact about the project, while an unbuilt module is only the
  order the checkers ran in — the full gate already fixes it by running `build`
  (registry position 173) before `doc-code` (177) and `doc-comment-code` (180).
  The warning therefore fires on a standalone `--check doc-comment-code`, which
  is precisely the invocation that would otherwise be believed.

  Found by trusting it: a fleet survey of 39 repositories run as
  `--check doc-comment-code` recorded every cold-`.build` repository as SKIPPED
  and read that as clean. Re-running as `--check build --check doc-comment-code`
  turned three of those "clean" repositories red — 23 real errors that the first
  pass had reported as nothing to see.

### Added

- **`doc-lint.catalogue-excluded`** — a target that owns `X.docc` but excludes it
  from its `sourceFiles` is now a warning. `exclude:` and `resources:` both silence
  SwiftPM's unhandled-file warning for a catalogue, and only `resources:` leaves it
  where swift-docc-plugin can find it. The target is still passed to DocC and still
  produces symbol documentation; its *articles* are simply absent, so their curation
  and links go unread and the run passes.

  Found the hard way in this package: 34 of 35 catalogues were declared with
  `exclude:`, and establishing that took injecting the same broken symbol link into
  two catalogues — one declared each way — and observing that only one was reported.
  The checker now says it outright. Reading those catalogues for the first time
  surfaced 27 warnings, including a catalogue advertising a protocol conformance the
  code deliberately rejects for safety.

  Parsed textually rather than by evaluating the manifest: `Package.swift` is a
  program, and running someone's build description to lint their documentation is a
  larger permission than this check needs. A catalogue named by a variable rather
  than a literal is therefore not seen — which under-reports and never invents a
  finding.

### Changed

- **doc-lint's coverage note no longer counts targets it did not read.** It said
  "examined N target(s) owning a DocC catalogue", where N was targets that *own* a
  catalogue rather than targets whose catalogue DocC received. The two are equal in
  a correctly declared package, which is why the difference went unnoticed until
  they were 1 and 35. The note now separates them when they differ, naming the
  targets, and when they agree it says so explicitly rather than leaving it implied.

  The `docTarget` branch of the same function already drew this distinction — it was
  written after a pinned `docTarget` hid 115 of 116 modules. The narrow case had been
  fixed and the broad one left, because nothing indicated `exclude:` withheld
  catalogues too.

- **`ProcessRunner` moved to [`swift-process-kernel`](https://github.com/jpurnell/swift-process-kernel)
  and is re-exported from `QualityGateCore`.** Nothing about it was
  quality-gate-specific: it answers a Foundation problem, in that `Process` offers
  three ways to wait forever and production code finds all of them.

  It moved because it could not be shared. Anything wanting the runner had to depend
  on the whole gate, and this package depends on `swift-vigil` — so vigil adopting it
  would have closed a dependency cycle. `bounded-io` was therefore unsatisfiable in
  that repository: the rule's own suggested fix named a symbol vigil could not import,
  and writing the correct fix did not clear the rule. That is the same failure the
  `kernelPath` work already fixed once for foreign repositories, appearing again from
  the other direction — a repository the gate *depends on* rather than one it audits.

  No call site changed. The 23 sites across 18 targets still say `ProcessRunner.run(…)`
  and reach it through `QualityGateCore` as before, via `@_exported import` — the
  pattern this package already uses in five places. Naming the dependency in each
  target would have been 18 `Package.swift` edits to relocate a symbol none of them
  chose the home of.

  `ProcessRunnerDeadlineTests` and `ProcessRunnerStdinTests` moved with it, so the
  corpus of hang variants lives beside the code it constrains and there is no second
  copy to drift. Verbatim apart from the timeout notice appended to stderr, which said
  `quality-gate:` and is now `process-kernel:`.

  **`BoundedIOAuditor.defaultKernelPath` is now vestigial** and matches no file in any
  repository, this one included. A repository whose spawns all route through the shared
  runner has no in-tree kernel and correctly needs none — its unbounded primitives are
  *absent* rather than *contained*, which is the stronger property. Whether a
  per-repository kernel is still the right shape, or the rule is now simply "call the
  package", is left open rather than guessed at: changing that default changes the
  verdict for every repository the gate audits. The constant's documentation now says
  so instead of claiming, untruthfully, that it names this package's own type.

### Fixed (self-audit)

- **`security.ssrf` reported a URL built entirely from a same-file constant.**
  `URL(string: "https://\(Self.allowedHost)/lcdb")`, where `allowedHost` is a
  `static let` holding a string literal, has no dynamic input in it — and the suggested
  remedy, *validate against an allowlist of expected hosts*, cannot be applied to a value
  that is already a literal. The finding was unactionable as well as untrue.

  A literal whose every interpolation resolves to a `let` declared in the same file with a
  plain string-literal initialiser is now treated like the non-interpolated literal the
  rule already accepted.

  **The exemption is deliberately narrower than the a11y and HIG ones fixed alongside it.**
  Those turned on facts visible in the expression itself — an implicit member access with
  no base, a literal `.none` argument, a sibling modifier in the same chain. This one needs
  to know what an *identifier means*, and a security rule that guesses in the permissive
  direction is worse than one that occasionally over-reports. So it fails closed: a `var`,
  a function parameter, a computed property, a name declared in another file, a constant
  built from its own interpolation, or a URL where only some segments are constant all stay
  flagged. Seven tests, five of them guarding exactly those cases.

- **A replayed result now leads with its provenance instead of trailing it.** The
  `Replayed from cache` notice was appended, so it rendered *after* the diagnostics it
  qualifies — the last line of a block whose opening lines read as fresh findings. It is
  now the first diagnostic, and it names the run it is replaying:

      ℹ️  note: Replayed from cache: this checker did not run (produced 2026-08-26 21:37:48 UTC).
                Every finding below is from that run, as are any coverage or timing figures.

  The timestamp comes from the cache entry's modification time, since `CheckResult`
  records a duration but not a date, and is formatted in UTC under a POSIX locale so the
  line compares cleanly across machines and logs.

  This is the counterpart to the caching fix above rather than a cosmetic one. Both
  substantive bugs found that day — a cached failure replaying forever, and the release
  preflight reporting the CLI's own version as the surveyed project's — presented as a
  confident, specific, wrong statement, and in both cases the tool held what it needed to
  say something true. Placing that below three red errors put the one line that explains
  them where it would be read last, or filtered out entirely by a grep for `error:`.

- **A cached failure replayed forever, wedging commit retries.** `evaluate` stored every
  result regardless of status and replayed every result regardless of status. One
  contended run — a `swift test` starved by builds in three other repos — produced three
  real `DocCodeAuditor` failures, and the gate cached them. Every subsequent run replayed
  that verdict without executing anything, and the repo's pre-commit and pre-push hooks
  stayed blocked. `--no-cache` runs of the same checker passed in 167s throughout.

  The trap is specific and worth naming: the fingerprint holds only while the tree is
  unchanged, and **retrying a blocked commit is the one workflow that re-presents an
  identical tree on purpose**. Any real edit rotates the fingerprint and forces a genuine
  re-run, so a poisoned entry is invisible during ordinary development and bites exactly
  when someone is trying to get unstuck — and is least inclined to doubt a red result.
  Deterministic replay of one bad result is indistinguishable from a deterministic bug.

  A failure is now never replayed and is evicted when read, and never stored. The
  asymmetry is the point: a pass is a claim about the source, and this project already
  enforces the invariants that make replaying one safe — `TemporalDeterminismAuditor`
  forbids wall-clock nondeterminism, `StochasticDeterminismAuditor` forbids unseeded
  randomness. None of that covers a failure, which can come from contention, a killed
  subprocess, an OOM or a codesign hiccup. Passes and warnings stay cached, so the speed
  benefit is untouched; the only cost is re-running a checker that just failed, paid
  exactly when ground truth is wanted instead of a replay.

  Evicting **on read** rather than only guarding the write is what fixes caches that are
  already broken — there were 166 stored failures across 26 repos on the machine where
  this was found (thanks to the GameMatch session for measuring that, and for the
  commit-retry framing). A store-side guard alone is forward-only. Entries whose
  fingerprint never recurs stay on disk but are inert; the ones that would have replayed
  are now evicted on contact.

- **Five rules fired on code they do not apply to.** Each was reported as a real finding
  against a shipping app, and each asked for a change that would make the code worse.

  `hig.settings-scene` / `hig.menu-commands` resolved platform once per project from
  `Package.swift`; a repo with no manifest at its root — an Xcode project, or a monorepo
  of packages — fell back to `.all`, which contains macOS. A watchOS app was told to add
  a `Settings` scene, which is macOS-only and would not compile there. `auditSource` now
  prefers a platform the file states about itself (`PlatformDetector.detectAppPlatform`),
  using only markers that cannot appear elsewhere — WatchKit, `ImmersiveSpace`, AppKit,
  ActivityKit, `os(…)` conditionals. A file with no marker keeps the old behaviour.

  `a11y.missing-reduce-motion` matched every member access named `animation`.
  `TimelineView(.animation(minimumInterval:))` is a schedule — a render clock — and
  gating one on Reduce Motion stops the view updating at all; it is an implicit member
  expression, so it has no base where a modifier always does. `.animation(.none, …)` is
  already the reduced-motion outcome.

  `a11y.hardcoded-color-string` reported `Color(hex: someProperty)`. That value is chosen
  at runtime and there is no literal for the suggested fix to replace; a component must
  now be a literal.

  `a11y.color-only-differentiation` reported a glyph that changed colour *and* opacity on
  the same condition. A sibling modifier in the chain that varies and changes something
  other than colour — opacity, weight, symbol variant, or the `Image(systemName:)` itself
  — is the companion the rule asks for, and the one a colour-blind user can see.

  `a11y.standard-shortcut-override` flagged Command-comma bound inside
  `CommandGroup(replacing: .appSettings)`. The accommodation already existed for
  `newItem`/`saveItem`/`printItem`/`undoRedo`/`pasteboard`; `appSettings` was simply
  missing from the placement map, so adopting the system convention read as repurposing it.

  13 new tests, each pairing the false positive with a regression guard proving the true
  positive still fires. Found by driving a real app (harbor) to zero: of its 30 warnings,
  11 were these false positives, and two portfolio-wide clusters — 439 colour-only and 147
  hardcoded-colour occurrences across 74 projects — were this imprecision multiplied, not
  debt. The institutional consistency score moved 0.00 → 1.00.

- **`quality-gate release` reported its own version as the surveyed project's.**
  `Release.swift` passed `QualityGateCLI.configuration.version` as `declaredVersion`, so
  every package the preflight was ever run against was told *"the CLI reports version
  3.1.0"* — quality-gate's number, stated as a fact about someone else's release. Every
  other input in that command is read from the surveyed tree; this one input was not.
  Reproduced in two unrelated library packages, which were each told the same 3.1.0.

  The finding was not merely noisy, it was unactionable: its remedy said *"set the declared
  version to X"*, and a library that declares no CLI version has nothing to set. A rule
  whose remedy cannot be performed teaches people to ignore the rule.

  `ReleasePreflight.versionParity(declaredVersion:)` now takes `String?`, where `nil` means
  the project declares no version and there is therefore no disagreement to report — the
  tag check beside it still runs. `Release.swift` reads the version from the surveyed tree
  via the new `ReleasePreflight.declaredVersion(inProjectAt:)`, which scans `Sources/` for
  the `version: "X.Y.Z"` / `version = "X.Y.Z"` literal that both a `CommandConfiguration`
  and a `static let` take. Running the gate on itself still resolves 3.1.0, now by reading
  its own source rather than by being handed it.

  `ReleaseReadinessAuditor.scanForVersionInSources` now delegates to that same function
  instead of keeping a second copy of the heuristic — two copies of "what version does this
  project declare?" drifting apart is precisely the failure this rule exists to catch.

- **`DocLinter.docc` was excluded from its own target, so `doc-lint` had never once read
  the article it ships.** `exclude:` does not mean "don't build this" — it removes the path
  from the target's `sourceFiles`, and `sourceFiles` is exactly where swift-docc-plugin
  looks for a catalogue (`SourceModuleTarget.doccCatalogPath`). DocC was still handed the
  target and still linted its in-source `///` comments, so the check went green; the
  landing page was simply never opened. The exclusion arrived in ad1fca5 as a side note to
  an unrelated rule change — *"Also excludes .docc catalogs from all targets to eliminate
  54 SPM warnings"* — which is the shape of the problem: the warning was real (SwiftPM's
  native build system has no rule for `.docc` and calls it unhandled), and it was answered
  by hiding the file rather than declaring it.

  `DocLinter` now declares the catalogue as `resources: [.copy("DocLinter.docc")]`.
  SwiftPM treats it as handled, so the unhandled-file warning is gone for real, and the
  catalogue stays in `sourceFiles` where the plugin can find it. Verified by generating the
  archive and confirming the landing page's prose is in `doclinter.json` — not by trusting
  a green check, which is what produced this in the first place.

  With the article live, two defects in it surfaced immediately:

  - The **"Exit Codes" table** described behaviour the checker does not have — it claimed
    exit 1 meant "documentation has warnings (configurable)" and exit 2 meant errors.
    `createResult(output:exitCode:duration:)` fails on a non-zero build exit *or* any
    error-severity diagnostic, and warnings never fail on their own. Replaced with a
    **Verdict** section stating the actual rule, plus a **Target Selection** section
    covering the every-catalogue-owning-target default and the `docTarget` narrowing, which
    the article predated.
  - A symbol link written against the module page (`` `createResult(...)` `` rather than
    `` `DocLinter/createResult(...)` ``) resolved to nothing. DocC caught it on the first
    build after the change — the first time this catalogue had ever been checked.

  **34 other targets still carry the same exclusion** and are still unlinted articles. Same
  one-line fix each; not swept here.

### Fixed (checker correctness)

- **`accessibility`'s CLI rules audited the files that assert on escape sequences and never
  the files that write them.** `FrontendResolver` selected the `.cli` frontend by *import*,
  and a terminal toolkit never imports itself — its own sources are the module. So the
  detector ran over every consumer of `SwiftCLIKit`/`ArgumentParser`, which in practice
  means the toolkit's test target, and never over the toolkit. On SwiftCLIKit that was 9
  warnings, all of them `#expect(x == "ESC[31m")` in tests, while
  `AlternateScreen.writeEscape("ESC[?1049h")` — an unguarded `write(2)` to a raw file
  descriptor, exactly what `a11y.cli.cursor-control-no-tty` exists to catch — was invisible.
  Four things were wrong and all four are fixed:

  - `FrontendResolver.resolve(importedModules:declaringModule:)` now considers the module a
    file *belongs to* alongside the ones it imports, so a CLI toolkit audits itself. The new
    parameter defaults to `nil`, leaving import-only resolution unchanged for every other
    caller.
  - `AccessibilityAuditor` skips test targets. A test asserting that a widget produces
    `ESC[31m` is not a program writing `ESC[31m` to anyone's terminal. Resolved through the
    existing `TargetTypeMap`, which gained `target(forFile:)` — the lookup behind
    `targetType(forFile:)`, exposed because the module *name* was needed too, and because a
    caller sometimes needs to tell a miss from a match rather than read it strictly.
  - `honorsColorPreference` matched its markers as bare substrings, so `TERM` matched the
    word `TERMINAL` and any file mentioning a terminal in a doc comment silently switched
    off all three `a11y.cli.*` rules for its whole length — the rule was defeated by prose
    about the thing it audits. Markers now match at identifier boundaries. This costs the
    compound spellings (`noColorFlag` alone no longer registers), which is the intended
    direction: a marker that costs nothing to trip cannot be told apart from a decision.
  - All three rules now fire only on literals that **reach output**, walked up the ancestor
    chain to a call that writes. A constant naming an escape, or a function returning one,
    emits nothing — the caller decides whether to write it and whether to gate that on the
    user's preference. Without this every terminal library was a wall of findings for having
    a vocabulary. The walk is syntactic and stops there: a literal assigned to a variable and
    printed three statements later is not followed, because that is dataflow and this is a
    linter. The missed case is the quieter of the two failures, and it was the opposite
    error — treating every literal as output — that made these rules unusable.

  Net on SwiftCLIKit: 9 findings, 0 of them real → 1 finding, and it was a genuine bug.

### Added

- `AccessibilityCLITests`, covering the CLI detector's marker matching and its notion of
  emission. The detector had no tests of its own; the SwiftUI detector's suite was the only
  thing exercising the auditor.

## [3.1.0] — 2026-08-25

The gate stops paying for, and stops hiding, its own runs: index ingestion is paid once
instead of per run, a truncated run is reported as truncated, and the recursion survey's
22-package corpus reaches **zero errors** (from 174 errors / 279 warnings at its start).

### Fixed (checker correctness)

- **`recursion`'s superseded set is derived, not maintained — Pass 1's verdicts are
  provisional by construction wherever the index can answer.** The hand-kept
  `supersededByUSR` list grew twice in one session, each time *after* a false positive
  shipped in the wild, and five rules it never gained (`computed-property-self`,
  `setter-self`, `subscript-self`, `subscript-setter-self`, `convenience-init-self`) still
  carried final syntactic verdicts in indexed projects — the same latent defect, waiting
  for a package to trigger it. Probes showed the index already answers all five: accessors
  are indexed as callable `getter:x`/`setter:x` methods, and a self-recursive initializer
  carries a `calledBy` self-edge the graph simply never admitted (`isCallable` now accepts
  `constructor`; `analyzeInitializer` now records a `DeclarationInfo` so inits join the
  site handoff). Pass 2 classifies a self-edge by the index's symbol naming and reports in
  Pass 1's rule vocabulary at Pass 1's severities, and the superseded set is derived from
  that classifier — the next rule Pass 2 learns to answer joins it by construction. This
  also removes an incoherence: a genuine getter self-reference in a covered file
  previously produced *two* findings for one defect (Pass 1's error and Pass 2's generic
  warning). Corpus: zero movement, including SwiftyJSON's five overloaded subscripts.
  Design and probe data: `project-companion/plans/proposals/ProvisionalByConstruction.md`.

- **`recursion` no longer inherits a syntactic answer to a type question — the last 4
  corpus errors clear.** GRDB's `collated(_:_:)` terminates by returning `self.init(impl:
  .collated(…))`, where `.collated` is an enum case; in its other branches the same
  spelling is the recursive static func. Which one a leading-dot member means is decided
  by contextual type, so Pass 1's base-case test saw `return <a call>` in every branch and
  Pass 2 believed it. Pass 1 now records the *positions* of every callee name in such
  returns and defers; Pass 2 asks the index what each name at each position is (a direct
  read of occurrence data, no line heuristics) and a cycle is bounded when some
  participant's return resolves entirely outside it. Both failure directions are
  conservative: an unrecorded or unresolvable name counts as staying in the cycle, so
  missing index data can only add findings. Measured: GRDB.swift 4 errors → **0**;
  swift-collections' single known warning unchanged.
  Design: `project-companion/plans/proposals/TheIndexKnowsWhichBranchReturns.md`.

### Added

- **A truncated run says so (Change C).** A default run stops at its first failing checker,
  and every checker ordered after it was reported as *"not selected"* — language
  indistinguishable from a deliberately narrowed run, which is how one package's false
  positives stayed invisible for months (`ContainmentIsNotInvocation.md` §2.4). The runner
  now returns a `RunOutcome` whose `RunTruncation` names the stopping checker and every
  selected checker that never ran; the terminal summary prints them as **NOT REACHED — 0
  findings from them means nothing** with a pointer at `--continue-on-failure`; and the
  telemetry record carries `truncation` (corpus-kit 1.15.0, optional field, no schema bump)
  so dashboards can finally distinguish "ran and found nothing" from "never ran". Exit codes
  are unchanged. **Expect visible finding counts to rise** on any repository with an early
  failure — behaviour did not change, the reporting stopped implying the tail was clean.

### Performance

- **The IndexStoreDB database persists across runs; ingestion is no longer paid per run.**
  `IndexStoreSession` built the LMDB database in a UUID-named temp directory and deleted it in
  `deinit`, so every run re-ingested every unit record of the store (3,402 here) from scratch —
  profiled at the entire working set of a 15s `--check recursion` run, while the first suspect
  (`TypeDiscriminator`, added 2026-08-24) appeared in zero samples. The database now lives
  beside the store (`.build/quality-gate-indexdb-<store>`), so whatever wipes the store wipes
  the database, and an unusable directory demotes — wipe-and-retry once, then the old ephemeral
  behaviour as the ladder's floor.

  Persisting the directory alone was measured insufficient: IndexStoreDB saves its database
  (renames `v13/p<pid>-…` back to `v13/saved`) only in its destructor, and the process-lifetime
  `SharedIndexStore` cache meant no session was ever released. The CLI now drains the shared
  cache after all checkers finish (`SharedIndexStore.drain()` /
  `KeyedAsyncCache.removeAll()`, guarded against resurrecting in-flight constructions).

  `unreachable`'s `IndexStorePass` carried a private copy of the same throwaway pattern — a
  *second* full ingestion in the same gate run — and now routes through `SharedIndexStore`.

  Measured (release, `--check recursion --no-cache`): 15.1s before; 20.9s cold (first
  ingestion); **9.3s warm**, with the unit-processing thread down from 4,211 profile samples
  to 40. Design and measurements: `project-companion/plans/proposals/IngestionIsNotAnalysis.md`.

### Changed

- **The README now leads with the documentation ladder rather than the word "linting".** The
  opening described the package as "Modular, AST-powered static analysis" — a category, not a
  capability, and the category is crowded. What is actually unusual here is that `doc-code`,
  `doc-run`, and `doc-claims` treat an article as a program: assemble it, run it twice, and
  compare the figures it publishes against what it computed. The opening now says that first,
  quotes a real `doc-run` run, and states plainly that `doc-claims` reports **0 claims across 0
  articles** on this repository because nothing here has adopted the `// Result:` convention —
  the checker's find came from another package. A headline feature the repository does not
  itself use is worth disclosing before a reader discovers it.

### Fixed

- **Six stale figures in the README, none of which anything compiled.** Every one had drifted
  in the same direction — downward, because the package grew and the prose did not:

  | Claim | Said | Actual |
  |---|---|---|
  | Checkers | 33 | 45 built-in |
  | Tests (opening) | 1,732 | 3,326 |
  | Tests (tree) | 1,662 across 151 files | 3,326 across 59 targets |
  | Checker modules | 29 | 45 |
  | DocC catalogues | 27 | 35 |
  | `doc-code` scope | 50 articles, 152 fences | 56 articles, 161 fences |

  The test figure is now the **executed** count from a full `swift test` run (3,257
  swift-testing cases + 69 XCTest, 0 failures), not a count of `func test` / `@Test`
  declarations. Those disagree — a declaration grep returns 3,505 — and the executed number is
  the one a reader can reproduce with one command.

  The checker count needed a definition, not just a recount. The gate prints **46**; the
  registry holds **45** built-ins, and the 46th is `CustomRulesChecker`, present only because
  *this* repository declares custom rules. The README documents the tool, so it claims 45 and
  the difference is now stated rather than left to look like an inconsistency.

  **This is the same failure `doc-lint`'s scope note already records**, and it is worth naming
  twice: a number written into prose has nothing checking it, so it survives exactly as long as
  nobody recounts. The durable repair is not a more careful edit — it is preferring figures the
  checker computes and prints on every run. `doc-code`'s "56 articles · 161 fences · 0 not
  analyzed" and `doc-run`'s "54 ran cleanly and reproducibly" cannot go stale, because nothing
  stores them.

### Fixed

- **A stale claim shipping inside the binary.** The hint on `self-reference-unresolved` still told
  readers that "the index pass ... does not yet [admit self-edges] — it reports cycles of two or
  more participants only". It admits them as of the previous commit, which is the entire reason
  those notes fell 292 → 34. Caught by reading the deployed binary's own output rather than the
  source. A message string is exactly as capable of outliving its fix as a design document is, and
  is read by more people; it now names what a surviving note actually means — a file the index
  could not see, and which of the three reasons applies.

- **A fresh index store can still be useless, and the pass now says so.** bitchat matched 0 of
  1900 base cases. Its store holds 140 units — every one a Clang `.pcm` module, not one Swift
  source unit — because its index build failed before reaching the package's own code, leaving an
  artifact new enough to pass the freshness check. **Freshness was checked; usefulness was not.**

  Nothing was mis-reported, because supersession is already scoped to files the index actually
  covered, so bitchat degraded to "the syntactic pass decides". What was missing was diagnosis:
  the coverage note now distinguishes *no symbols at all* from partial coverage, and reports the
  number of files indexed rather than leaving it to be inferred.

  **The residual `self-reference-unresolved` notes are mostly not a gap.** Classifying all 34
  across the survey gives three kinds, and only one is a defect: ~23 are code not compiled in
  this configuration (a `#if os(Windows)` file on macOS; swift-collections targets behind the
  `UnstableContainersPreview` package trait, which is off by default) — no index will ever cover
  those and the note is correct; ~5 are in test targets, which `swift build` does not compile;
  the rest are bitchat's. Documented in the checker's own DocC rather than left to be rediscovered.

### Fixed

- **The index pass now adjudicates direct self-recursion, and 258 of the 292 undecidable notes
  went away.** Tarjan reports direct recursion as a *one-node* component and the cycle loop
  required two or more participants, so nothing in the index pass ever looked at a self-call.
  That was tolerable while the syntactic pass reported every self-call it could name; it stopped
  being tolerable once that pass began deferring overloaded signatures to an index pass that was
  not looking.

  USR identity is the whole point: `encode(_ value: Int16)` calling `encode(value.databaseValue)`
  reaches a *different* USR, so it produces no self-edge and no finding — the question syntax
  could not answer. Across the corpus, `self-reference-unresolved` falls **292 → 34**,
  `unconditional-self-call` **14 → 10** (and those ten are now confirmed by USR rather than
  guessed), `mutual-cycle` errors **48 → 30**, corpus totals **65 errors / 14 warnings → 47 / 10**.

  The remaining 34 notes are all in files the index could not see, and the pass reports its
  coverage rather than leaving that to be inferred. Supersession is deliberately restricted to
  covered files: bitchat's index covers nothing under its package root, and dropping the
  syntactic findings there would trade every finding in the package for none.

  **Three things had to be right, and each was found by the fix failing on the corpus first:**

  - Direct recursion and a cycle need **different** base-case tests. A branch returning some
    other call bounds the first but not the second, since that call may be the next participant.
    Both are now carried separately; conflating them is what silently moved `mutual-cycle` 89 → 72
    on an earlier attempt.
  - **Computed properties and subscripts had no base-case analysis at all** — only functions
    recorded a `DeclarationInfo`. The index graph admits their accessors, so GRDB's
    `containsNonNullValue`, which ends in `return false`, read as unbounded. Both now record one.
  - **IndexStoreDB names accessors `getter:name` / `setter:name`** while the AST records the
    property as `name`. Before that prefix was stripped, the first corpus run reported 38
    findings and *every one of them* was a property getter.

### Fixed

- **`mutual-cycle` stopped trusting a text scan: GRDB 18 → 6 errors, SQLite.swift 2 → 0,
  swift-async-algorithms 2 → 0, no package worse.** The index pass decided whether a cycle was
  bounded by reading the participants' body **text** and looking for the literal `"guard "`,
  inside lines it delimited by counting braces with no awareness of strings or comments. Every
  other shape that bounds a cycle — a bare `return`, or a `return` of anything that is not a
  call — was invisible to it, so bounded cycles were reported as unbounded.

  Pass 1 already answers this correctly from the AST. It now carries that answer across, keyed on
  the definition's canonical path plus its display name: `makeFunctionDisplayName` produces
  `_subtracting(_:_:)` and so does IndexStoreDB's `symbol.name`. Keying on the *line* was tried
  first and matched barely half the corpus — a declaration's line drifts between the passes
  (attributes, multi-line signatures) and a near-miss silently drops the base case. By name the
  rate is 90–95%.

  swift-async-algorithms is the shape that proves it: `AsyncBufferedByteIterator`'s
  `reloadBufferAndNext()` ↔ `next()` really is a cycle, and really is bounded — by
  `if finished { return nil }` and a `_fastPath` early return, neither of which is a `guard`.

  **This surfaced a second, older defect and needed it fixed too.** Both base-case walkers
  returned `.skipChildren` from `visit(ReturnStmtSyntax)`, so a `guard` inside a closure within a
  *returned expression* was never reached — swift-collections' `_subtracting_slow` reaches its
  guard through two nested `read { }` closures. The AST pass had been calling those functions
  unbounded all along and the text scan happened to mask it; removing the mask made the
  disagreement visible as five new errors. With the walkers descending, swift-collections is
  unchanged at 6 rather than up at 11.

  A computed coverage note reports how many indexed definitions were marked bounded, so the
  bridge's reach cannot go stale. It reads 0 for bitchat, whose index covers nothing under the
  walked root; Pass 2 contributes no cycle findings there either way.

### Performance

- **`complexity`'s residual superlinearity was the converter defect one level up: n^1.81 → n^0.83,
  and 53.83s → 5.50s on the 259 KB fixture.** The earlier converter sweep closed with `complexity`
  at n^1.37 and recorded the honest uncertainty — *"the converter was a term and not the term …
  CallGraphAmplifier's graph work or BigOEstimator are the untested suspects."* Both suspects were
  wrong.

  A `sample` of a live run attributed 62% of `scanProject` to `CallGraphAmplifier.analyze`, and
  3417 of its 4950 samples to `SourceLocationConverter.init` under `CallFinder.init`. The earlier
  fix had moved that converter out of `recordCallIfLocal` (per call expression) and into
  `CallFinder.init` — but `CallGraphBuilder.build` constructs a `CallFinder` **per function**, so
  the cost went from O(calls × file) to O(functions × file). Still quadratic, one level up, and
  invisible to a fix that had just declared the module done. It is the same shape that same commit
  caught in `PatternDetector.findSuppressedLines` and did not look for here.

  The converter is now built once per file in `build` and passed in. Measured on a function-dense
  series, 244.68s → 10.59s at 272 KB (23×); on the original variadics fixture, 53.83s → 5.50s
  (9.8×). Findings identical on Alamofire (22), SQLite.swift (6), Sitrep (4) and swift-url-routing
  (1), with a regression test pinning that call-site line numbers stay file-absolute — a converter
  built from the wrong tree would renumber every caller after the first.

  An earlier attempt at this residual guessed `CallGraph.callees(of:)`'s linear scan, made it
  **slower** (53.83s → 73.18s), and was reverted. The profiler settled in one run what two
  hypotheses had not.

### Fixed

- **A self-named call is not a self-call: `unconditional-self-call` 279 → 14, and
  `protocol-extension-default-self` 78 → 10 across the 22-package corpus.** The rules matched
  type context + base name + argument labels, which is stronger than bare-name matching and
  still not enough, because Swift resolves overloads by *parameter type*. GRDB declares
  fourteen `encode(_:)` overloads in one file; `encode(_ value: Int16)` calling
  `encode(value.databaseValue)` targets a sibling, not itself.

  Where a signature has more than one implementation, syntax cannot choose, and the site is now
  recorded as **`recursion.self-reference-unresolved`** at note severity rather than asserted as
  recursion. The census is project-wide — a Swift type spans files, and swift-collections
  declares `_ptr(at:)` for `Bucket` in one file and for `Int` in another — and counts only
  declarations with bodies, because a protocol requirement and the extension default satisfying
  it share a signature but are one function.

  A second family came from the base-case heuristic, which accepted only `return <non-call>`.
  Two shapes it missed: a terminating branch that returns a *different* call (GRDB's
  `SQLExpression.between` ends with `self.init(…)`), and an implicit return (Ignite's
  `flatten(_:)` reaches `[]` as the value of an `if` expression, with no `return` keyword).

  **Direct self-recursion and a mutual cycle need different base-case tests**, and conflating
  them is a silent weakening: a branch returning some other call bounds the first but not the
  second, since that call may be the next participant. An intermediate version shared one test
  and moved `mutual-cycle` from 89 to 72 as a side effect. The questions are now asked
  separately and `mutual-cycle` is unchanged at 89, which is the check that the split landed.

  Corpus totals: **174 errors / 279 warnings → 106 errors / 14 warnings**, with 276 sites
  recorded as unresolved. About 5 of the 14 survivors are still false — overloads whose labels
  differ by an extra defaulted parameter, which the census cannot see and only type resolution
  can settle. Design: `project-companion/plans/proposals/SelfCallsNeedTypeAwareness.md`.

- **The same defect in subscripts: `subscript-self` 31 → 0, `subscript-setter-self` 10 → 0.**
  `containsSelfSubscriptCall` matched every `self[…]` with no label or arity comparison at all,
  so SwiftyJSON — which declares five subscripts, with `subscript(sub:)` delegating to
  `subscript(index:)` and `subscript(key:)` — reported on all of them. Subscripts now go
  through the same project-wide census, with two corrections the shape required: subscripts do
  **not** promote a parameter name to an argument label (`subscript(index: Int)` is called
  `self[index]`, where `func f(index:)` is called `f(index:)`), and an extension of a nested
  type now shares that type's context — `extension Row.ScopesView` yielded `ScopesView` while
  `struct ScopesView` nested in `Row` yielded `Row.ScopesView`, so the two halves of GRDB's
  type never met. Of the 41 findings, 25 were resolved outright by label comparison and 16
  became notes.

  Corpus totals across both parts: **174 errors / 279 warnings → 65 errors / 14 warnings**.

  **Correction (2026-08-20):** the paragraph below said Pass 2 "has no base-case data". Precisely:
  `baseCaseUSRs` was passed empty and that path was dead, but `scanForBaseCases` supplied base
  cases by scanning body *text* for the literal `"guard "`. Cycles had weak data, not none. The
  claim held only for single-node components, which that scan skipped outright — which is why the
  single-node experiment reported 207 sites. See the 2026-08-20 entry for the replacement.

  **Recorded, not fixed:** routing these rules through the index pass was tried and reverted.
  Pass 2 skipped single-node components (`where component.count >= 2`) so it never looked at
  self-calls at all, and `RecursionAuditor` passes it `baseCaseUSRs: []` — with no base-case
  data it reported 207 corpus sites, bounded and unbounded alike. That same empty set means
  `mutual-cycle` over-reports today. Wiring per-symbol base cases into Pass 2 is the
  prerequisite for adjudicating the 276 notes.

### Fixed

- **`recursion.computed-property-self` resolves references instead of matching names: 89 corpus
  findings became 3, and all 3 are real.** Walking the AST is not automatically semantic.
  SwiftSyntax knows `return sql` is a `DeclReferenceExprSyntax` named `sql`; it cannot know
  whether that resolves to the enclosing property or to a local declared two lines earlier. The
  rule was name matching with a tree walk in front of it.

  Scope was measured before the fix was designed, and the first estimate was wrong: the proposal
  said "20 findings, all false" from reading nine repositories by hand; classifying every site
  across all 22 gave **89**, in four categories rather than two. Three distinct defects, only one
  of which was the scope stack the proposal named:

  - **Key path components** (35 sites) — the visitor fired on the `declName` inside a
    `KeyPathPropertyComponentSyntax`, so `\.retryCount` in `var retryCount` matched itself. This
    was the largest category and was absent from the design; §12's adversarial review had
    predicted exactly such a third symptom.
  - **Shadow tracking, incomplete and mis-scoped** (30 sites) — only `ValueBindingPatternSyntax`
    and `SwitchCaseSyntax` were tracked, so a plain `let sql = …` was never seen at all; and for
    `if let x` the binding sits in the *condition*, making the body a sibling node where the
    depth counter read zero throughout. Replaced by `LexicalScope`, a push/pop stack over blocks,
    closures, and case bodies, declaring names in `visitPost` so lexical *ordering* falls out of
    the traversal — a local declared after a reference does not shadow it.
  - **A same-named method** (12 sites) — `var asISO8601 { asISO8601() }` matched the callee.
    Swift permits the property/method pair only when the method is parameterized so its full name
    differs (`asISO8601(timeZone:)`), so the rule keys on the base name.

  Every other recursion rule is byte-identical across the corpus, which is the evidence the
  change stayed inside the two call sites it touched. The 3 survivors are genuine: three copies
  of one idiom in swift-nio's test utilities whose `else` branch really does contain
  `let isFulfilled = self.isFulfilled`. Design:
  `project-companion/plans/proposals/RecursionNeedsScopeTracking.md`.

  **Also a false negative, fixed in passing.** The old walker skipped *every* child of a member
  access to avoid matching the member name, and skipped the base with it — so
  `var name: String { name.uppercased() }`, unconditional infinite recursion, was never reported.

  Subscript overload matching (`subscript-self`, 31 corpus sites) is untouched and remains open.

### Changed

- **`security.command-injection` now detects injection, and is re-enabled.** It was worded for
  injection — "validate and sanitize dynamic arguments", CWE-78 — and its mechanism was
  `callee == "Process"`: it flagged every construction and never inspected an argument. It had
  been disabled in `.quality-gate.yml` on reasoning that was sound for the name and wrong for
  the mechanism, and that also removed the only signal pointing at every direct spawn in the
  tree — nine were unbounded, and one cost 46 minutes to a hang.

  The split that comment asked for is now complete. Containment shipped earlier as
  `bounded-io.process-construction`; this is the injection half. The rule fires only when a
  **shell** is invoked with a `-c`-family flag **and** the command string is not a literal. All
  three conditions are required because each alone is a false positive: shells legitimately run
  literal scripts, `-c` is also `git -c user.name=…` and `swift build -c release` — both present
  here and both pinned by tests — and interpolating into an `argv` element is ordinary, since a
  `Process` given an arguments array invokes no interpreter at all. Flagging that last case is
  the noise that gets a security rule switched off in the first place.

  Deliberately no taint tracking: whether an interpolated value is attacker-controlled is not
  decidable in one file, and a single-file visitor that pretends otherwise reports confident
  nonsense. Interpolating any value into a shell command is the finding; a safe one is
  acknowledged with `// SECURITY:`, not silently permitted. Zero findings in this repository,
  which runs no shell. Design: `project-companion/plans/proposals/CommandInjectionEarnsItsName.md`.

  Three existing tests encoded the replaced behaviour and were rewritten rather than deleted:
  two asserted that a bare `Process()` is an injection finding (now pinning that it is *not*,
  so the conflation cannot return), and one hardcoded "10 stale rules" against a date that only
  worked while every rule shared one review date — reviewing a single rule broke a test that was
  never about the number 10. It now derives both the horizon and the expectation.

### Added

- **`boundedIO.kernelPath` — a repository names its own bounded-subprocess kernel.** `bounded-io`
  permitted the unbounded primitives in exactly one hardcoded path,
  `Sources/QualityGateCore/ProcessRunner.swift`, which names *this* package's own type. A foreign
  repository has no `QualityGateCore`, so every one of its spawn sites was outside the kernel by
  construction, the emitted fix named a symbol it could not import, and — the part that made the
  rule unusable — **writing the correct fix did not clear it**: a project that built a real
  bounded kernel at its own path got that kernel flagged like any other file. The only reachable
  green state was an `// Unbounded:` marker on the kernel's own `Process()`, which inverts what
  that marker means.

  Found by running `bounded-io` against LetterApp, where it reported 8 errors across 3
  files. Six were real and are worth recording as the argument for keeping the rule strict once
  it is configurable: a helper wrote its entire stdin payload before reading a byte of stdout
  (1 MB through `/bin/cat` deadlocks permanently — reproduced, `SIGKILL`ed at 25s, 11ms after the
  fix), and neither helper had any timeout, one of them shelling out to a CLI LLM.

  The default preserves today's constant, so this repository's verdicts are byte-identical and a
  test pins that. Declaring no kernel remains a finding rather than an exemption — a repository
  with nine unbounded spawns and no kernel is the one that most needs telling. One path, not a
  list: the trust argument rests on the kernel being small enough to read in one sitting.

### Fixed

- **Ten more checkers audit the repository rather than a hardcoded `Sources/`.** `safety` was
  not alone: `concurrency`, `recursion`, `pointer-escape`, `fp-safety`, `memory-lifecycle`,
  `accessibility`, `hig-auditor`, `mcp-readiness`, `context` and `complexity` each appended the
  literal `Sources` to the resolved root, by copy-paste. Every one now walks the root through
  `SourceWalker` and states its coverage. Several carried a second defect behind the first:
  `concurrency`, `recursion`, `pointer-escape`, `fp-safety` and `memory-lifecycle` never
  consulted `excludePatterns` at all, so paths the configuration excluded were audited anyway.

  Three findings the mechanical description would have missed:

  - **Four checkers computed status as `allDiagnostics.isEmpty`**, so adding a coverage note
    would have turned every run red. They now test for a non-note diagnostic — the same trap
    that once silently downgraded six real `process-safety` findings when its coverage note
    was added.
  - **`mcp-readiness` was double-counting.** It walked `Sources/` *and* each
    `mcpReadiness.additionalPaths` entry, and those resolve under the project root, so a file
    covered by both was audited twice and counted twice in `mcpFileCount`. One root walk ends
    it; `additionalPaths` is subsumed rather than ignored, and still loads.
  - **`complexity` derived module names from the `Sources/`-relative path**, so the first path
    component *was* the module. Widening moved the module one component along, and without the
    corresponding fix every record in the corpus would have reported its module as `"Sources"`.

  `memory-lifecycle`'s `Tests/` skip, `context`'s `isTestFile` skip and `fp-safety`'s
  `skipTestFiles` flag all survive the widening, now stated as judgements rather than left to
  look like the defect. `fp-safety`'s is the clearest: it skips test code because
  `test-quality` covers it as `exact-double-equality` — same detector, different reach.

  `legibility` was **not** widened. It already walked the root and filtered `/Sources/`, and
  that filter measures the *public API surface* and whether the modules publishing it carry an
  orientation doc. A test target's `public` symbols are not API anyone imports, so widening it
  would report every test module as undocumented and make the metric mean less. The filter is
  now documented as deliberate, because an unexplained filter is indistinguishable from the
  bug and the next reader would have "fixed" it.

### Changed

- **`complexity` telemetry covers a larger file set from this commit on.** Its records now
  include `Tests/`, `Plugins/` and the package manifest, where before they covered library
  code alone, and module names resolve past the container directory so `Tests/FooTests/X.swift`
  reports `FooTests` rather than `Tests`. Any trend line crossing this commit **steps rather
  than drifts, and the step is a scope change, not a regression** — recorded here because a
  metric that moves for a reason nobody wrote down is indistinguishable from one that moved
  because the code got worse, and this project's own pulse would have read it that way.

- **`safety` audits the whole repository, not a hardcoded `Sources/`.** The checker
  appended the literal `Sources` to the resolved project root, so a force unwrap in
  `Plugins/`, in `Tests/`, or at the package root passed a gate that forbids force
  unwraps unconditionally. This is the same narrow-scope defect that let six deadlocks
  sit under `process-safety` for months, and the fix is the same one: the walk comes from
  `SourceWalker`, which is what makes pointing at the root safe — it already refuses
  build output, Xcode containers and git-ignored trees. The private enumerator that used
  to live in `auditDirectory` is gone with it; it honoured `excludePatterns` but not the
  git-ignore rule, the default skip list, or `.xcodeproj` containers, so the checker had
  two different answers to "which files are ours" depending on which code path asked.

  The widened walk found **74 real findings** in this repository — 42 force unwraps, 12
  C-printf format calls and 20 newline-literal splits, including one in the SwiftPM
  plugin where a CRLF build log would make `suffix(20)` print the entire log instead of
  its last 20 lines. All are fixed in this commit, none suppressed. `safety` now also
  emits a `safety.coverage` note stating how many files it read, because a checker that
  examined nothing must not print what a checker that found nothing prints.

- **`SourceWalker` no longer descends into a nested package.** A directory carrying its
  own `Package.swift` is a *different* package — its own manifest, targets and rules,
  neither built nor released by the one being audited — so reporting this project's house
  rules against it is the same incoherence the git-ignore rule exists to prevent,
  arriving by a route `.gitignore` cannot describe: a checked-in prototype is tracked,
  not ignored. It generalises without a list to maintain, and the count is reported in
  `WalkResult.exclusionClause` alongside the other exclusions rather than being silent.
  Two such packages exist here: the `docref` prototype kept as the evidence behind a
  written proposal, and the cross-module test fixture. The root's own manifest cannot
  skip the root — the enumerator never yields the root itself, and a test pins it.

- **A timed-out child's descendants now die with it.** The deadline (shipped `1e9f643`)
  bounded the gate's *wait* but leaked the process *tree*: `Process.terminate()` on a
  child that had already exited is a no-op, so a grandchild holding the pipe survived —
  observed in the wild as a `swift-test` orphan alive after 6h55m. `Process` already
  spawns every child as leader of a fresh process group, and a group outlives its
  leader, so the fix is deadline-side only: `kill(-child, SIGTERM)`, the existing grace,
  then `kill(-child, SIGKILL)` as the guarantee. Two probes first *refuted* the planned
  fixes — the naive red test passed (Foundation already group-signals a live child), and
  the proposed `posix_spawn` rewrite would have re-created what Foundation provides. The
  handoff's swift-subprocess migration is therefore **not needed for this bug** — its
  teardown is also just a group signal — and the wrong plan is kept, struck through, in
  `project-companion/plans/proposals/SubprocessDescendantReaping.md`. A descendant that re-groups
  itself (`setsid`) still escapes; that limitation is shared by every mechanism
  considered and is recorded as out of scope.

### Performance

- **A warm gate run is 2.1 seconds.** Down from 15.9s measured the same day on the same
  scope (`--check all --exclude test --exclude disk-clean`), via three independent fixes,
  each measured separately (`project-companion/plans/proposals/SharedFileDigestMap.md`):

  1. **The file-digest map is shared across checkers** (−7.4s). ~41 cache-participating
     checkers each hashed the same ~660 files to compute their fingerprints — roughly
     27,000 SHA-256 reads per warm run whose results were identical across checkers. A
     per-run `FileDigestCache` (path → digest, `Mutex`-backed, hashing outside the lock)
     collapses that to one hash per file. Fingerprints are byte-identical with and without
     it; the cache changes cost, never the key.

  2. **`doc-generated` no longer misses on every run** (defect, not tuning). Its salt
     encoded the config slice with a plain `JSONEncoder` — no `.sortedKeys` — and
     `JSONEncoder` buffers keyed containers in a `Dictionary`, so key order follows
     per-process seeded hashing and the same configuration encoded to different bytes in
     every process. The fix is `CheckerFingerprint.canonicalSalt`, which the two
     previously-correct copies (`SourceCacheInputs`, `DocCodeAuditor`) now share too.

  3. **The telemetry sidecars stopped re-scanning the tree on cache-hit runs** (−5.8s).
     `TelemetryEmission` ran `ComplexityAnalyzer.scanProject` (~1.5s) and
     `LegibilityAnalyzer.orientationReport` (~4.3s) after *every* run, serially, even when
     the corresponding checkers were cache hits — the cost was outside `check()`, so no
     result cache could see it. Both artifacts are now cached in `ResultCache` under the
     same fingerprint contract (`loadArtifact`/`storeArtifact`), keyed by the owning
     checker's own declared input set; the orientation report is re-stamped with the
     current run's timestamp on a hit because the analysis is a pure function of its
     inputs and the stamp is not.

  A fourth change — memoizing the per-checker source walks in `SourceCacheInputs` —
  measured **zero improvement** and is kept only because it is small, tested, and makes
  the walk's snapshot-per-run semantics explicit rather than incidental. Recorded here so
  nobody re-proposes it as a speedup.

### Added

- **`--profile code` — run the checkers that judge code, and nothing else.** Built to make
  surveying unfamiliar Swift repositories one command rather than eleven hand-assembled
  exclusions.

  The exclusions were not merely tedious. Forgetting `--exclude consistency` scores a
  stranger's repository against *our* institutional pulse, and forgetting `--exclude status`
  measures it against our Master Plan — both produce findings rather than errors, so nothing
  announces the mistake.

  **`--profile` implies `--foreign`.** A profile run analyses read-only and redirects every
  write to the overlay; `--resident` alongside it is refused as contradictory rather than
  resolved by precedence, because whichever way precedence fell it would be silent. Selection
  and write-behaviour are different axes and coupling them is deliberate: the failure mode of
  forgetting `--foreign` is writing into someone else's checkout.

  `--check` and `--exclude` compose on top, so `--profile code --check legibility` runs the
  code profile plus legibility — the classification decides the default, not what is reachable.

  Measured against `kylehughes/Coalesced`: 26 of 43 checkers, same 8 errors as the hand-built
  command, one fewer warning (the "No CHANGELOG" finding, correctly dropped as a convention
  judgment about someone else's repository), and nothing written anywhere.

### Changed

- **A checker is now a pure function of (root, configuration).** `Configuration` gains
  `projectRoot` — runtime state set by the CLI from `RunEnvironment`, deliberately
  excluded from `CodingKeys` so it never reaches a `.quality-gate.yml` or perturbs a
  cache salt — and `resolvedProjectRoot`, whose lazy cwd fallback preserves exact prior
  behavior for every caller that never sets it. ~96 reads of
  `FileManager.default.currentDirectoryPath` across 55 files now flow through the
  configuration; the eight that remain each mean "where the user invoked this" and are
  enumerated with reasons in `project-companion/plans/proposals/CheckerRootThreading.md`.

  The same pass closed the spawn half: `swift build`, `swift test`, `xcodebuild`, and
  plugin subprocesses now run with `currentDirectory:` set to the resolved root instead
  of inheriting the process cwd — previously the existence check and the subprocess
  could silently examine different trees whenever the root diverged from cwd. Toolchain
  probes and spawns that pass their target explicitly (`--package-path`) are exempt by
  classification, not omission. Both halves are pinned end-to-end:
  `ProjectRootEndToEndTests` (read) and `BuildCheckerRootTests` (spawn) drive checkers
  at a fixture root while the process cwd is the gate's own checkout.

- **`QualityChecker` gains `kind` and `effect`, with no default implementations.** ⚠️
  Source-breaking for external conformers, exactly as `summary` and `category` were in 3.0.0.
  Released as a minor version because the external conformer set is empty — recorded here so a
  future reader does not mistake it for an oversight.

  A default would defeat the point. The runner holds checkers as `any QualityChecker`, so a
  witness supplied only by an extension dispatches statically and would classify every checker
  whose author never considered the question — silently, and plausibly.

  ``CheckerKind`` answers whose standard is being applied: `code`, `documentation`,
  `convention`, `institutional`. It is deliberately not ``CheckerCategory``, which groups the
  README for readability and does not carve at this joint — `consistency` and `status` are
  `specialty` there, and `institutional` here.

  ``CheckerEffect`` answers what a checker leaves behind: `readOnly`, `writesOutsideTree`,
  `writesTree`. Three cases rather than a Bool because the distinction is real and was got
  wrong once: `memory-builder` was assumed to have written into a surveyed clone and had in
  fact written to `~/.claude/projects/…`. Compilation output is explicitly *not* a write —
  treating `.build/` as mutation would make the property vacuous.

  Profiles derive from both. Membership cannot drift from the registry, because there is no
  second list to keep in sync: a new checker does not compile until it is classified.

- **`logging`, `idiom`, `legibility`, `swift-version`, `hig-auditor` and `context` are
  `convention`, not `code`.** They judge how code *reads*, or apply a standard someone else
  did not sign up to — `os.Logger` over `print` is a house rule, HIG conformance is Apple's
  taste, and `context`'s consent-and-surveillance findings are a judgment about a stranger's
  product decisions rather than a defect report. All remain reachable with `--check`.

  `test-quality` stays `code`, deliberately. The case against it was its false positives, and
  all eight in the Coalesced run came from `missing-assertion` — a rule with its own proposal
  to fix. Excluding the checker would treat the symptom and hide the evidence that produced the
  fix; the checkers most worth surveying are the ones we trust least.

### Fixed

- **`consistency` no longer counts notes as violations.** ⚠️ **This changes every project's
  score.**

  Checker-level failure was being used as a proxy for diagnostic-level violation: when a
  checker failed, every diagnostic it emitted was counted against its rule, notes included.
  `doc-code.coverage` — severity `note` in all 12,844 recorded occurrences, and emitted
  precisely when the checker *succeeds* — accumulated a violation cluster of 1,903 that no
  repository could drive to zero, because emitting it is the success path.

  Counting now filters on `Diagnostic.isViolation` (`severity >= .warning`), which ships in
  `quality-gate-types` 1.4.0 so the gate and the Institutional Judgment System cannot disagree
  about what a violation is. Applied at three sites:
  `PolicyDiscoveryAuditor.extractFailedRuleIds`, `.buildCheckerLookup`, and
  `PulseRefiner.detectClusters`.

  Severity decides, never the rule's name. `doc-generated.region-missing-line` reads
  note-shaped and is `error` in all 639 recorded occurrences; its cluster is unchanged. Expect
  pure-note clusters (`doc-code.coverage` at 1,903, `doc-comment-code.coverage` at 9,408) to
  vanish and error-backed ones (`exact-double-equality` at 2,149) not to move.

  **Existing corpus clusters remain wrong until a pulse regenerates** — that is a corpus
  operation, not a code one, and is deliberately not done here. Whether historical pulses get
  rewritten or annotated is still open: rewriting erases the record of the bug, annotating
  keeps a pulse whose numbers no longer reproduce.

- **`gpu-safety` rule 3 no longer fires on files with no Metal in them.**

  `waitUntilCompleted()` is not a Metal spelling. `MCP.Server`, `Process`-style wrappers and
  hand-written actors all name their blocking shutdown wait exactly that, and rule 3 matched the
  bare method name — so it reported a server's run loop as silent GPU memory corruption in a
  package with no Metal anywhere in it. An error a reader cannot act on, in a rule whose entire
  value is that its errors are real.

  The rule is now gated on `hasMetalContext(_:)`, computed once per file. A file that never
  names Metal cannot hold an `MTLCommandBuffer`, so `import Metal` / `MetalKit` /
  `MetalPerformanceShaders` and any `MTL` type are a sound gate. `commandBuffer` and
  `CommandBuffer` are admitted alongside them because the buffer is often reached through a
  helper that carries the import rather than the file that uses it — without those, this false
  positive would have been traded for a false *negative* on real dispatch code, which is the
  worse trade for a rule that emits errors.

  Two limitations, stated because the fix is a heuristic rather than type resolution. It is a
  raw substring scan, not a syntactic one, so `MTL` inside a comment or string literal turns the
  rule back on — the right direction for a safety rule, but the false positive is reachable
  again in a file that merely mentions Metal. And it is file-scoped: a large file with genuine
  Metal code elsewhere plus an unrelated `waitUntilCompleted()` still fires. Both need the
  receiver's type, which this auditor does not resolve.

  Of the two new tests, only `silentWithoutMetalContext` is red before the change — that one is
  the bug. `firesOnMetalImportWithOpaqueReceiver` passed already; it is a ratchet against
  someone later "tightening" the gate into receiver-name matching, which would miss every buffer
  not literally named `commandBuffer`. The existing six needed no edits: their fixtures already
  say `commandBuffer` or `MTLSize`, so they keep their context.

- **The auditor's own findings are no longer counted as violations.**

  A `consistency-finding.*` diagnostic reports *on* violations; it is not a violation of
  anything in the code — the coverage-note category error one level up, made about the auditor
  rather than about a checker.

  It was structurally invisible until the change below: `consistency` reports `passed` or
  `warning` and **never** `failed`, so the old status filter dropped it every time. Counting
  warnings from passing checkers swept it in, and a pulse regeneration surfaced it —
  `consistency-finding.clusterMatch` at **322 occurrences**.

  It never self-corrects. In a normal run the audit happens before its own result is appended,
  so it cannot see itself and produces no finding — but the telemetry written afterwards
  carries the warning, so every run feeds the cluster and nothing drives it down. In the
  isolation path (`--check consistency`), which audits persisted telemetry rather than the
  current run, the loop closes properly: it matches its own earlier finding.

  Excluded at both counting sites. A companion test pins `docc` still clustering, so excluding
  the auditor cannot drift into excluding passing checkers and undo the change below.

- **A violation counts wherever it was reported.** ⚠️ **This moves scores in the opposite
  direction from the note fix above — it widens what counts.**

  Counting required `status == .failed` **and** `isViolation`. Those are two different tests,
  and the status one was wrong: a checker can pass while emitting warnings — `doc-lint` does —
  and the filter dropped those warnings along with the whole checker. Score impact therefore
  depended on whether a checker chose to *fail* or merely *warn*, a decision each checker makes
  for its own reasons and unrelated to how serious the finding is. A rule could be violated
  every run for weeks and never score.

  Severity is now the only test, at both sites. `extractFailedRuleIds` is renamed
  `extractViolatedRuleIds`, because failure is no longer what it asks.

  Checker-level attribution still asks about failure: anomaly matching is about *checkers*, and
  a checker that passed did not fail whatever it reported on the way. That filter stays.

  Resolved 2026-08-15 — §15's first open question in
  `ConsistencySeverityAndProvenance.md`, deliberately decided separately from the note fix so
  the two opposite-direction score movements are attributable.

  **Regenerate the pulse after deploying this.** Cluster construction now counts warnings in
  passing checkers, so existing clusters understate.

- **`consistency` now audits the run it is printed inside of.**

  It read the newest telemetry on disk, and the current run's telemetry is written *after*
  every checker completes — so "newest" was always the run before. A clean run reported the
  previous run's findings, which meant a project on a zero-warning policy could not reach zero
  on the run after any failure. The only workaround was to run the gate twice and believe the
  second answer.

  Reproduced here on 2026-08-15 across three consecutive runs: run 1 failed `doc-generated` and
  `test-quality`; run 2 was clean but warned `missing-assertion` ×49 and `doc-generated.coverage`
  ×21 — one cluster per checker that had failed the run before; run 3, on an identical tree, was
  clean.

  `consistency` is no longer a checker in the sweep. It runs as a post-run stage over the run's
  in-memory results, after the sweep and before telemetry emission — an ordering that matters,
  since emission reads the consistency result to embed the score. `--check consistency` still
  selects it.

  In isolation there is no current run to audit, so it falls back to the newest persisted
  record and **names** it (`Auditing previous run <timestamp> — no current run in scope`)
  rather than auditing an empty result set and reporting a vacuous 1.00. Every result now
  states which run it describes.

  Architectural consequence, recorded in the master plan (now `project-companion/master_plan.md`): **a checker that audits a
  run must run after it.** `QualityChecker.check(configuration:)` stays results-free; a checker
  needing the run's results becomes a post-run stage rather than reaching for persisted state.

### Changed

- `quality-gate-types` requirement moves to `from: "1.4.0"`.

## [3.0.0] — 2026-08-12

**The project's claims about itself are now checked.** Documentation must compile, run, and match
the figures it publishes. Derived prose — module rosters, the error registry, changelog links, the
checker reference — must match the tree or the gate fails. A suppression must say why. A released
version must be resolvable by whoever reads about it. None of that was true in 2.x, and none of it
required a new claim to become true: every rule below was measured against this repository, and
most of them found something on their first run.

### Breaking

- **`QualityChecker` gains `summary` and `category`, with no default implementations.** An
  external conformer will not compile until it adds both. This is deliberate: an extension-only
  default dispatches statically through `any QualityChecker` and would hand an empty description
  to every checker that forgot one, disarming the requirement exactly where it matters. The
  README's description column — the column a reader actually uses — existed nowhere in source,
  which is how four checkers shipped without a row and seven had by the time it was fixed. The
  sentence now lives beside the `id` it describes, so forgetting it is a compile error rather
  than a documentation error. 61 sites were updated, including examples inside doc comments,
  which this package's own `doc-comment-code` refused to let pass until they matched.

### Added

- **`doc-generated` (new checker) — derived content committed as prose must still match what it
  was derived from.** Ten regions across three files: six checker-reference tables in `README.md`,
  the module list and status roster in `master_plan.md` (membership derived from `Package.swift`;
  tick-boxes remain `status`'s and no generator ever flips one), the error registry derived from
  `QualityGateError`'s cases and their `///` abstracts, and `CHANGELOG.md`'s link definitions.
  `--fix` regenerates a stale region, changing only the bytes between the delimiters — it locates
  the body as a character range rather than splitting and rejoining the file, which would rewrite
  every line ending in a CRLF document while repairing three rows. On arrival it reported 65
  findings against this repository, including seven modules absent from the architecture table, a
  registry that had never listed `writeGuardViolation`, and four changelog link definitions that
  had never been written at all.
- **`quality-gate release` — the release-scoped observer.** The housekeeping obligations are
  release-scoped and every enforcement mechanism was commit-scoped, so nothing ran at the moment
  they came due. It checks that the places stating a version agree, that `[Unreleased]` has been
  emptied, and that the plan was reconciled — the temporal question, which is illegitimate at
  commit time and legitimate here because a release *is* the calendar event. Its first run found
  a master plan last updated 2026-06-04, before 2.0.2 shipped.
- **The release-tag invariant, split into the three questions it was conflating.** Parity (is the
  documented version tagged), identity (does that tag contain the entry it claims), reachability
  (is the tag actually going to the remote). Parity is advisory at commit time — the old rule
  could only be satisfied by inverting the project's own gate-then-commit order — and blocking at
  a push boundary. **No repository needs to change a hook:** git already hands `pre-push` its ref
  list on stdin and the installed template already passes it through, so the check arrives with a
  binary upgrade rather than a rollout. It found `v2.0.1` and `v2.0.2` present locally and absent
  from the remote, with the CHANGELOG advertising 2.0.2 as current.
- **`stochastic.exempt-no-justification`** — `// stochastic:exempt` must state why. A bare marker
  still suppresses, so no passing gate starts failing, but it is reported. Two defects had hidden
  behind bare markers in one release, each costing a misdiagnosis: a configured `seed` rendered
  inert on the GPU path, and a robust optimiser redrawing 92 of 100 scenarios per call, so two
  runs of the same optimisation solved different problems.
- **`memory-index` region for `MemoryBuilder`.** The index used a per-line marker, so a generated
  line that lost its tag became immortal — nothing could tell it from a hand-written one. The live
  index carried five duplicated pairs, one saying 72 targets and another 116, both loaded at every
  session start. A region expresses deletion; a line suffix cannot.

### Fixed

- **`a11y.swiftui.standard-shortcut-override` no longer flags the canonical form it asks for.** A
  reserved key bound inside the standard `CommandGroup` placement that owns it is the system
  behaviour, not a repurposing — and the rule's literal suggested fix was a functional regression,
  since `CommandGroup(replacing:)` does not confer its placement's shortcut on a custom `Button`.
- **`a11y.swiftui.tap-gesture-missing-button-trait` accepts `.accessibilityAction`** and no longer
  flags multi-tap gestures. On a container, `.isButton` makes VoiceOver announce a whole scrollable
  map as one button, which is worse than the state being reported.
- **`doc-code` finds C modulemaps under `Source/` and `src/`.** `Sources` was hardcoded, so a real
  dependency using the singular spelling was invisible and every fence importing it stopped at a
  barrier — 15 errors behind 7 barriers in one project, with the diagnostic correctly saying the
  count meant nothing while the cause was a directory that was never looked in.
- **`doc-lint` no longer reports a dependency's build-graph noise as a project warning.** A
  location-less diagnostic whose every absolute path lies under `.build/` is demoted to a note.
  `build` had always dropped these lines; the two checkers now disagree by decision rather than by
  accident of two regexes.
- **`doc-lint` examined 1 target out of 116 and reported the result as the project's
  documentation verdict.** It asked DocC about the first target of the first `.library` product —
  or, here, whatever `docTarget` named — and the other 115 were never handed to DocC at all. That
  is not degraded coverage, it is absent coverage reported as a pass. It now enumerates every
  target owning a `.docc` catalogue and passes each in one invocation (`--target` is repeatable),
  going from 1 to 31 on this package and exposing 19 real defects: 15 cross-module symbol
  references that DocC cannot resolve, three nested code spans it was reading as symbol links,
  and a parameter documented by its external label instead of its internal name. All fixed.
- **`doc-lint` now asserts its own coverage.** Examining zero targets is an error, and every run
  reports what it looked at. A checker that examined nothing and a checker that found nothing
  wrong must not print the same thing — `doc-generated` had this property from the start and
  `doc-code` was written without it.
- **DocC diagnostics were reported against the wrong file and line.** Swift 6.4's DocC puts the
  message and its location on separate lines (`--> ../Path.swift:103:54-103:54`), matching neither
  supported pattern, so every location was dropped — measured on one run, *zero* diagnostics used
  the inline format. The recovery then paired diagnostics to candidate signatures **positionally**,
  the i-th warning taking the i-th signature found, from two orderings nothing aligns. With one
  matching parameter in a package it landed by luck; with eight, every guess missed and sent three
  investigations to files whose documentation was correct. The continuation format is now parsed,
  and ambiguity yields *no* location rather than a confident wrong one.
- **`Sources/` was hardcoded in three places that scan the project under test.** A package laid
  out with `Source/` or `src/` would have had zero articles discovered and passed green. Now one
  `SourceLayout` type is consulted everywhere, matching the dependency-side fix.

- **A region matching its generator's output in the wrong order reported nothing while failing.**
  `missing` and `unexpected` are multiset comparisons, so a permutation emptied both while the
  bodies differed — a byte-mismatched region with a green verdict. Found by `checker-table`, the
  first generator whose natural order differs from one a person arranged.


### Earlier in this release

Entries written as the work landed, before 3.0.0 had a heading to sit under. They are the same
release and are kept in the order they were recorded.

- **New checker `doc-comment-code`: the examples in `///` must compile too.** `doc-code` compiles the `.docc` catalogue; this compiles the doc comments the catalogue was copied *from*. The distinction is not theoretical. Commit `65471d7` repaired 26 articles in this package and found real API drift doing it — `Configuration.default` gone, `limitToFiles` retyped, `{ … }` placeholders that never parsed — and it touched **no doc comment**. `ImplementingCheckers.md` now shows a `MyChecker` that declares its helper, imports `QualityGateCore` and returns a real `CheckResult`, *because `doc-code` forced it to*; the `///` on `QualityChecker` itself still carries the abbreviated version, and Quick Help still serves it. **`doc-code` repaired the copy and could not see the original.** Against this repository the new checker finds **43 doc fences in 26 files — 20 Swift, 23 not (18 yaml, 2 json, 1 bash, 2 untagged), 0 exempt — of which 16 fail, with five root causes.** Ten of the sixteen are one `## Usage` template copied into ten auditors, and the obvious repair fails too: the block never says `import QualityGateCore`, so a reader who copies it out of Quick Help cannot build it. Four decisions are load-bearing. **(1) The compilation unit is one fence**, not the doc comment and not the file — `HIGAuditor.swift` carries one `///` run holding two unrelated fences, a usage example and a fragment of the *reader's* SwiftUI code, so concatenating them would import `doc-code`'s collision rule into a place where its premise is false. Nobody pastes a Quick Help panel. No collision detection runs. **(2) The preamble is `Foundation` plus the owning module and nothing widens it** — not the dependency closure, not `docCode.extraImports`. Injecting `QualityGateCore` would have turned ten failures into ten passes while the examples stayed uncopyable, and it could not have fixed the four `QualityGateTestKit` fences at any depth, because `SafetyAuditor` is not in that target's closure and must not be. A preamble generous enough to make the corpus green certifies documentation the reader cannot use. **(3) Extraction is SwiftSyntax trivia, never a line regex.** A regex reports 21 Swift doc fences here; the strict count is 20, and the difference is an inline code span in `ArticleAssembler.swift:66` — in the sentence explaining why the illustrative marker is an HTML comment. A regex extractor would report the rest of that doc comment as broken, in the file that documents the rule. **(4) Untagged and foreign-tagged fences are never guessed at**, and are counted in the coverage line, because a gate that under-reports its own coverage is indistinguishable from one that passes. `<!-- docs:illustrative -->` carries over unchanged, `/// `-prefixed — verified this session by rendering a doc comment containing it through `swift package generate-documentation`: the marker leaves no trace in the rendered page, the prose either side and the syntax-highlighted code listing all survive, and the raw string appears only in the symbol graph, which is source rather than output. Shipped **opt-in** (`--check doc-comment-code`; `--full` does not enable it), **error** severity with no knob that downgrades it, `isParallelSafe = true`, `.hermetic`, no `--fix` and specifically never an auto-inserted exemption. It lives in `Sources/DocCodeAuditor` — no 117th SPM target, since `Toolchain`, `ManifestLanguageMode`, `headerSearchPaths`, `generatedModuleMaps` and `ArticleAuditor.reduce` are all reused — but takes **its own checker id**, because a shared one would turn the freshly-green `doc-code` red on the day this landed, and a gate that is red on arrival gets skipped. The documentation itself is deliberately *not* repaired here: the rule and its remediation are separate commits so the 16 findings are visible before they are answered.

- **`doc-code` reported PASSED for a catalogue in which it had typechecked nothing.** Every module in this package transitively depends on SwiftSyntax, so the assembled article's `import <Module>` failed with `<unknown>:0: error: missing required module '_SwiftSyntaxCShims'` and the compiler stopped before typechecking. Two bugs then made that invisible. **(1) The barrier test was a single string prefix.** It matched `no such module` only; the compiler has at least four ways to say it could not proceed, and the one this package produces was not it. **(2) An error with no article location was discarded.** `<unknown>:0:` has two colon-fields, `lineNumber(inHead:)` returned `nil`, and the parse loop `continue`d. Together they yielded `(errors: [], barrier: nil)` — a verdict indistinguishable from a clean article — while the coverage note still claimed "13 fences checked". This is precisely the failure `barrier` was introduced to prevent; the mechanism was right and the trigger was too narrow. **The fix is structural, not another list of phrasings**: an error the compiler could not attach to a line of the assembled program is, by construction, not a statement about a line of the article, so it is now recorded as a barrier and can never be silent. A list would need extending every time the compiler learns a new wording, and the cost of a missing entry is silence. The located `no such module` check is kept, because that diagnostic *does* name the import line and would otherwise send a reader to fix a line whose real problem is the build. The reduction moved out of `typecheck` into a pure `reduce(output:)` so it is testable without a toolchain — which is how the defect was isolated in the first place.
- **`doc-code` now resolves the C modulemaps its imports need.** `DocCodeAuditOptions.headerSearchPaths` was declared, threaded into `swiftc` as `-Xcc -I<path>`, and populated by nobody: the seam was built and never connected. It is now derived by walking `.build/checkouts/<package>/Sources/<target>/` for `module.modulemap`, in **both** shapes SwiftPM uses — under `include/` for a C target with a hand-written map (the swift-syntax shims), and beside the sources for a system-library target (`CSQLite`, which requiring `include/` missed). Modulemaps SwiftPM *generates* need a different flag, since they name their umbrella header by absolute path and live nowhere near it, so `moduleMapFiles` was added for `-Xcc -fmodule-map-file=`, collected from both the Swift Build layout (`.build/out/Intermediates.noindex/GeneratedModuleMaps/`) and the classic llbuild one (`.build/debug/<Target>.build/module.modulemap`) — which layout is on disk is a property of the SwiftPM version, not of the project. **Deliberately not read from the build manifest**, which is where these flags authoritatively live: under the Swift Build engine `.build/debug` is a symlink to `.build/out/Products/Debug`, there is no `.build/debug.yaml`, and the only llbuild manifest left is under `.build/index-build/` — an artifact of whether an index build happened to run. `docCode.headerSearchPaths` is additive for vendored C dependencies; it cannot narrow the search, because a knob that turns a red gate green is a suppression by another name.
- **`doc-code` passes the manifest's tools-version as `-package-description-version`.** `PackageDescription`'s API is gated on the `_PackageDescription` availability domain, which is empty unless that flag sets it, so every documented `Package.swift` excerpt failed with `'package(url:branch:)' is unavailable` — a fact about how the manifest API is versioned, not a defect in the documentation. `Toolchain.flags()` also offers `lib/swift/pm/ManifestAPI`, since `PackageDescription` ships beside the toolchain and is on no target's module search path. Both exist for the reason the swift-testing framework and plugin paths already do: without them the natural response is to mark the block illustrative, and the gate manufactures its own exemption for a construct it simply could not compile.
- **The documentation the fixed checker exposed.** Turning the barrier on surfaced 80 findings from parse and collision analysis alone, then 14 genuine typecheck errors behind them, across 26 articles. Repaired rather than exempted: duplicate file-scope bindings renamed from their enclosing heading; `{ ... }` and `{ … }` placeholders — which parse as separated unary operators, not as bodies — given real bodies; undefined references defined once in the earliest block that needs them. Real API drift found and fixed along the way: `Configuration.default` does not exist (it is `Configuration()`), `ConformanceQuery` takes `in session:` rather than `in: session.db`, `limitToFiles` takes `Set<String>` rather than `[String]`, `CLLocationManager.authorizationStatus()` is deprecated and `.authorizedWhenInUse` does not exist on macOS, and one force-unwrap. **The catalogue now carries zero `<!-- docs:illustrative -->` markers**: every fence in every article is a program that compiles.
- **New rule `stochastic-unseeded-test-call` — a test that calls a seedable API without passing the seed** (warning): the defect that motivated it took the mean of 100 draws from Uniform(1000, 2000) and required it in [1400, 1600] — a 3.5-standard-error bound, failing by chance roughly one run in 2,000, which is rare enough to look stable and frequent enough to bite CI. No existing rule could see it, and not because tests were skipped: the call site is `MonteCarloSimulation(iterations: 100)` and every random number is drawn *inside* the callee. There is no randomness on the line to match. What is wrong with the line is an argument that was never written. **Two passes, no type information.** Over `Sources/`, harvest every function and initializer declaring a parameter labelled `seed` **with a default value** — an initializer under its enclosing type's name, since that is what a call site writes; a required `seed:` is skipped because omitting it does not compile. Over `Tests/`, flag any call to a harvested callable with no `seed:` argument. The project configures the rule itself; there is no list of API names to maintain. **Signatures, not bare names.** Each harvested callable also records its other argument labels, and a call matches only when every label it writes is one that signature accepts. Name-only matching produced **155 findings against BusinessMath, of which 118 were wrong** — 42 from a single collision (`MonteCarloScenario.normal(mean:standardDeviation:numberOfScenarios:seed:)` against the unrelated `ProbabilisticDriver.normal(name:mean:stdDev:)`), the rest calls to `using: &generator` overloads that are seeded by construction. With label matching: **37 findings**, including all 9 genuinely unseeded `MonteCarloSimulation` constructions. A zero-argument call is never flagged — it resolves to some other overload with no `seed:` to pass. **The opt-out requires a reason.** Some tests are about the unseeded path and adding a seed would invert the assertion; BusinessMath has two ("Unseeded runs still integrate correctly", "nil seed is non-reproducible by contract") and both are flagged, correctly, until marked. The marker is `// Justification: …` — `ConcurrencyAuditor`'s spelling for `@unchecked Sendable`, validated by the same `JustificationValidator`. A bare `// Justification:` does not suppress; it changes the diagnostic to say the marker states no reason. The plain `// stochastic:exempt` marker does not suppress this rule at all, because a suppression that costs nothing to write is how a rule becomes noise.
- **`stochastic-determinism` stops skipping `Tests/`, but claims only what nothing else audits**: every visitor method opened with `guard !isTestFile else { return .skipChildren }`, so a test could call `arc4random` or `srand48`/`drand48` and no checker anywhere in the gate would say a word — non-determinism in a test is not less serious than in `Sources/`, it is more, because the test is the thing that is supposed to tell you when behaviour changed. `Tests/` is now walked (`auditTests: true`, settable to `false` to restore the old skip). It is **not** a pure deletion of the guard, for two reasons found while making it. First, `TestQualityAuditor`'s `unseeded-random` already covers `.random(…)`, `.shuffled(…)` and `SystemRandomNumberGenerator` inside `Tests/`, at the same severity — the guard was a documented division of labour, not an oversight, and unskipping wholesale would have put two warnings on one line and taught people to read past both. So in a test file this auditor emits `stochastic-global-state`, and `stochastic-collection-shuffle` restricted to the in-place `.shuffle()` spelling, which is precisely what `unseeded-random` misses by matching the literal name `"shuffled"`. Second, the advice did not survive the move: `stochastic-no-seed` tells you to "accept `inout some RandomNumberGenerator`", which a `@Test` function cannot do because it has no caller to inject one. The two rules that do fire in tests now carry a test-shaped suggested fix — seed a generator locally — while `Sources/` keeps its original wording. First run against BusinessMath's suite: **10 findings**, all `stochastic-global-state`, in four stress-test files that were previously invisible.

- **`fp-equality` detection — two false-positive sources removed, and the blind spot that mattered most**: unifying the rule exposed three defects in the heuristic itself, all now fixed in `FloatingPointRules`. **(1) A static member on a float type is no longer assumed to be a float.** `looksLikeFloatingPoint` treated *any* member access on a `Double`/`Float` base as floating-point, so `Double.dimension == 1` was a finding — `dimension` is an `Int` arriving from a `VectorSpace` conformance. Member access now resolves only against an allowlist of the members that genuinely are the type (`pi`, `infinity`, `nan`, `signalingNaN`, `ulpOfOne`, `greatestFiniteMagnitude`, `leastNormalMagnitude`, `leastNonzeroMagnitude`, `zero`); anything else on the *type* is unknown, and unknown is not floating-point. That allowlist and the sentinel-exemption list overlapped on eight of nine names and disagreed on the ninth, so the exemption list is now **derived** from the allowlist rather than maintained beside it — a static member that *is* the type is by construction a sentinel, since there is no arithmetic behind `.pi` to have rounded. **(2) Name bindings no longer escape their scope.** The name→type map was file-wide, so an `Int` local called `result` was floating-point because an unrelated test in the same file wrote `let result: Double`. Bindings are now scoped to the enclosing function, closure, computed property or type body, innermost-first so an inner binding shadows rather than collides. **(3) Collections of floating-point are operands, and file-local return types make them visible.** `[Double]`, `[Float]`, `Array`/`ArraySlice`/`ContiguousArray` of those, and array literals of float literals now count — `==` on them compares elementwise with `==`, carrying every NaN and signed-zero caveat of the scalar operator — and the diagnostic **says so**, offering `a.count == b.count && zip(a, b).allSatisfy { $0.bitPattern == $1.bitPattern }` rather than a scalar form that does not even typecheck against a collection. Reaching the real case also needed **intra-file return-type propagation**: `let a = block(...)` picks up `block`'s declared `-> [Double]`. Deliberately narrow — explicit return clauses only, bare call targets only (`f(x)`, never `receiver.f(x)`), one file only, and a name declared twice with *different* return types is dropped rather than guessed at (two declarations that agree are kept: the answer does not depend on which overload the compiler picks). Also fixed: `x == nil` is an optional-presence test, not a float comparison, and stopped being one the moment `Double?` began reading as a floating-point type. The **division** rule deliberately did *not* widen with the equality rule — it holds a higher evidence bar (annotation, literal, conversion at the site) and does not follow inference chains, because `fp-equality` asks which of three claims an `==` is making while `fp-division-unguarded` asks for a guard in shipping code. Measured on BusinessMath (0 → after): `fp-equality` **0 → 0** as predicted, `exact-double-equality` **0 → 90**, `fp-division-unguarded` **0 → 1**; **nothing previously reported disappeared**, and 11 suppressed-but-detected sites stopped being detected at all — 3 were `T.self == Double.self` (defect 1) and 8 were divisions that only looked floating-point because of the file-wide leak (defect 2). 20 new tests including must-not-fire fixtures written from the real false positives, must-not-fire fixtures for the conservative limits (an overloaded local function, a call to a function declared in another file), and a negative control asserting known-good and known-bad input differ.

- **DocCodeAuditor — `doc-code` (new checker)**: fenced Swift in DocC articles must compile. The checker assembles every checked ` ```swift ` block of an article into **one file-scope program**, in document order, and typechecks it with `swiftc -typecheck` against the built module — so a later block that refers to an earlier binding is *correct* and must keep working, and two independent examples that both open with `let data = …` are *a defect in the article* whose repair is a rename, not an annotation. Diagnostics map back to the **article's** line via marker comments (a location in a deleted temp file is worse than none: it sends someone to edit correct code), and imports duplicating the preamble are **commented rather than removed**, so no offset shifts. The one opt-out is `<!-- docs:illustrative -->` — counted and reported per article, never applied automatically. **Coverage is reported, not assumed**: fences *found* is printed separately from fences *checked*, because an earlier prototype matched fences at column zero, silently skipped blocks nested in list items, and six articles passed with real API drift inside them. **The language mode is read, not guessed** (`ManifestLanguageMode`, SwiftSyntax over `Package.swift`): tools-version default, `.swiftLanguageMode`/`.swiftLanguageVersion`, package-level `swiftLanguageModes`, plus `enableUpcomingFeature`/`enableExperimentalFeature`/`define`/`unsafeFlags`/`strictMemorySafety`/`interoperabilityMode` translated to flags — checking under weaker rules than the build is how an actor method returning a non-`Sendable` type passed for months, and checking under stronger ones hands an older package errors its own build never raises; when the mode cannot be read the checker uses the compiler's default and says so, rather than assuming the strictest. `swift-testing` blocks typecheck (`-F <platform frameworks>` + the `TestingMacros` `-plugin-path`), because a gate that cannot compile a legitimate construct gets worked around and the workaround looks exactly like compliance. Collisions are detected with SwiftSyntax and a scope stack (a `for (name, model) in …` shadows rather than collides; comments are trivia and therefore invisible), `cannot find X in scope` errors are **clustered by symbol** so the headline sizes the repair rather than the cascade, and a `no such module` is reported as a **barrier** rather than as one error among many. `isParallelSafe: true` — which is what orders it *after* `BuildChecker`, since the runner drains the non-parallel-safe phase first; it never writes to `.build` (each article is assembled and typechecked in its own temp directory) and an unbuilt module resolves to `.skipped` with its reason instead of a wall of findings about the gate's own environment. `hermetic`, with cache inputs covering the articles, every first-party source, the built module artefacts and both manifests. **Opt-in** (`--check doc-code` or `enabledCheckers`), and `--full` deliberately does not enable it: unlike `xcode-build` it opts out on *convention*, not cost. Validated against BusinessMath's catalogue — **73/73 articles, 1,305 fences found, 1,219 checked, 86 exempt, 0 errors** — with a mandatory negative control asserting known-good and known-bad input differ. 46 tests. Proposal: `project-companion/plans/completed/DocCodeAuditor.md`.
- **One rule, one implementation, one marker — `fp-equality` and `exact-double-equality` unified**: two checkers implemented exact floating-point comparison independently and had drifted on every axis that matters. `FloatingPointSafetyAuditor` flagged `==`/`!=` wherever either operand *looked* floating-point and honoured `// fp-safety:disable`; `TestQualityAuditor` flagged only `==`, only when a `FloatLiteralExprSyntax` appeared on one side, only inside `#expect`, and honoured only `// TEST-QUALITY:`. Observable result on BusinessMath: `[fp-safety] PASSED` while `[test-quality] FAILED` **on the same lines**, and a site already carrying `// fp-safety:disable` still reported — a developer who read the failing diagnostic, applied the marker it named, and re-ran still failed, because the other checker owned the rule in test files. Detection now lives once, in `FloatingPointRules` (`FloatingPointSafetyAuditor`), and `TestQualityAuditor` delegates to it. What each checker keeps is *reporting* configuration, not a second detector: `fp-equality` stays a warning over `Sources/` and everywhere in a file; `exact-double-equality` stays an error and stays scoped to `#expect`/`#require` arguments (that narrowing is deliberate — it is a rule about what a test claims, not about arithmetic in fixtures and helpers). Coverage is the union: test files now catch a literal-free comparison of two computed `Double`s, which the private copy could not see, and inherit the sentinel exemptions (`0.0`, `.zero`, `.nan`, `.pi`, …), which it did not have — `#expect(z1 == 0.0)` where `sqrt(-2 * log(1))` yields `-0.0` is correct code and is no longer an error.
- **One marker set for that rule**: `// fp-safety:disable` is canonical — it names the rule family rather than a checker — and **both** checkers honour it. `// TEST-QUALITY:` keeps working in both, because 76 sites in BusinessMath alone would otherwise break at once. A marker applies to its own line, and to the line below when it sits on a comment-only line; it deliberately does *not* reach down from a trailing marker, since ~300 inline sites would otherwise start silencing their neighbours. Suppressed floating-point findings are now recorded in `CheckResult.overrides` instead of being dropped, so a marker that suppresses nothing can be found.
- **The suggested fix was confidently wrong, which matters more than the duplication**: the old text — *"Exact equality (==) on floating-point literal. Use tolerance: abs(a - b) < epsilon."* — is bad advice for roughly half of real sites, and following it weakens assertions that were already correct. Three genuinely different claims hide under `==`: computed values where rounding is expected (`abs(a - b) < epsilon`), IEEE 754 equality chosen deliberately (`a.isEqual(to: b)`), and bit-identity (`a.bitPattern == b.bitPattern`, because `==` reports `NaN != NaN` and `+0.0 == -0.0`). The diagnostic now names all three, shortest-and-most-common first, and asserts none. The resolution offered is a **named comparison, never a fourth marker**: a name lives in the code and cannot drift from it, where a marker asserts an intent that can be wrong forever. `isEqual(to:)` and `bitPattern`/`significandBitPattern` comparisons are exempt — flagging them would punish the fix. Per `TestQualityAuditor.md` §6a: a checker's suggested fix is part of its interface, and a confident wrong answer gets followed.

- **standards-watch polish — Federal Register early warning + scheduling**: `standards-watch` now also surfaces **proposed** rule changes before the eCFR text itself moves. A precise Federal Register API query (`conditions[cfr][title]=45&[part]=164&[type]=PRORULE`) — filtered by CFR reference, not a noisy term search — returns only genuine 45-CFR-164 rulemakings; `FederalRegisterWatch.parse` (pure, tested) keeps just the `Proposed Rule` documents and `mostRecent` selects the latest by publication date. The subcommand prints the count and the latest proposed rule (title, date, URL) as an advisory "not yet in effect — review whether it affects the mapping"; the probe is advisory (host allow-listed to `www.federalregister.gov`, any failure just omits the line). Scheduling artifacts land under `scripts/standards-watch/`: a launchd job (`org.example.quality-gate.standards-watch.plist`, weekly), a wrapper (`run-standards-watch.sh` — archives each run, keeps a `-latest`, appends drift to a `DRIFT.log`, exits non-zero on drift), and a deploy runbook. +3 tests. (Dashboard coverage tile deferred: compliance coverage is tool-global, identical per project, so `compliance --as json` is the right feed for any dashboard rather than a per-project tile.)
- **`quality-gate standards-watch` — upstream drift detection (RegulatoryControlMapping Phase 3, the initiative's capstone)**: turns silent drift in a published standard into a dated, gate-visible alert. **Detect and alert only** — it never edits a catalog; a human reconciles and re-stamps. HIPAA is fetched from the **eCFR versioner API** (`api.ecfr.gov`, §164.312 of Title 45) — the API normalizes the date out of the returned content (`_SUBSTITUTE_DATE_`), so the SHA-256 of the section text is stable day-to-day but changes the moment the rule is amended, which is exactly the drift signal; the adapter fills a `{date}` placeholder in the catalog's `sourceRef` with today's UTC date so amendments surface once effective. SOC 2 and ISO are copyrighted and not machine-readable, so they surface as `manual` (re-verify against the cited source). New `StandardsWatch.classify` (pure, deterministic over an injected `StandardsSource` — `unchanged`/`drifted`/`seeded`/`manualReviewOnly`/`unreachable`) and `StandardsWatch.run` (a source error yields `unreachable`, never fails the batch); new `ControlCatalog.upstreamHash` (the last-observed upstream hash, distinct from `contentHash`). The HIPAA catalog is **seeded and armed** — validated end-to-end (seed → unchanged), and drift now exits non-zero for a cron/launchd job to alert on. Runs as scheduled network I/O, never in the gate's enforcement path. +7 tests. Proposal: `02_IMPLEMENTATION_PLANS/PROPOSALS/RegulatoryControlMapping.md`.
- **Control mapping — SOC 2 & ISO 27001 catalogs (RegulatoryControlMapping Phase 1 complete)**: the mapping now spans three frameworks. Two new bundled catalogs — **SOC 2** (AICPA Trust Services Criteria: CC6.1/CC6.6/CC6.7/CC7.2/CC8.1/PI1.1/P1.1) and **ISO/IEC 27001:2022 Annex A** (A.8.24/A.5.14/A.8.15/A.8.25/A.8.28) — each storing only control IDs + **our own paraphrase** + citation, never the verbatim copyrighted text (HIPAA, being public law, stays verbatim). The rule→control mapping is consolidated cross-framework: the crypto/keychain rules now satisfy HIPAA §164.312(a)(2)(iv) + SOC2 CC6.1 + ISO A.8.24 at once, transport rules span three frameworks, logging rules map to CC7.2/A.8.15, the fp/concurrency rules to PI1.1 (processing integrity), the force-* rules to A.8.28 (secure coding), and `privacy-manifest` to SOC2 P1.1 (privacy notice). Change management (CC8.1) and the secure-development lifecycle (A.8.25) surface as **evidence-only** — the gate's own operation is the evidence — demonstrating all four coverage states. `quality-gate compliance` now reports 12 enforced, 2 evidence-only, 2 out-of-scope across HIPAA/ISO/SOC2; the `control-mapping` checker validates all three catalogs clean. +1 test.
- **`quality-gate compliance` — the honest control-coverage report (RegulatoryControlMapping Phase 1)**: a new subcommand that renders the SOC 2 / ISO 27001 / HIPAA technical-control coverage matrix from the bundled mapping. `ComplianceCoverage.matrix` classifies every control into one of four honest states — `enforced` (a real registry-known rule enforces it, listed), `evidence-only` (the gate's own operation is the evidence), `out-of-scope` (beyond static analysis, **listed not hidden**), and `gap` (statically checkable but not yet mapped) — and a phantom-rule mapping never manufactures coverage. `ComplianceReport` renders it as `terminal` or `json`, every rendering leading with the disclaimer that this is *coverage, not an assertion of compliance* — the trust anchor and liability shield. On the shipped HIPAA §164.312 slice: 2 enforced (encryption/decryption, transmission security), 2 out-of-scope (audit controls, integrity). CLI: `quality-gate compliance [--as terminal|json]` (`--as`, not `--format`, to avoid the root command shadowing the child option). +9 tests. Proposal: `02_IMPLEMENTATION_PLANS/PROPOSALS/RegulatoryControlMapping.md`.
- **ControlMapping — `control-mapping` checker goes live (RegulatoryControlMapping Phase 0 complete)**: the SOC 2 / ISO 27001 / HIPAA technical-control mapping is now a running checker. It loads three bundled JSON resources — a **curated rule-ID registry** (all 198 rule IDs the gate can emit), framework **catalogs** (`*.catalog.json`), and the rule→control **mapping** (`*.mapping.json`) — via `Bundle.module` (quality-gate's own reference data, never read from the audited project), and validates the mapping's integrity: a mapping to a rule absent from the registry is an error (phantom rule), a control ref no catalog resolves is an error (phantom control), a `superseded` catalog is an error (upstream drift awaiting reconcile), and a catalog past its freshness horizon is a warning. The first vertical slice ships the **HIPAA §164.312** catalog (verbatim public-law text): transmission security and encryption/decryption as `partial` (mapped to `keychain-secrets`, `security.insecure-keychain`, `security.hardcoded-secret`, `security.weak-crypto`, `security.insecure-transport`, `security.tls-disabled`), with audit controls and integrity honestly marked out-of-scope for static analysis. The validator never asserts "compliant" — only mapping integrity. Registered in the CLI roster; dogfoods `PASSED` on this repo. +4 tests (14 total). Proposal: `02_IMPLEMENTATION_PLANS/PROPOSALS/RegulatoryControlMapping.md`.
- **PrivacyManifestChecker — `privacy-manifest` (new checker)**: verifies an app bundle ships a well-formed `PrivacyInfo.xcprivacy` (a missing/malformed manifest is an automatic App Store rejection, discovered at submission-time otherwise). Second checker of the security slice feeding the forthcoming RegulatoryControlMapping layer (maps to HIPAA Privacy §164.502 / SOC2 Privacy / the Apple App Store privacy requirement). **Opt-in by detection** — the checker acts only when it *positively* identifies an app target (an `Info.plist` carrying `CFBundleExecutable` + `UILaunchScreen`/`UIApplicationSceneManifest`, an `.xcodeproj` declaring `com.apple.product-type.application`, or an explicit `appTargets` config entry); a pure SPM library is `.skipped`, biasing the risk toward under-flagging because nagging a library for a manifest it never needs would train users to disable the checker (proposal §12). When it acts (v1): a missing manifest or an unparseable one is a `.error` (gate `.failed`); a valid manifest missing an expected top-level key (`NSPrivacyTracking`, `NSPrivacyTrackingDomains`, `NSPrivacyCollectedDataTypes`, `NSPrivacyAccessedAPITypes`) is a `.warning`; empty arrays are fine. File scans skip hidden trees (`.build`/`.git`) so vendored Info.plists don't misfire app-detection. New `PrivacyManifestConfig` (`appTargets`/`requireTopLevelKeys`, decoded from a `privacy-manifest:` section). Full required-reason API cross-referencing is deferred to v2 (composes with the `UserDefaults` detection the KeychainSecretsChecker already needs). Wired into the CLI roster; dogfooded as `SKIPPED` on this library repo. 7 tests. Proposal: `02_IMPLEMENTATION_PLANS/PROPOSALS/PrivacyManifestChecker.md`.
- **KeychainSecretsChecker — `keychain-secrets` (new checker)**: flags credentials/tokens written to `UserDefaults` (a plaintext `.plist` inside the app container — unencrypted at rest and swept into device backups) and points the developer at the Keychain. First checker of the KeychainSecretsChecker/PrivacyManifestChecker security slice that feeds the forthcoming RegulatoryControlMapping layer (it maps to SOC2 CC6.1 / ISO A.8.24 / HIPAA §164.312(a)(2)(iv)). Detection is **AST-based** (SwiftSyntax), two-pass: pass 1 records identifiers bound to a `UserDefaults` instance (by initializer `UserDefaults.standard` / `UserDefaults(suiteName:)` or a `: UserDefaults` type annotation) so a later `defaults.set(...)` resolves to a real receiver rather than a same-named method on something else; pass 2 detects `set(_:forKey:)` / `setValue(_:forKey:)` calls and `defaults[key] = value` subscript assignments whose key literal or stored-value identifier names a secret. Precision guards from the proposal's §12 adversarial review: a stored `Bool`/`Int` literal short-circuits to no finding (a stored `true`/`3` is not a credential, so `set(true, forKey: "hasSeenTokenTutorial")` stays quiet), matching is **word-aware** via camelCase/acronym tokenization (`tokenizer` ≠ `token`; `apiKey`→`apikey` still matches as a compound), a string-literal secret key gates at the configured severity (default `.error`) while a match seen only in the value's identifier softens to `.warning`, and both a config `allowKeys` list and an inline `// keychain:exempt` marker (recorded as a `DiagnosticOverride`, never silent) suppress a site. New `KeychainSecretsConfig` (`severity`/`allowKeys`/`extraPatterns`, decoded from a `keychain-secrets:` section). Wired into the CLI checker roster and end-to-end validated (flags a real `authToken` write at error, leaves the adjacent Bool line alone). 14 tests. Proposal: `02_IMPLEMENTATION_PLANS/PROPOSALS/KeychainSecretsChecker.md`.
- **On-device narrative fallback (Apple Foundation Models)**: the pulse narrative keeps **Claude Sonnet as the primary engine** and gains an offline/no-key **fallback** that runs entirely on-device via Apple's Foundation Models — filling the `LLM > preserved-LLM > template` durability chain the handoffs specified but never shipped. New `NarrativeCore` target introduces a provider seam **above** prompt construction (the two engines can't share a prompt: the whole-pulse prompt is ~69.5k tokens against Foundation Models' 4,096-token window): `NarrativeChain` tries **Claude → on-device → preserved** in order, and `GenerateNarrative` exposes `--provider auto|claude|on-device|preserved` (default `auto`) plus `--per-project/--no-per-project`. The on-device provider **shards the pulse per project** (`ProjectSharder`, each ≤~715 tokens) and reduces to a portfolio narrative from **deterministic fact-lines** — this content tokenizes at ~1.9 chars/token, so feeding the reduce model-generated leaves overflowed the window; deterministic lines fit reliably (~2,600 tokens), guarantee every project a clean PASS/score entry, and make the portfolio narrative a single ~30s call. **Per-project narratives are now a rule**: the map step writes one grounded document per project to `pulse/<label>/projects/<id>.md`, on-device and free. Output is `sanitize()`d against the 3B model's occasional hallucinated `tool_call:` syntax, with a deterministic fact-line fallback when a leaf produces nothing usable; a single project's model error can't fail the whole run. The Claude prompt is ported **verbatim** into `PortfolioPromptBuilder` (behavior unchanged); frontmatter records the producing `source:`. Foundation Models is gated behind `#if canImport(FoundationModels)` + `@available(macOS 26)` so the package still builds on the x86_64 server where the framework is absent. 40 tests; auditors 0/0; on-device path validated end-to-end (portfolio + 56 per-project docs, zero artifacts) against a temp corpus copy. Remaining quality upgrade: guided generation (`@Generable`) for per-project prose. Proposal: `02_IMPLEMENTATION_PLANS/PROPOSALS/OnDeviceNarrativeFallback.md`.
- **Guided generation for the on-device narrative (`@Generable`)**: the remaining quality upgrade the on-device fallback flagged. `SystemLanguageModelGenerator` now drives the model with **constrained decoding** against a `GuidedNarrative` schema (a single markdown `body` field) rather than free-form string generation — so the 3B model's occasional hallucinated `tool_call:` preamble is prevented **structurally**, at the sampling layer, instead of being cleaned up after the fact. The caller's `sanitize()` pass stays as a belt-and-suspenders backstop. Gated behind `#if canImport(FoundationModels)` + `@available(macOS 26)`, so the x86_64 build server is unaffected; NarrativeCore's 40 tests stay green (the map-reduce orchestration is exercised through the generator seam, which is unchanged). Committed in `bd7cc99`.

## [2.0.2] — 2026-07-27

- **Duplication auditor — precision & clone-class grouping (14,000 → 11)**: dogfooded against quality-gate-swift, `duplication.clone` emitted 14,000+ inbox rows dominated by false positives — narrow (85–137 token) matches where two structurally-parallel-but-unrelated blocks collided because the tokenizer collapsed *all literal content* to a single `LIT` sentinel (e.g. an ADR-YAML test and a `Package.swift` test, entirely different data, reduced to a byte-identical token stream). Four fixes, on two axes. **Precision:** `CloneTokenizer` now normalizes only identifiers (→`ID`) and keeps literal content **verbatim**, so a genuine copy (which preserves its literals) is distinguished from isomorphic-but-distinct code that merely shares Swift's grammar — this alone breaks the entire "same shape, different data" false-positive class while preserving renamed-*identifier* detection; a new `DuplicationConfig.minDistinctTokens` (default 12) diversity floor drops low-variety boilerplate; `minTokens` default rises 80 → 175 (only substantial duplication surfaces); `excludeTests` defaults to `true` (parallel test structure is good design). **Presentation:** the auditor reports one diagnostic per **clone class** — all maximal blocks sharing an identical normalized sequence grouped and named in one row (`222-token clone across 3 sites: A ≈ B ≈ C`) — instead of `N·(N−1)/2` pairwise rows, so a skeleton shared across 10 auditors is one finding, not 45. Result on this repo: 14,000+ rows collapse to **11**, each a genuine 189–405-token clone (real auditor scaffolding worth refactoring), zero test-boilerplate noise. Advisory posture unchanged (`.note` unless `warnOnClones`). Proposal: `02_IMPLEMENTATION_PLANS/PROPOSALS/DuplicationPrecisionAndGrouping.md`.
- **Dashboard gate status is now composite, and the GUI refreshes**: the portfolio overview and the project drill-down could disagree — a project fixed with a targeted `--check` re-run showed green in its Checkers/Inbox tabs but still `✗` in the overview, because the overview counted only full standard runs while the detail read all runs. The overview now derives from the same per-checker composite the drill-down uses (`ProjectSummary.gateStatus`): every checker's most recent *standard-mode* result (a targeted subset run counts; advisory surveys never do). Green assembled from partial runs renders distinctly — `✓*` / `pass*` / "PASSING *" (yellow) — from `✓` confirmed by one full gate (`latestFullPassed`), so a subset-run green is honest without being lost. The findings **Inbox** is likewise composite over standard runs (each checker's latest), fixing a latent case where an `--advisory-all` survey could flood it with downgraded gating findings. The macOS **GUI dashboard** now auto-refreshes on the CLI's 30-second cadence — change-gated by a cheap corpus mtime signature (`DashboardLoader.corpusSignature(at:)`) so an idle poll is a stat, not a re-parse, and reloads are silent (no spinner, selection preserved) — plus **File ▸ Refresh (⌘R)** for an immediate reload.
- **Held-operation spool (3b)**: a governed write that goes `.held` now persists its artifact byte-faithful (`HeldOperationStore`, one JSON per review id) until the review is decided — `GovernedWriteHandler.resolve(reviewID:)` applies the ORIGINAL operation on approval, discards on rejection, waits on pending, and is idempotent. A spool failure downgrades the hold to a rejection: accepting a governed write we could not preserve would be worse. "Held, never lost" is now a claim about the artifact, not just the review record. Next: the corpusd daemon shell (see `05_SUMMARIES/2026-07-12_HANDOFF.md`); HTTP binding pending the example toolchain parity check.

## [2026.07.12] — 2026-07-12

Second pinned binary release (arm64/x86_64). Contains Phases 4a–4d, 3a complete, and the first 3b slice.

- **Phase 4**: swift-vigil extraction (public, MIT — temporal determinism, flip detection, stress analysis, cancellation checkpoints; the monolith consumes VigilKit), the Tier-2 plugin overlay (contract in quality-gate-types 1.2.0/1.3.0; vigil as first consumer; PluginRunner/PluginChecker with advisory-by-default trust rules), Tier-1 declarative custom rules (`customRules:` in `.quality-gate.yml` — line regex, include/exclude globs, `// custom:exempt` recorded not silent, `origin: custom-rule`, gating by each rule's declared severity), `--advisory-all` trial mode with `gateMode` honesty, the decaying baseline (`quality-gate adopt`, content-hash matched, everything expires), and `orient --as html` (self-contained shareable report). Full entries at phase completion.
- **Phase 4c major-points parity ("replace, don't add")**: the substitutional strategy — adopting quality-gate means dropping a tool, not adding one.
  - **IdiomAuditor** (new checker, `idiom`): the head of SwiftLint usage as 20 native rules (empty-count, redundant-syntax family, syntactic sugar, shorthand operators, identifier/type naming, TODO-ticket policy, file/function/line length, whitespace family, unused closure parameters, implicit getter, redundant String enum values, legacy-random, contains-over-first). Advisory posture — notes by default (`escalateToWarning` config-tunable up; the gate blocks on correctness, not whitespace); safe-subset `suggestedFix`es with round-trip tests (fix → reparse clean → rule silent); `// idiom:exempt` recorded as an override, never silent. 82 tests.
  - **`quality-gate import-swiftlint`** (new subcommand): reads `.swiftlint.yml`, emits a `.quality-gate.yml` fragment — enabled rules mapped to native equivalents (with thresholds carried over), `custom_rules` translated verbatim to Tier-1 `customRules:`, and the honest unmapped report for the tail, both in the terminal and as comments in the fragment itself. Golden tests over minimal/typical/heavy-custom fixtures.
  - **DuplicationAuditor** (new checker, `duplication`): Sonar-parity clone detection — normalized token-stream sliding-window hashing (identifiers→ID, literals→LIT, so renamed-identifier clones match), maximal-block pair merging, deterministic FNV-1a (never `String.hashValue`). Advisory by default (`warnOnClones` escalates). `CloneFingerprint` API (robust winnowing) ships ready for the cross-project corpus join — the thing Sonar can't see across separate repos. 10 tests.
  - **SmellPack** (new checker, `smells`): parameter-count, nesting-depth, god-object (same-file extensions count), type-length, closure-length as advisory notes stating measured value and threshold; `// smell:exempt` recorded. Strictly-over semantics with N/N+1 boundary tests. 17 tests.
  - **Baseline burn-down** (CorpusKit 1.11.0): runs that applied a ledger stamp `BaselineSnapshot` (baselined/expired/newFindings) into telemetry — defaulted optional, not a schema bump — and the dashboard project detail renders the debt line with its burn-down trail ("42 → 38 → 31"), expiry rendered louder than coverage.
- **Phase 3a — service-free trust plumbing (CorpusKit 1.12.0)**: every piece improves the solo experience and costs nothing if the demand-gated service (3b) never fires.
  - **`CorpusTransport` + `.direct`**: the seam 3b's service slots into. `DirectCorpusTransport` delegates verbatim to `TelemetryWriter` (artifacts indistinguishable — no corpus migration, no caller rewrite later); every corpus caller in the monolith (telemetry emission, skip recording, calibrate, telemetry-push, pulse/narrative generation, consistency checker, policy discovery, MCP tools) now speaks the protocol.
  - **Fail-open spool (§8, the pulled-network guarantee)**: `SpoolingCorpusTransport` wraps any transport — enforcement-path writes (metadata, work events, skips) that fail spool to `~/.quality-gate/spool/` and the gate completes normally; each emission drains the spool first (timestamp-ordered, idempotent replay). corpusd will never be in the enforcement path, stated as a test.
  - **Re-verify queue (§7, solo Judgment Workbench)**: `quality-gate re-verify` lists expired baseline debts and takes the two conscious decisions — `--re-affirm` (re-dated, expiry pushed out, **attributed by name** via the new `reAffirmedBy` field; legacy ledgers decode without it) or `--retire` (record removed; a still-present finding gates on the next run). Nothing is silent, everything ages — now with a workflow, not just a warning.
  - **Findings inbox + calibrate form (§7, 3a complete)**: the dashboard grows from display to workbench. The project detail gains an **Inbox** tab — the latest run's advisory findings, acknowledgeable in place: Enter prompts for the reason and *writes the marker line at the flagged location* (`JudgmentWorkbench`: rule→marker registry verified against each auditor's detection code — `idiom:exempt`/`smell:exempt`/`custom:exempt`/`concurrency:exempt` end-of-line, `legibility:reserved <reason>` on its own line above; golden re-audit tests prove finding → acknowledged → override recorded). The **calibrate wizard** (`c` key) walks the seven JudgmentCalibration fields and writes the MCP tool's exact artifact through the corpus transport — judgment is now human-reachable, not just assistant-reachable. Text-entry sessions own the keyboard (a typed `q` types, never quits).
- **Phase 3b activated — the tripwire fired for real**: `quality-gate[bot]` (verified CI writer, Phase 2 identity) has been committing Game telemetry to the corpus since July 4 — the second distinct writer the demand gate was watching for. First 3b slice ships the trust machinery ahead of the daemon:
  - **`CorpusService`**: `TokenStore` (random 32-byte bearer tokens shown once at issuance, stored SHA-256-hashed, `SecRandomCopyBytes` entropy; issue/verify/revoke/list), `IdentityEnvelope` (verified token → CI identity → asserted claims, precedence tested), and the **review-semantics state machine** — `ReviewPolicy` (glob rules; `requiresSecondReviewer` wins over `selfAcknowledgeAllowed`; absent policy = today's solo behavior exactly) + `ReviewQueue` (governed overrides hold as `pending-review`; approve/reject require a *distinct* second identity — the submitter approving their own override is a typed error).
  - **`quality-gate corpusd-token issue|revoke|list`**: token lifecycle CLI, live now so credentials exist the day corpusd does. Issue prints once; list shows names + hash prefixes only; the raw token never touches disk (test-asserted).

## [2026.07.10] — 2026-07-10

First pinned binary release (arm64/x86_64, for quality-gate-action). Contains everything below this heading through Phases 0–2.

- **Phase 2 CI parity (workstreams 2.1–2.5)**: enforcement that travels — one canonical run path for hook, manual, and CI, with parity proven byte-for-byte rather than promised.
  - **2.1 `quality-gate ci` + verified identity** (`fa155b7`): `CIRunPlan` is the determinism contract as a value — no index build unless the workflow opts in, cache off, UTC, strict by default, SARIF + JSON summary artifacts always. The subcommand re-enters the standard run path via the same parse the CLI uses (parity by construction). CorpusKit 1.8.0 adds `CIIdentity` — the first provider-verified identity in the ecosystem — plus `host` attribution for asserted runs; telemetry records both. Passthrough is `--checkers` (ArgumentParser matches parent options after subcommand names, silently shadowing a same-named child `--check` — observed, documented in code).
  - **2.2 The parity harness** (`fa155b7`): local manual run and `ci` run of a findings-producing fixture yield byte-identical SARIF after path normalization; consecutive `ci` runs byte-identical. The phase's acceptance criterion, in the suite permanently.
  - **2.3 CI-native telemetry push** (`656aaa1`): `ci --corpus-remote <url>` clones the corpus, points telemetry at the clone, publishes after the run (add → commit → pull --no-rebase → push). Explicitly interim — the merge noise is the measured case for Phase 3's service. Hook-leak `GIT_*` variables scrubbed; deploy-key transport preserved; red runs publish too, then rethrow (fail-open). The ProcessSafetyAuditor caught a real 64 KB pipe deadlock in this code's first commit attempt.
  - **2.4 Second-writer tripwire** (`27ac49a`): CorpusKit 1.9.0's `WriterCensus` — two distinct *persons* (verified CI actor, else asserted owner) within 30 days trips a standing warning in every gate run and the dashboard: "Phase 3 controls required." Machines are surfaced but never trip alone (the owner's own multi-Mac setup is not a transition). Warning-only, by design.
  - **2.5 Distribution scaffolding** (`a805cf6`): `Scripts/release.sh` builds, signs, and publishes pinned per-arch release artifacts from our own hardware (GitHub Releases is distribution, never build infrastructure); the self-adoption workflow ships `workflow_dispatch`-only until a self-hosted runner is registered (a push trigger with no runner reads as failure). The composite action lives in the sibling `quality-gate-action` repo (scaffolded, local commit `29ad0cb`), README leading with the 10× multiplier warning and the self-hosted recipe per §3b/§3c.
- **Phase 1 overlay model (workstreams 1.1–1.4)**: the gate now works on repositories you don't control — the contributor persona (Ignite-style open-source work) is unlocked, with the read-only guarantee enforced structurally rather than promised.
  - **1.1 Layered config resolution** (`b1dfc90`): `ConfigResolver` merges repo `.quality-gate.yml` → overlay `config.yml` → user-global `config.yml` → built-in defaults, first hit per top-level section, sections atomic (a repo's declared policy always wins wholly). Merging happens on raw YAML nodes, so future config sections inherit overlay support with zero per-field plumbing. `OverlayStore` owns the `~/.quality-gate/` layout (`QUALITY_GATE_HOME` override; identity-sanitized overlay dirs). New `quality-gate config [--explain]` prints per-section provenance — "which config am I running?" now has a one-command answer. Main run and `doctor` resolve through the same seam.
  - **1.2 RunEnvironment + WriteGuard** (`b650699`): foreign runs redirect every write (legibility artifacts, result cache) into the overlay; `validateWrite`/`WriteGuard` trap any in-repo write with traversal-safe whole-component path matching (`QG_FOREIGN_REPO_ROOT` backstop for deep writers, new `QualityGateError.writeGuardViolation`). Auto-detection: no repo config + existing overlay → foreign; `--foreign`/`--resident` force. `--fix` refused foreign. Foreign telemetry silent unless the overlay itself configures the corpus. Resident runs byte-for-byte unchanged.
  - **1.3 `quality-gate orient`** (`16c0265`): zero-config onboarding map for any Swift package — reading order, module cards with roles labeled "(inferred)", package composition ("Built from"), watermarked when the repo declares no config of its own; `--output` refuses to write inside such a repo. `READMELeadExtractor` completes the what-it-does chain (description comment → Master Plan Mission → README lead) for orient and dashboard cards alike. Dependency-less targets are now graph nodes, so single-module packages produce a real reading order. Never compiles the analyzed project (`QG_NO_INDEX_BUILD` always set; `--semantic` reuses an existing store only).
  - **1.4 Foreign telemetry + automated acceptance** (`8affafd`): foreign runs record under the upstream identity with `identityKind: foreign` (CorpusKit 1.7.0 — defaulted field, not a schema bump; pre-Phase-1 artifacts decode as `resident`). `ForeignModeAcceptanceTests` exercises the shipped binary against fixture upstreams: pristine `git status --porcelain`, artifacts in the overlay, silence without overlay corpus config (even against a user-global corpus path), orient end-to-end with watermark, `--fix` refusal, and resident behavior unchanged.
- **Phase 0 core hardening (workstreams 0.2, 0.3, 0.5, 0.4, 0.1, 0.6)**: the professionalization roadmap's foundation layer, built TDD-first with each workstream gate-clean.
  - **0.2 Config plumbing** (`66f5867`): CLI overrides now flow through one testable seam — `CLIOverrides` + `Configuration.applying(_:)` mutate exactly their own fields instead of reconstructing `Configuration` memberwise. The RED test reproduced the shipped bug class: both reconstruction sites clobbered nine config sections back to defaults, and the `--threshold` override reset four complexity fields. All top-level config properties are now `var`; `ConfigurationOverrideIsolationTests` proves override isolation with an all-38-sections-non-default fixture.
  - **0.3 CorpusKit extraction** (`25a409f`): corpus schema + I/O consolidated into the new `quality-gate-corpus-kit` package (one `CorpusPath`, one `TelemetryWriter`, one artifact model set; 284 tests moved with their code). `IJSSensor`/`IJSAggregator` remain as `@_exported` shims so imports stay source-stable; −7,581 lines here. Drift between the two prior copies is reconciled in CorpusKit's `DRIFT.md`. The corpus-system half of the cutover lands separately once its tree quiets.
  - **0.5 Corpus schema versioning** (CorpusKit 1.1.0–1.2.0): every corpus artifact now conforms to `VersionedCorpusArtifact` and stamps `schemaVersion` on write. `CorpusSchema.decode` applies one reader policy — tolerant-older, skip-newer-with-logged-note, garbage-still-throws. Adopting the pilot on `OrientationReport` fixed a live data-loss bug: pre-E1 orientation artifacts were silently skipped as "malformed."
  - **0.4 Stable project identity** (`d364faa`, CorpusKit 1.3.x): `ProjectIdentity` resolves explicit config → normalized git remote (`org__repo` slug; forks distinct by construction) → basename fallback with a logged weak-identity notice. The corpus manifest gains an `aliases:` map and readers union identity + aliased dirs — history is never moved. New `migrate-corpus-identity` subcommand proposes aliases (dry-run by default; `--apply` writes only `manifest.yml`). Write-side `consistency.useRemoteIdentity` ships default-OFF for one release.
  - **0.1 Telemetry emission unification** (`8c2ffb8`, CorpusKit 1.4.0, schema v2): one post-run step, `TelemetryEmission.emit`, fires on every configured invocation — `--check <subset>` runs are now recorded, tagged with `runScope`. Statistics stay honest: `ProjectSummary` pass rate / latest status count full runs only, per-checker rates include subsets, and the dashboard Runs line shows `N full (+M partial)`. Sidecar emitters (complexity, orientation) run on subsets only when their checker ran.
  - **0.6 Stale-binary self-check** (`d267a92`, CorpusKit 1.5.0): new `minimumGateVersion` config pin — a binary older than the pin warns, and refuses to run under `--strict`, naming both versions. `quality-gate doctor` prints build identity, config provenance, pin status, and index freshness. Every telemetry emission stamps `gateBuild` (commit + build date), so staleness is visible from the corpus side.
  - Also: the portfolio dashboard's health timeline now honors the `NO_COLOR` convention (`9bb6be1`, flagged by the new accessibility detector; root-cause fix, no suppression).

- **Work-attributed telemetry — data plane (Phase 1)**: the narrative generator could see metrics move but never *why* — the causal record (git commits, CHANGELOG, session summaries) never reached the corpus. This wires that causal record into telemetry. `CheckResultMetadata` gains an optional `commitSHA` join key (backward-compatible decode: legacy metadata without the field still decodes to `nil`). A new `WorkEvent` value type (`IJSSensor`) captures per-run git provenance — the `HEAD` SHA, commit subjects new since the last recorded entry, and optional CHANGELOG-delta / newest-session-summary text. `TelemetryWriter` gains `readWorkLog` / `writeWorkEvent`, which upsert idempotently by `(calendar-day, commitSHA)` into a single per-project `work-log.json` (`CorpusPath.workLogPath`), kept sorted by date. Provenance capture lives in `GitProvenance` (`QualityGateCore`, reusing `ProcessRunner`) and degrades gracefully — a non-git dir, missing `git` binary, or any subprocess error yields all-`nil`/empty and never throws. The gate wires this into its telemetry-emit path: it reads the last recorded SHA, captures provenance for the gated project dir, stamps `commitSHA` onto the metric snapshot, and upserts a `WorkEvent` — all best-effort, so a provenance or work-log failure can never fail the gate. Consumption lands in Phase 2 (below).

- **Work-attributed telemetry — narrative consumption (Phase 2)**: `generate-narrative` now reads the per-project work-logs and lets the narrative attribute metric movements to the work that produced them. `run()` loads each pulse project's `work-log.json` (best-effort — a missing/unreadable log is skipped) and a new pure `WorkLogFormatter.recentWorkSection` (`IJSSensor`) renders the in-window events (project, `yyyy-MM-dd`, short SHA, commit subjects, a `[session summary present]` flag) into a "Recent Work" prompt section, returning `nil` — so the section is omitted — when no events fall in the window. The system prompt gains **attribution guardrails**: attribute a movement (trajectory inflection, resolved anomaly, override drop) to a work-event only when their dates and commit SHAs align, phrase it as "coincides with"/"following" (not "caused by") unless a session summary explicitly claims the fix, and never invent a cause for an unattributed change. +5 `WorkLogFormatter` tests (in/out-of-window filtering, all-out → nil, empty → nil, SHA truncation, session-summary flag, project sort order). Until gate runs made by the Phase-1 tool populate work-logs, the section is simply absent — no behavior change to existing narratives. Design proposal `02_IMPLEMENTATION_PLANS/PROPOSALS/WorkAttributedNarratives.md`.

- **LegibilityAnalyzer — advisory whole-codebase legibility (new checker)**: the first checker aimed at goal 2 (legibility), not goal 1 (correctness) — every existing auditor is a local-defect detector; nothing asked whether a human can pick up the whole codebase and build a mental model. Advisory-only (mold of `ComplexityAnalyzer`): all findings are `.note`, status is always `.passed`, it **never gates**. Motivated by the SonarSource minimal-pair study (arXiv:2605.20049) — cleanliness barely moved task success but cut agent file-revisitation 34%, and suppression markers had negligible effect (only structure did). Scope is explicitly bounded against the checkers that already own adjacent ground: doc *presence* → `DocCoverageChecker`, *deadness* → `UnreachableCodeAuditor`, *local complexity* → `ComplexityAnalyzer`; this owns only navigability of *live* code at module scale. Three rules: `legibility.central-unoriented` (a high-fan-in module lacking a DocC overview — coverage ≠ orientation; ranked, top-N), `legibility.module-cycle` (dependency SCCs — no clean reading order), and `legibility.over-public-symbol` (a live `public` symbol referenced only in-module → tighten to `internal`; acknowledged via `// legibility:reserved` / `exemptSymbols` and surfaced as a `ComplianceRecord`, not dropped — flag-to-understand, not forbid). Also emits a **reading-order / module-map artifact** (JSON + Markdown under `.build/legibility/`) — the substrate for a future `ONBOARDING.md` and the dashboard's module-orientation section. Runs on the *declared* `Package.swift` graph (drives orientation + cycles + reading order; test targets filtered out), and — when a fresh index store is present — an **IndexStore semantic pass** upgrades that to real reference-weighted fan-in and enables the over-public rule; it degrades cleanly to declared-graph mode when the index is missing or stale. The over-public rule is scoped to public *types* (a public member of a public type is part of that type's contract, not an independent over-exposure) and only queries references for public symbols (cross-module use is only ever of the public surface). Dogfooded end-to-end on this repo: 39 public types used only in-module surface as over-exposed (including several of the analyzer's own — the check catching its own over-exposure), while `IJSSensor`/`IJSAggregator`/`IJSDashboardCore` remain the central-but-unoriented modules. Pure core is fully unit-tested — `ModuleGraph` (iterative Tarjan SCC, fan-in-weighted reading order), `PublicSurfaceScanner`, `SemanticGraphBuilder`, the three rules, the map builder/renderer, and the declared-graph loader (51 tests). Dogfooded on this repo: `IJSSensor` (fan-in 10), `IJSAggregator` (7), `IJSDashboardCore`/`IJSRefiner` (3) surface as the central-but-unoriented modules. Design proposals `02_IMPLEMENTATION_PLANS/PROPOSALS/LegibilityAnalyzer.md` and `DashboardModuleOrientation.md`.
- **TestRunner — deliberate stress mode for timing-tagged tests (new)**: Rule 3 (final) of the Concurrency Gate Tightening proposal. Flip detection (Rule 2) is *passive* — it waits for a race to surface across commits; stress mode *provokes* one. Tests carrying a `// TIMING:` comment are self-identifying stress candidates (teardown-liveness bounds, reconnect budgets, phase-sync). When `stress.runs > 1`, TestRunner scans `Tests/` for the marker (`TimingTestScanner`, SwiftSyntax-based so a `// TIMING:` inside a string literal or a trailing body comment does **not** tag anything — the accidental version of this, parallel package gates saturating cores, is what caught the original harbor race, now made deliberate), re-runs *only* the tagged tests N times — optionally under a background CPU-contention harness sized to `cores − 1` — and flags any test that was **not unanimous across the identical runs** (`stressFlips`). Since every run shares one commit + source, a non-unanimous outcome is a *definitive* race (stronger than a cross-commit flip); the `test.stress-flip` diagnostic carries the pass/fail tally. Per-release / nightly cadence: `runs: 1` (default) is a zero-overhead no-op, and no tagged tests → a single `.note`, no extra runs. New `StressTestConfig` (`runs`/`contention`/`strict`/`marker`). +14 tests (marker scanner: Swift Testing + XCTest tagging, string-literal and body-comment exclusion, non-test exclusion, multiple, custom marker; intra-batch analysis: unanimous-pass/‑fail non-flips, mixed flip with tally, isolation, <2-roster guard; diagnostic severity + framing). Design proposal `02_IMPLEMENTATION_PLANS/PROPOSALS/ConcurrencyGateTightening.md` — all three rules now landed.
- **TestRunner — test-outcome flip detector (new)**: Rule 2 of the Concurrency Gate Tightening proposal, and the highest-leverage of the three. The gate runs the suite on every commit but each run is otherwise memoryless — it can't tell "passed last time, fails now, no source change" from "always fails." The detector persists a per-package roster after each `test` run (`.build/quality-gate-cache/test-outcomes/`, mirroring `ResultCache`'s corruption-safe/best-effort posture) and, on the next run, flags any test whose pass/fail outcome **flipped while the package fingerprint is unchanged** — scheduler-dependent behavior, not a code change. This is exactly the class of race the harbor stop-vs-completed bug was: the 2-consecutive-clean-runs flake policy correctly passed it (it *was* clean twice), but a single flip against a byte-identical package is the alarm. The `test.outcome-flip` diagnostic names both commits so the regression window is bounded, and is framed "scheduler-dependent behavior detected — find the window" rather than "flaky test." Pieces: `TestRunner.parseTestRoster` (full pass/fail roster — Swift Testing *and* XCTest — where the old parser extracted only failures); `TestOutcome`/`TestRunRecord`/`FlipDetector`/`TestOutcomeStore` in QualityGateCore; wired into `TestRunner.check` behind `FlipDetectorConfig` (`enabled` default true, `strict` raises a flip from `.warning` to `.error`). A changed package fingerprint suppresses flips (an outcome change is then expected); an empty roster (build failure → no tests ran) never overwrites the stored history; all state IO is best-effort. +23 tests (flip detection incl. both directions, package-change suppression, suite-scoped keys, Codable round-trip; roster parsing for both frameworks incl. Suite/started/issue-line exclusion; store round-trip/corruption/overwrite/isolation; diagnostic severity + framing; orchestration incl. the empty-roster guard). Design proposal `02_IMPLEMENTATION_PLANS/PROPOSALS/ConcurrencyGateTightening.md` (Rule 3 — timing-tagged stress mode — remains a follow-up).
- **ConcurrencyAuditor — `cancellation-checkpoint-after-loop` (new rule)**: flags a `for await` / `for try await` loop, inside a function that already treats cancellation as semantic (uses `Task.checkCancellation()` or `Task.isCancelled`), that is followed by exit-reason-dependent code with **no** post-loop cancellation check. Motivated by a real production race in `harbor`: a user-initiated *stop* was mislabeled a *completed* session because a cancelled `for try await` on an `AsyncThrowingStream` **ends quietly** (the iterator returns `nil`) rather than throwing `CancellationError` — a third loop-exit path the author never specified — so the post-loop `session.markCompleted()` ran on the cancelled path too. The defect survived Design-First TDD and 3+ green gate cycles and only surfaced when parallel package gates accidentally stress-loaded the scheduler. Detection is **AST-based** (SwiftSyntax), not regex: it requires knowing the enclosing-function body boundary, walking the loop's following siblings in control-flow order (skipping `defer`), and distinguishing a real `Task.checkCancellation` call / `Task.isCancelled` read from the same words in a string or comment. A `guard !Task.isCancelled`, `if Task.isCancelled`, or `try Task.checkCancellation()` immediately after the loop satisfies the rule; scoping to functions that already use a checkpoint keeps false positives near zero. Escape hatch: `// concurrency:exempt` on the loop line (recorded as a `DiagnosticOverride`). Severity is `.warning` by default, `.error` under `ConcurrencyAuditorConfig.cancellationCheckpointStrict`. +10 tests (the harbor shape, `isCancelled` variant, `defer`-before-dependent-code, checked/guard-checked tails, no-checkpoint-function control, plain-`for` control, defer-only tail, exempt marker, default severity). Design proposal in `02_IMPLEMENTATION_PLANS/PROPOSALS/ConcurrencyGateTightening.md` (Rule 1 of 3; the test-outcome flip detector and timing-tagged stress mode are follow-ups).
- **Dashboard group detail — navigation fix, richer member table, group status block**: three fixes from field notes. **(1) Navigation:** `Enter` on a group member opened a *blank window* — the handler mapped the member to a portfolio row via `visibleRows`, but a collapsed group has no such row, so `selectedIndex` stayed on the group row and the detail view resolved a `nil` subject. Fixed with an explicit `DashboardState.detailProjectID` set on every drill-in (portfolio and group); the app resolves project detail from it. `→`/`Enter` now open the selected member's Project Detail, `←` backs out to the portfolio, and a click on a member row selects + opens it. Also fixed a latent order mismatch (the view lists members sorted by projectID while the handler indexed portfolio-sort order, so the highlighted row could open a different project). **(2) Member table:** columns now align to their headers and add **Status** (`ok`/`!!`), **Runs**, **Overrides**, and **Trajectory** (direction + arrow, plus a `z<score>` suffix when the member has a significant anomaly — `StatisticalAnomaly.scope` is the project ID). **(3) Group status block:** a derived Tier (inferred from member tiers) / Quality Score (mean member weighted score, else aggregate pass rate) / Trajectory + Validity, computed by a new pure `GroupInsights` helper (IJSDashboardCore) via OLS over the group's daily snapshots — the pulse pipeline has no native group-level tier/score/trajectory. Design proposal in `02_IMPLEMENTATION_PLANS/PROPOSALS/GroupDetailRedesign.md`. +25 tests (`GroupInsightsTests`, group-drill-in state tests incl. the collapsed-group regression and click hit-testing, member-column and status-block view tests, header-line drift guard). Consistency column was scoped out — no per-project data source without new run-metadata aggregation. Member names middle-elide via `ANSIStringMetrics.elideMiddle` (matching the portfolio list) so both the head and the identity-bearing camel-case suffix survive tight columns (`BioFeedba…Core`).
- **Dashboard project detail — two tabs + arrow/mouse navigation**: the four detail tabs (Overview, Checkers, Trends, Status) are consolidated to **two** — a single scrollable **Summary** page stacking the former Overview stats, the Trends sparkline, and the Status/tier-override sections as titled blocks (`── Trends ──`, `── Status ──`), plus the standalone **Checkers** list. Tab switching moved off `Tab`/`Shift-Tab` (removed) to **`←`/`→` (clamped, no wrap)** and a **left-click on a tab label**; `↑`/`↓` still scroll, `Enter` activates the tier picker from the Summary tab, `Esc` goes back. A new `DetailTabBar` helper is the single source of truth for tab-bar geometry, so the drawn labels and the clickable column ranges cannot drift (`ProjectDetailTUIView.renderTabBar` and `DashboardState`'s click hit-test both derive from it, keyed off `DetailTab.label`). Motivated by field notes: three low-density tabs forced needless cycling, and the tab bar was keyboard-only. Design proposal in `02_IMPLEMENTATION_PLANS/PROPOSALS/DashboardDetailTabErgonomics.md`. Tests: `DetailTab.allCases == [.summary, .checkers]`, clamped arrow switching, click-to-activate (incl. under scroll offset), tier picker on Summary, `DetailTabBar` geometry, and a tab-bar-line drift guard; existing four-tab tests updated to the two-tab model.
- **`deploy-local.sh` — stamp the build**: the CLI deploy path now regenerates the tracked `BuildStamp.swift` placeholder with the deployed commit + build time before `swift build`, then restores the placeholder on exit so the working tree stays clean. `quality-gate build-info` after a `deploy-local.sh` install now reflects the actual deployed commit instead of a stale one (`make build` already stamped; the script did not).
- **Result cache — invalidate on binary change (gate identity now reads the real executable)**: `gateIdentityHash` folds in the running executable's size+mtime so a rebuild/deploy invalidates every cached result — but the CLI passed `CommandLine.arguments.first`, which for a `PATH` invocation is the bare name `"quality-gate"` (a relative path `FileManager.attributesOfItem` can't stat). So the hash silently collapsed to its missing-file sentinel and **never changed when the binary was replaced**: after installing a new gate, index-backed checkers (`unreachable`, `complexity`, `recursion`, `concurrency`, `doc-coverage`) kept serving results computed by the *old* binary until the cache was cleared (observed live: a freshly-fixed `unreachable` checker still reported the pre-fix failure from cache; `--no-cache` recomputed and passed). New `CheckerFingerprint.runningExecutablePath()` resolves the real path via `Bundle.main.executablePath` (`_NSGetExecutablePath` / `/proc/self/exe`), falling back to `argv[0]`; the CLI now feeds that to `gateIdentityHash`. Verified: bare-name invocation resolves to the absolute install path, so size+mtime discriminate as designed. +5 tests (path resolves to an existing absolute file; identity differs by size, by toolchain, and from the missing-path sentinel).
- **ReleaseReadinessAuditor — accepts monorepo `Project@vX.Y.Z` tags**: `normalizeVersion` now strips a leading `Project@` scope prefix (everything up to and including the last `@`) before the existing `v`/`V` strip, so a tag like `GameApp@v0.1.0` normalizes to the bare `0.1.0` that `parseLatestChangelogVersion` already extracts from a `## [GameApp@v0.1.0]` heading. Previously repos using the `Project@v` tag convention could **never** pass `release-untagged-version` no matter how often they tagged — the tag normalized to itself and never equalled the bare changelog semver. Plain (`v1.2.0`) and bare (`1.0.0`) forms are unaffected; the change is strictly more permissive. +6 tests (prefixed-tag normalization, mixed-convention parity).
- **UnreachableCodeAuditor — skips the cross-module pass on a stale index (no more false positives from line drift)**: when the located index store is older than the newest source file, the reachability pass is now skipped (a `.note` points the user at a rebuild / `--auto-build-xcode`) instead of running against drifted line numbers and emitting `.error` findings. A stale index records each symbol at its *old* line; once source above it shifts — e.g. wrapping `import os` in `#if canImport(os)` adds two lines — every symbol below reports at the wrong line, so `// LIVE:` exemption matching misses and live symbols look dead. Real case: harbor flagged a `// LIVE:`-marked `Phase.discovery(progress:)` purely because its Xcode index predated an `import os` guard commit. Treating a stale store like a missing one keeps the gate from failing on data it can't trust; the syntactic pass still runs. New `shouldRunCrossModule(located:)` gate + a fresh-index regression test (real dead code and trailing-`// LIVE:` enum cases still handled correctly). +2 tests.
- **UnreachableCodeAuditor — honors `vendorPaths`**: files under `configuration.vendorPaths` are now excluded from **both** the syntactic and cross-module passes (folded into the effective exclude set alongside `excludePatterns`). Previously a project could declare a vendored third-party tree (e.g. `polar-ble-sdk`) as `vendorPaths`, yet the unreachable checker still scanned it and failed the gate on dead code the project doesn't own. The cross-module (index-backed) pass needed a second fix: its reachability loop iterates *every* indexed symbol, so emitted `unreachable.cross_module.*` diagnostics are now filtered by the exclude set at the return choke point (the file walk alone doesn't reach them). `SourceWalker.isExcluded(path:patterns:)` is exposed so both passes share one substring rule. +4 tests (syntactic: vendored dead code excluded, first-party still reported; cross-module: a vendored file's finding dropped while non-vendored findings remain; `isExcluded` matching). Verified end-to-end on a real workspace: 1064 vendored-SDK cross-module findings → 0.
- **TemporalDeterminismAuditor — bans wall-clock nondeterminism (new checker)**: the temporal analog of `StochasticDeterminismAuditor`. Motivated by a real portfolio regression: a simulation source (`SimulationDevice`) stamped every emitted sample with `ContinuousClock.now`, so under a `Task.sleep` loop the inter-sample spacing tracked scheduler jitter instead of the intended RR interval — making a downstream test flaky. Crucially the bug was in *production*, not the test, so the auditor scans both `Sources/` and `Tests/`. Two rules (both `warning`): `temporal-simulated-wall-clock` — a wall-clock read (`ContinuousClock.now`, `Date()`, `DispatchTime.now()`, `CFAbsoluteTimeGetCurrent()`, …) stamped as a timestamp value (a labeled arg like `timestamp:`/`at:`, or an assignment to a `*time*`/`*date*` property) **inside a simulation/synthetic/mock/fake/stub type** — scoped to simulated-source names so a real hardware device stamping `.now` is not flagged; and `temporal-wall-clock-assertion` — a test assertion (`#expect`/`#require`/`XCTAssertLessThan`-family) comparing *measured elapsed wall-clock time* (a clock delta, `.timeIntervalSince*`, `start.duration(to:)`, or a var bound to one) against a numeric threshold, which flakes under load. Escape hatches: per-line `// temporal:exempt` (both rules, recorded as a `DiagnosticOverride`), `// TIMING:` to mark an intentional wall-clock perf test, and config `exemptTypes`/`exemptFunctions`/`exemptFiles`. +15 tests (must-flag / must-not-flag for both rules, incl. the exact `SimulationDevice` and perf-benchmark shapes, plus exemptions). Design proposal in `02_IMPLEMENTATION_PLANS/PROPOSALS/TemporalDeterminismAuditor.md`.
- **`--no-index-build` — build-free index checkers for portfolio sweeps**: new flag (and `QG_NO_INDEX_BUILD` env) that forbids the gate from *compiling* a project to produce an index store. Index-backed checkers (`recursion`, `concurrency`, `unreachable`, `complexity`, `doc-coverage`) reuse an existing store (swiftbuild's `.build/out` or a prior index-build) when present, and otherwise **degrade to AST-only** analysis rather than triggering a build. Motivated by a real thrashing loop: a portfolio dashboard ran `quality-gate --check all` across ~100 projects every 2 hours, and because `--check all` includes index checkers (which need a compiled index), it cold-built every project whose `.build` had been deleted for disk space — refilling the drive and saturating the machine. With `--no-index-build`, a sweep runs fast and never compiles: proven end-to-end on an unbuilt package, `--check recursion --no-index-build` **passes in 0.23 s and creates no `.build/out`, no `index-build`, no compile artifacts**. `StoreLocator.ensureFresh` throws the new `Error.indexBuildSkipped` at the point a compile would be required; the checkers already catch an index-pass failure and fall back to their name-based/AST pass, so the flag needs no per-checker changes. +2 tests (throws-without-building when no store; still reuses a present store under the flag). The Xcode auto-build path remains separately gated by `--auto-build-xcode`.
- **Single-build index store — reuse swiftbuild's `.build/out` (kills the double-compile)**: `StoreLocator.ensureFresh` now reuses the index store that Swift 6.4+ SwiftPM (the `swiftbuild`/XCBuild default) index-while-builds to `.build/out/v5` during the *normal* build, instead of always running a separate `--build-system native` compile into `.build/index-build`. When that store exists and is current relative to `Sources`, the index checkers query it directly — **zero extra compile**. Previously every gate run that touched an index checker paid a full second build of the whole module graph (~230 s cold on this package); with local edits auto-rebuilt by the on-save hook, `.build/out` is already fresh at commit time, so the pre-commit gate no longer double-compiles. Proven end-to-end: with `.build/index-build` deleted, `--check recursion` completes without recreating it (uses `.build/out`), and `IndexStoreDB` opens `.build/out` and returns real symbols for first-party sources. Native toolchains (< 6.4, e.g. the 6.3.3 server) do **not** index without `-index-store-path` — confirmed by probe — so `.build/out` is absent there and the existing locked native index-build remains the fallback, unchanged. New `StoreLocator.freshSwiftbuildStore` (returns `.build/out` only when present, non-empty, and not stale); +4 fixture unit tests (absent/fresh/stale/empty) and +1 real-store queryability probe. This also retires the "double builds in CI" pressure that motivated the earlier `--build-system native` workaround.
- **Dashboard: middle-elide the Project/module column and group headers**: tight columns previously right-clipped names, so sibling modules collapsed to the same string (`BioReadoutsKitCore` / `UI` / `Tests` all shown as `BioReadoutsKit`) and a long group name could swallow its own ` (N)` member count. Project rows now elide via `ANSIStringMetrics.elideMiddle` (SwiftCLIKit **1.2.0**), preserving both the head and the identity-bearing camel-case suffix (`BioFeedba…Core`, `BioFeedback…UI`, `BioFeedb…Tests`); group headers elide **only** the name while always keeping the disclosure arrow and the ` (N)` count. Names that already fit are untouched — no gratuitous ellipses. Bumps the `SwiftCLIKit` dependency `from: 1.0.1` → `1.2.0`; +2 `TUIViewTests` (long name elides with arrow/count/suffix intact; short name unchanged).
- **Incremental result cache — all five index checkers opted in + config-salt safety fix (Lever 2, stage 3)**: the remaining cross-module index checkers — **`recursion`, `concurrency`, `unreachable`, `doc-coverage`** — now cache alongside `complexity`, each keyed by the whole source tree via `SourceCacheInputs.wholeSource`. The earlier "gated on memoizing per-file content hashes" caveat was **dropped**: measured, hashing the ~361 `Sources`/`Tests` files is ~1 s in a release binary against the ~50 s these checkers cost, so memoization buys nothing and adds a shared-mutable-state footgun — not worth it. **Safety fix (closes a latent silent-pass hole in the shipped `complexity` opt-in):** `wholeSource` now folds a digest of the *entire* `Configuration` (`JSONEncoder` with `.sortedKeys`, via new `CheckerFingerprint.digest(of:)`) into the cache salt, so **any** config change — a threshold, a feature flag, an exclude pattern — invalidates the cached result. Before this, a checker whose behavior depends on config (e.g. a complexity threshold) could serve a stale pass after the threshold tightened. Verified end-to-end: `recursion` run twice on unchanged source is a confirmed cache **hit** (entry mtime unmoved, analysis skipped); the residual warm-run time is the shared index-store refresh (Lever 1.5), amortized once across all five checkers in a real `--check all`. `SourceCacheInputs.wholeSource` signature changed to take `configuration:` (was `excludePatterns:`); test updated. A future lever could skip the index refresh entirely when every index checker is a cache hit — noted, not implemented.
- **Incremental result cache — activated (Lever 2, stage 2)**: the CLI now enables the cache (`--no-cache` disables it) and passes a gate-identity key — the executable's size+mtime plus the active toolchain version (`CheckerFingerprint.gateIdentityHash`) — so a gate rebuild or compiler change invalidates every entry. First checker opted in: **`complexity`**, whose cross-module result depends on the whole source tree; it caches keyed by all `Sources`/`Tests` `.swift` + `Package.swift`/`Package.resolved` via `SourceCacheInputs.wholeSource` — scoped to the project's source dirs, **not** `projectRoot` (which descends into `.build`'s 8,700+ dependency files and made the fingerprint ruinously slow; a dependency change is captured via `Package.resolved`). Verified end-to-end on the debug binary: an unchanged-source re-run is a cache **hit** that skips complexity's analysis (122 s → 57 s of which is debug-binary baseline), and `--no-cache` re-runs it. +1 regression test guarding the `.build`-exclusion. Opting in the other index checkers is a follow-up gated on memoizing per-file content hashes (otherwise each opted-in checker re-hashes the source tree).
- **Index-build lock (multi-session safety)**: `StoreLocator.ensureFresh` serializes concurrent index builds with an exclusive `flock(2)` advisory lock plus double-checked freshness — the first caller builds the store under the lock; concurrent callers (e.g. two `quality-gate` runs in one checkout) block, then re-evaluate and skip a redundant, racy rebuild once a peer produced the store. Without this, two `swift build` runs wrote the same store at once and a reader saw an empty/partial index (the intermittent cross-module-checker flake), which under load escalated to gate processes **deadlocking** (observed: four gates hung 1–47 min at 0% CPU during a concurrent dashboard session). Fast path (already-fresh) takes no lock. 2 new tests (re-acquire; 8-worker serialization proof, peak == 1). Git worktrees remain the general fix — see `Tools/HANDOFFS/multi-session-coordination.md`.
- **Incremental result cache — harness (gate speed, Lever 2, stage 1)**: infrastructure for skipping a checker when its inputs are unchanged, built on a strict safety property — a checker's result is a deterministic function of its inputs, so reusing a result only when the checker's *complete* input set is byte-identical can never produce a false pass. `CheckerFingerprint` computes a SHA-256 digest (via `swift-crypto`, chosen over CryptoKit for cross-platform/Linux capability) over the checker id, the gate binary hash, a salt (e.g. a config slice), and each input file's path + content hash (order-independent; a deleted file folds in an absent sentinel). `ResultCache` stores/loads `CheckResult`s on disk under `.build/quality-gate-cache/`, corruption-safe (a bad entry is a miss, a write failure never fails the gate). Pure infrastructure; 10 tests covering the digest-stability and corruption-safety guarantees. **Stage 2 plumbing** now also landed (still dormant): a `QualityChecker.cacheInputs(configuration:)` protocol hook (default `nil` = not cacheable, runs every time), and `CheckerRunner` cache integration behind a `useCache` flag (default off) that consults the cache only for opted-in checkers and stores the RAW result (so overrides are never baked in). 5 more tests prove the runner behavior: unchanged input → runs once (cache hit); changed input → re-runs; `cacheInputs == nil` → always runs; `useCache == false` → bypasses; a cached failure still surfaces as failing. **No checker opts in and the CLI does not enable `useCache`, so gate behavior is still unchanged.** Remaining (final, behavior-changing) step: CLI wiring (gate hash + `--no-cache`) and conservative per-checker opt-in (doc-lint, dependency-audit).
- **Shared index session (gate speed, Lever 1.5)**: the five index-dependent checkers (`complexity`, `recursion`, `concurrency`, `unreachable`-adjacent `doc-coverage`, `memory-lifecycle`) each independently opened the *same* index store — loading `libIndexStore.dylib`, building a temp `IndexStoreDB`, and polling every unit — so when Lever 1 ran them concurrently the redundant opens serialized, capping the full parallel-safe set at 1.8×. New `SharedIndexStore` (backed by a `KeyedAsyncCache` actor that deduplicates concurrent construction) opens each store **once** and shares the read-only `IndexStoreDB` (already `@unchecked Sendable`) across all checkers. Measured (release, quiet machine): parallel-safe wall **40.9 s → 20.5 s**, now **4.6× of a 5.35× ceiling** (~86% parallel efficiency, up from ~43%). Confirms concurrent *queries* on one `IndexStoreDB` do not meaningfully serialize — the redundant opens were the whole bottleneck. The 5 checker helpers became `async`; 3 new `KeyedAsyncCache` tests (incl. a 20-concurrent-→-1-construction dedup proof); all index-checker tests green.
- **Index-store production restored under Swift 6.4 (`swiftbuild` default)**: Swift 6.4's SwiftPM changed the default `--build-system` to `swiftbuild` (the integrated XCBuild engine), which does **not** honor `-Xswiftc -index-store-path` — it emits no queryable index store. This silently broke every cross-module index checker (`unreachable`, `complexity`, `recursion`, `concurrency`, `doc-coverage`): a freshly built fixture index had **0 units / 0 records**, so cross-module dead-code detection found no symbols (5 `UnreachableCodeAuditor` tests failed). Presented as "worked for a week, broke just now" because the previously cached index (built by the older `native` system) was only now regenerated. `StoreLocator.build` now forces `--build-system native` (108 units / 1982 records restored; `native` is deprecated — follow-up: adopt the swiftbuild index mechanism before removal). Separately, `IndexStoreSession.findLibIndexStore` now resolves `libIndexStore.dylib` from the **active** toolchain (`xcode-select`) instead of preferring a hardcoded `/Applications/Xcode.app` path (missing on Xcode-beta-only machines, where it fell back to a mismatched Command Line Tools library), and fixes a `usr/usr/lib` path bug in the `xcrun` fallback.
- **Parallel checker execution (gate speed, Lever 1)**: the CLI ran its ~28 checkers strictly sequentially, so wall-time was the sum of every checker (profiled: 106 s summed vs. a 28 s slowest single checker). New `CheckerRunner` (QualityGateCore) runs checkers in a bounded `withTaskGroup` (concurrency = active processor count) and returns results in checker order. Checkers are partitioned by a new `QualityChecker.isParallelSafe` property (default `true`): checkers that spawn `swift build`/`swift test` and lock the SwiftPM `.build` directory — `build`, `test`, `xcode-build` — plus `disk-clean` (which deletes `.build`) run **sequentially**, outside the group; the pure AST/file checkers run concurrently. This partition is required for correctness: naive parallelism contends on the `.build` lock and measured *slower* (492 s). Same checks, same diagnostics, same pass/fail — 10 new tests including concurrency and isolation proofs. `continueOnFailure` semantics preserved (a failing sequential checker skips the parallel phase; a failing parallel checker cancels the group). Measured (release binary): the 20 pure-AST checkers hit **2.2×** (19.0 s → 8.8 s, near the 2.5× ceiling set by the slowest single checker); the full parallel-safe set is **1.8×** (72.9 s → 40.9 s). The remaining headroom is the index-dependent checkers (`complexity`, `recursion`, `concurrency`, `unreachable`, `doc-coverage`) serializing on the shared `libIndexStore` — a follow-up (shared/concurrent index session) tracked separately.
- **ReleaseReadinessAuditor**: corrected the version/tag hygiene invariant. Two new rules — `release-untagged-version` (error): the latest *documented* CHANGELOG version must have a matching git tag; and `release-unresolvable-dependency` (error): every README-advertised `from:` / `.exact(` dependency version must resolve to an existing tag. Previously the auditor only checked whether the newest tag was *mentioned* in the CHANGELOG (a substring test, wrong direction), so a CHANGELOG racing ahead of its tags — the most common release-hygiene failure — went undetected. Adds pure, unit-tested functions (`parseLatestChangelogVersion`, `checkVersionTagParity`, `parseReadmeDependencyVersions`, `checkDependencyVersionsResolvable`) with 22 new tests, and two opt-out config flags (`checkVersionTagParity`, `checkDependencyResolvability`), both default-on. Uses the `[Unreleased]` convention: pending work sits here (skipped by the tag-parity check) and is promoted to a version heading when tagged.

## 2.0.1

- Dashboard TUI: removed the left/right vertical border edges (`│`) from every view (portfolio, project detail, group detail, pulse sections). Selecting and copying multi-line content — the weekly narrative especially — no longer drags box-drawing pipes into the clipboard, so narratives paste as clean shareable text. Visual ordering is preserved by full-width horizontal section rules and a titled top rule (`── IJS Portfolio Dashboard ──…`) instead of a four-sided box. Chrome logic centralized in `DashboardChrome` (`titleRule` / `sectionRule` / `contentRow`), collapsing four duplicated `boxRow` helpers into one.
- HIGAuditor context-menus rule: no longer false-positives on `List { ... }` views whose rows are delegated to extracted `@ViewBuilder` computed properties (a common SwiftUI pattern the AST visitor could not follow into) or on static Lists with no repeating items. The rule now fires only on Lists that actually produce rows — data-driven (`List(items) { ... }`) or containing a direct `ForEach` — matching its documented "List/ForEach items" intent. Genuine inline misses are still flagged.
- Checker selection: `disk-clean` (a destructive maintenance task that deletes `.build/` and runs `git gc`) is now opt-in — excluded from `--check all` unless explicitly named (`--check all --check disk-clean` or `--check disk-clean`). Previously `--check all` silently wiped the build cache and index store mid-gate, which made consecutive runs non-reproducible and spuriously errored index-store-dependent checkers. Selection logic extracted to `CheckerSelection` (QualityGateCore) with unit tests.
- Self-compliance: brought the tool's own source into compliance with the logging Rule 8 (`logging.unguarded-os-import`) added in 2.0.0 by wrapping every `import os` in `#if canImport(os) ... #endif` (62 files). The package targets macOS only, so this is a no-op at build time; it keeps the tool honest against its own checker. Also refreshed MASTER_PLAN test counts / auditor inventory to clear `status` drift.

## 2.0.0

- ComplexityAnalyzer Pass 2: cross-module cognitive complexity amplification via IndexStoreDB call graph resolution, 3x loop multiplier, cycle-safe visited set
- DocCoverageChecker Pass 2: inherited documentation detection from protocol requirements, usage-priority ranking by reference count, adjusted effective coverage reporting
- MemoryLifecycleGuard Pass 2: cross-file task cancellation, delegate retention detection, stream termination analysis, stale exemption cleanup
- DependencyAuditor: replaced all 6 NSRegularExpression patterns with SwiftSyntax AST parsing (ManifestParser + ImportVisitor); each manifest parsed once instead of 3x
- XcodeReporter: Xcode Build Phase integration with `--format xcode` output
- Configuration: DocCoverageConfig, MemoryLifecycleConfig.useIndexStore, ComplexityAnalyzerConfig cross-module fields
- CrossModuleCallEdge model, FunctionComplexityRecord amplified complexity fields, ComplexityBasis cross-module case
- All Pass 2 modules degrade gracefully when index store is unavailable
- 1662 tests across 211 suites, quality gate 0/0

## 1.2.0

- IndexStoreInfra shared module: ProjectKind, StoreLocator, IndexStoreSession, ConformanceQuery, SourceWalker
- RecursionAuditor Pass 2: USR-based call graph with iterative Tarjan SCC, cross-module and protocol witness cycle detection, syntactic base case scanning
- ConcurrencyAuditor Pass 2: cross-file Sendable stored property, isolation crossing, and preconcurrency import analysis (stub queries, pure analysis tested)
- AppIntentsAuditor: opt-in checker for App Intents readiness (entity conformance, parameter wrappers, metadata protocols)
- Configuration: RecursionAuditorConfig.useIndexStore, ConcurrencyAuditorConfig.useIndexStore/trackIsolationDepth
- Iterative Tarjan SCC algorithm handles 1000+ node graphs without stack overflow
- Pass 2 base case scanning reads cycle participant source for guard statements
- DocC articles for IndexStoreInfra and AppIntentsAuditor
- 5 design proposals for checker IndexStoreDB upgrade candidates
- 1556 tests across 205 suites, quality gate 0/0

## 1.1.0

- XcodeBuildChecker, HIGAuditor, ComplexityAnalyzer call-graph amplification
- Institutional Judgment System (IJS) with pulse, telemetry, and consistency scoring
- Anti-gaming mitigants: red-team dissent, conviction flags, minimum-deliberation windows
- IJSDashboardCore module with health timeline and portfolio rendering
- Hallucinated import detection in DependencyAuditor
- Master Plan tracking and status auditing

## 1.0.0

- 23 checkers across correctness, safety, security, documentation, accessibility, and project health
- 853 tests across 74 test files
- Zero-warning self-audit: all checkers pass clean against the quality-gate-swift codebase
- Comprehensive DocC catalogs for all 25 modules
- CLI with `--check all`, `--exclude`, `--strict`, `--continue-on-failure` flags
- JSON, SARIF, and terminal output formats
- `--fix` and `--dry-run` for auto-fixable checkers
- `--bootstrap` for generating initial status documents
- Severity override system: downgrade or upgrade any rule via `.quality-gate.yml`
- `--auto-build-xcode` for IndexStore generation in Xcode projects
- `QualityGateTestKit` module for writing checker tests
- Reusable GitHub Actions workflow for cross-repo adoption
- Security rule staleness workflow with automated issue creation
- Guide document covering vision, design philosophy, architecture, and integration patterns

<!-- generated:changelog-links -->
[Unreleased]: https://github.com/jpurnell/quality-gate-swift/compare/v3.18.0...HEAD
[3.18.0]: https://github.com/jpurnell/quality-gate-swift/compare/v3.17.0...v3.18.0
[3.17.0]: https://github.com/jpurnell/quality-gate-swift/compare/v3.16.0...v3.17.0
[3.16.0]: https://github.com/jpurnell/quality-gate-swift/compare/v3.15.1...v3.16.0
[3.15.1]: https://github.com/jpurnell/quality-gate-swift/compare/v3.15.0...v3.15.1
[3.15.0]: https://github.com/jpurnell/quality-gate-swift/compare/v3.14.1...v3.15.0
[3.14.1]: https://github.com/jpurnell/quality-gate-swift/compare/v3.14.0...v3.14.1
[3.14.0]: https://github.com/jpurnell/quality-gate-swift/compare/v3.13.0...v3.14.0
[3.13.0]: https://github.com/jpurnell/quality-gate-swift/compare/v3.12.0...v3.13.0
[3.12.0]: https://github.com/jpurnell/quality-gate-swift/compare/v3.11.1...v3.12.0
[3.11.1]: https://github.com/jpurnell/quality-gate-swift/compare/v3.11.0...v3.11.1
[3.11.0]: https://github.com/jpurnell/quality-gate-swift/compare/v3.10.0...v3.11.0
[3.10.0]: https://github.com/jpurnell/quality-gate-swift/compare/v3.9.0...v3.10.0
[3.9.0]: https://github.com/jpurnell/quality-gate-swift/compare/v3.8.0...v3.9.0
[3.8.0]: https://github.com/jpurnell/quality-gate-swift/compare/v3.7.0...v3.8.0
[3.7.0]: https://github.com/jpurnell/quality-gate-swift/compare/v3.6.0...v3.7.0
[3.6.0]: https://github.com/jpurnell/quality-gate-swift/compare/v3.5.0...v3.6.0
[3.5.0]: https://github.com/jpurnell/quality-gate-swift/compare/v3.4.0...v3.5.0
[3.4.0]: https://github.com/jpurnell/quality-gate-swift/compare/v3.3.0...v3.4.0
[3.3.0]: https://github.com/jpurnell/quality-gate-swift/compare/v3.2.1...v3.3.0
[3.2.1]: https://github.com/jpurnell/quality-gate-swift/compare/v3.2.0...v3.2.1
[3.2.0]: https://github.com/jpurnell/quality-gate-swift/compare/v3.1.2...v3.2.0
[3.1.2]: https://github.com/jpurnell/quality-gate-swift/compare/v3.1.1...v3.1.2
[3.1.1]: https://github.com/jpurnell/quality-gate-swift/compare/v3.1.0...v3.1.1
[3.1.0]: https://github.com/jpurnell/quality-gate-swift/compare/v3.0.0...v3.1.0
[3.0.0]: https://github.com/jpurnell/quality-gate-swift/compare/v2.0.2...v3.0.0
[2.0.2]: https://github.com/jpurnell/quality-gate-swift/compare/v2026.07.12...v2.0.2
[2026.07.12]: https://github.com/jpurnell/quality-gate-swift/compare/v2026.07.10...v2026.07.12
[2026.07.10]: https://github.com/jpurnell/quality-gate-swift/compare/v2.0.1...v2026.07.10
<!-- /generated:changelog-links -->
