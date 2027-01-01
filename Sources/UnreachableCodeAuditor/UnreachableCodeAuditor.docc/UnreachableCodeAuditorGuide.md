# UnreachableCodeAuditor Guide

Why dead code matters, how each rule works, and how to handle false positives in a multi-pass reachability analysis.

## Why this auditor exists

Dead code is not a cosmetic problem. It imposes ongoing maintenance cost (every refactor must avoid breaking it, every reviewer must decide whether to touch it), it obscures the actual program surface (new contributors read code that will never execute), and it hides latent bugs (a "dead" path that is reachable under an edge condition you forgot about).

Compilers catch some dead code. The Swift compiler warns on code after an unconditional return in simple cases. But it does not catch private functions never called, constant-condition branches left from debugging, or whole-program dead symbols that lost their last caller three pull requests ago.

UnreachableCodeAuditor fills these gaps with two analysis strategies:

1. **Syntactic pass** -- fast, zero-configuration, no build required. Catches post-terminator statements, constant-condition branches, and unused private symbols within a single file.
2. **Cross-module pass** -- uses IndexStoreDB to build a call graph across the entire project and BFS-walks it from a conservative root set. Catches functions, methods, properties, and enum cases that are structurally unreachable from any entry point.

## Rule walkthrough

### `unreachable.after_terminator`

Code after an unconditional terminator will never execute. The terminator set is: `return`, `throw`, `break`, `continue`, `fatalError()`, `preconditionFailure()`.

```swift
func cleanup() { }

// flagged
func example() -> Int {
    return 42
    print("this never runs")   // unreachable.after_terminator
}

// flagged
func fail() {
    fatalError("done")
    cleanup()                  // unreachable.after_terminator
}

// accepted -- conditional return does not terminate
func example2(_ flag: Bool) -> Int {
    if flag { return 1 }
    return 2
}
```

The auditor flags the first unreachable statement in a block, not every subsequent one. The suggested fix is to remove the unreachable statements or restructure the control flow.

### `unreachable.dead_branch`

A branch guarded by a boolean literal is dead code left from debugging or feature-flag scaffolding that was never cleaned up.

```swift
func doSomething() { }
func doOtherThing() { }
let isDebugMode = ProcessInfo.processInfo.environment["DEBUG"] != nil

// flagged -- then-branch is dead
if false {
    doSomething()              // unreachable.dead_branch
}

// flagged -- else-branch is dead
if true {
    doSomething()
} else {
    doOtherThing()             // unreachable.dead_branch
}

// accepted -- runtime condition
if isDebugMode {
    doSomething()
}
```

The auditor checks only the first condition in an `if` statement. Chained conditions (`if true && someCondition`) are not simplified -- only bare `true`/`false` literals are caught.

### `unreachable.unused_private`

A `private` or `fileprivate` symbol that is never referenced anywhere in the same file is unreachable by definition (no other file can see it).

```swift
// flagged
private func helperThatNobodyCalls() { }   // unreachable.unused_private

// accepted -- referenced elsewhere in the file
private func helper() -> Int { 42 }
let x = helper()

// accepted -- internal visibility (other files can reach it)
func notPrivate() { }
```

This rule fires at warning severity rather than error because it is a single-file heuristic. The symbol might be referenced through a protocol witness or dynamic dispatch path that the syntactic pass cannot see. The cross-module pass covers those cases more precisely.

### `unreachable.cross_module.unreachable_from_entry`

The headline rule. A symbol is flagged when it fails both gates:

1. BFS from the root set does not reach it.
2. The index contains zero reference/call/read/write occurrences of its USR outside its own definition line.

```swift
import SwiftUI

// flagged -- internal function never called from anywhere
func orphanedHelper() -> Int { 42 }   // unreachable.cross_module.unreachable_from_entry

// accepted -- called from a public entry point
public func api() -> Int { reachedHelper() }
func reachedHelper() -> Int { 42 }

// accepted -- protocol witness (overrideOf relation in index)
struct MyView: View {
    var body: some View { Text("hi") }
}
```

The suggested fix is to remove the symbol or mark it with `// LIVE:` if it is invoked dynamically (Objective-C runtime, reflection, external tooling).

### `unreachable.cross_module.skipped` and `unreachable.cross_module.stale`

These are informational notes, not errors. They tell you why the cross-module pass did not run or may have incomplete results.

```
note: Cross-module pass skipped: no index store available.
      (For Xcode projects, build in Xcode first or set
      `unreachableAutoBuildXcode: true`.)

note: Index store at /path/to/DataStore is older than the newest
      source file -- results may be out of date. Build the project
      in Xcode and re-run, or pass `--auto-build-xcode`.
```

The gate never fails purely on these notes. They exist so you know when you are running on syntactic-only results.

### `unreachable.index.age`, `.stale-barrier`, `.unbuilt-targets` and `.source-mismatch`

Every cross-module run says what it read before it says what it found.

```
note: Index built 2026-10-06 14:05:11, 2s newer than the newest source · 67 units.
      16 compiled from source: 10 read, 6 ignored (6 stale, 0 superseded, 0 orphaned).
```

The first sentence is about the store as a whole: its newest unit against the newest source. That alone used to be the whole check, and it is satisfied by a store in which most units are months old -- an index store is added to by every build and pruned by none. The second sentence is the count of units that were examined one by one and set aside: *stale* (the source was edited after the unit was written), *superseded* (a newer unit exists for the same source, module and platform) or *orphaned* (the source is gone). Nothing from an ignored unit is read. The `IndexStoreInfra` guide describes the decision and what it cannot see.

`unreachable.index.stale-barrier` is an error and **replaces** the cross-module findings. It is raised when the newest source is newer than the newest unit, and also -- per file -- when a source in this project has units but none that is current. In the second case the stale unit cannot simply be ignored: it held the only record of what that file references, and without it everything only that file calls would be reported as unreachable. Rebuild with `swift build --build-tests` and re-run.

`unreachable.index.unbuilt-targets` is an error and **replaces** the cross-module findings too. It is raised for an Xcode project or workspace when a file one of its targets compiles has no unit in the store at all -- not a stale one, none. An Xcode index describes only what has been built: build the iOS scheme alone and a Mac-only file was never compiled, so nothing records what it calls, and everything only it calls reads as unreachable. The barrier names the targets (read from each target's Sources phases and synchronized folders; test bundles are left out) and the first few files:

```
error: 4 source files that the targets 'Spinner Mac', 'Spinner TV Top Shelf' compile have never been
       indexed, so reachability could not be determined: MiniPlayerView.swift, OverlayScrollers.swift,
       TranslucentWindow.swift, and 1 more.
```

Build the schemes containing those targets and re-run. A file that no target compiles is not counted: the index owes it nothing. What this cannot see is a file several platforms share whose `#if os(…)` branch for one of them has never been built -- the file has a unit, from the platform that was.

`unreachable.index.source-mismatch` is a note counting findings that were withheld because the recorded line no longer mentions the symbol:

```
note: 1 unreferenced definition the index reports is not written at the recorded line
      in the current source and was not reported: 'obsoleteVersion' at QRCodeError.swift:11.
```

It is the last check before a finding is made, and it should be rare now that stale units are not read. When it appears, the index held a record of code that has changed and the unit census did not catch it.

## The root set in detail

The cross-module pass must know what is "alive by definition" before it can identify what is dead. Getting the root set wrong in either direction produces either false positives (flagging live code) or false negatives (missing dead code). The auditor errs heavily toward false negatives -- if there is any doubt, the symbol is rooted.

**Public/open API in library targets.** A library's exported surface is reachable by any downstream consumer. The auditor queries `swift package describe --type json` (SwiftPM) or uses a suffix heuristic (Xcode) to determine target types. Modules whose type cannot be determined default to `"library"` -- the safe non-flagging default.

What counts as exported is what the compiler exports, which is not only what says `public`. A declaration is part of the surface when it carries `public` or `open` itself, when it is a requirement of a public protocol or a case of a public enum, or when it sits directly in a `public extension` without narrowing its own access -- `public extension View { func padding() … }` exports `padding` with no keyword on it. A member of a type *nested* in such an extension takes that type's own default and is not exported unless it says so, and a function declared inside one of the extension's methods is a local.

**Test targets.** Every symbol in a test target is rooted because the test runner is the implicit entry point. Target type is determined by the SwiftPM manifest or by a `Tests`/`UITests` module-name suffix heuristic.

**Protocol witnesses.** This is the most involved root category. Three mechanisms cover it:

1. IndexStoreDB's `overrideOf`/`baseOf` relations (reliable for user-defined protocols within the same project).
2. The hand-curated `WellKnownWitnesses.curated` set (operators `==`, `<`, etc. and conventional names like `body`).
3. The auto-generated `WellKnownWitnesses.generated` set (1860+ requirement names across 378 Apple framework protocols, extracted from Swift toolchain symbol graphs and regenerated weekly by CI).

**`// LIVE:` exemptions.** The user's escape hatch for any symbol the auditor cannot statically prove is live.

## False positives and how to suppress them

### The `// LIVE:` comment

Place a `// LIVE:` comment on the declaration line or the line immediately above it. The colon is required. Both of these work:

```swift
// LIVE: called via Objective-C runtime
func dynamicHelper() { }

func reflectionHelper() { } // LIVE: reflection target
```

The comment is detected by raw line scanning, not syntax-tree attachment, so it works regardless of surrounding whitespace or other comments on the same line.

### Macro-generated symbols

Symbols generated by Swift macros (`@Observable`, `@Model`, etc.) produce index entries that look like user-written code but cannot be removed. The auditor silently filters these by name pattern:

- Names starting with `_$` (e.g. `_$observationRegistrar`)
- Names starting with `_` followed by a letter (e.g. `_name`, `_id`)
- Names containing `:` without `()` (macro-generated memberwise inits)
- Specific known names like `withMutation(keyPath:_:)` and `access(keyPath:)`

If a macro-generated symbol slips through the filter, file an issue -- the pattern table should be extended rather than worked around with `// LIVE:`.

### Initializers and CodingKeys

Initializers are conservatively rooted because the auditor does not yet model type-level reachability (whether the type itself is instantiated). `CodingKey` enum cases are rooted because the compiler-synthesized `Codable` machinery that calls them is invisible to the index. Neither category should produce false positives.

### When the cross-module pass disagrees with reality

The conservative double-gate (BFS unreachable *and* zero index references) means the cross-module pass will only flag a symbol if both analyses agree it is dead. Common scenarios where the pass might still be wrong:

- **Dynamic dispatch not visible to the index.** Objective-C selectors invoked via `perform(_:)`, `NSInvocation`, or `#selector` where the index does not record a reference. Fix: add `// LIVE:` or ensure `@objc` is present (which roots the symbol automatically).
- **Cross-module references from outside the project.** If another project depends on this one as a package dependency, internal symbols it calls are not in this project's index. Fix: those symbols should be `public` (which roots them) or the downstream project should be included in the analysis root.
- **Stale index store.** If you changed code but did not rebuild, the index reflects the old call graph. The auditor refuses to read it (`unreachable.index.stale-barrier`) rather than report from it. What it cannot detect is listed under *What the freshness check does and does not establish* in the `IndexStoreInfra` guide -- chiefly, it trusts modification times and judges a unit by its main file alone. Fix: rebuild and re-run.

### Project-specific configuration

For Xcode projects that do not have a recent build, set `unreachableAutoBuildXcode: true` in `.quality-gate.yml` (or pass `--auto-build-xcode` on the CLI) to let the auditor drive `xcodebuild build` automatically. This is opt-in because it is slow and has filesystem side effects.

```yaml
# .quality-gate.yml
unreachableAutoBuildXcode: true
xcodeScheme: MyApp           # optional, auto-detected if omitted
xcodeDestination: "generic/platform=iOS"  # optional, defaults to macOS
```

For SwiftPM packages, no configuration is needed -- the auditor builds an isolated index store into `.build/index-build/` automatically.
