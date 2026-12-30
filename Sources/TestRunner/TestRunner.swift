import Foundation
import IndexStoreInfra
import QualityGateLogging
import QualityGateCore

/// Executes `swift test` with parallel workers and reports results.
///
/// TestRunner runs the Swift test suite and parses the output to extract
/// test failures as structured diagnostics. It supports both Swift Testing
/// and XCTest output formats.
///
/// ## Usage
///
/// ```swift
/// import QualityGateCore
///
/// let config = Configuration()
/// let runner = TestRunner()
/// let result = try await runner.check(configuration: config)
/// ```
///
/// ## Configuration
///
/// Configure via `.quality-gate.yml`:
///
/// ```yaml
/// parallel_workers: 4    # Number of parallel test workers
/// test_filter: "MyTests" # Run only matching tests
/// ```
public struct TestRunner: QualityChecker, Sendable {
    private static let logger = Logger(subsystem: "com.quality-gate", category: "TestRunner")

    /// Unique identifier for this checker.
    public let id = "test"

    /// Human-readable name for this checker.
    public let name = "Test Runner"

    /// One sentence: what this checker finds. The README's description column.
    public let summary = "`swift test` wrapper — parses Swift Testing and XCTest results; flip detector flags scheduler-dependent pass↔fail outcome changes on an unchanged package; optional stress mode re-runs `// TIMING:`-tagged tests to provoke races"

    /// The README section this checker is documented under.
    public let category = CheckerCategory.projectHealth

    /// What this checker's findings are about — see `CheckerKind`.
    public let kind = CheckerKind.code

    /// What this checker leaves behind — see `CheckerEffect`.
    public let effect = CheckerEffect.readOnly

    /// Runs the analysed project's own code — a survey must not include this.
    ///
    /// Correctly `.readOnly`: that property deliberately excludes compilation
    /// output. This is the separate question of whether a stranger's code is
    /// executed, and here it is.
    public let executesProjectCode = true
    /// Spawns `swift test`, which locks the SwiftPM `.build` directory — must run
    /// sequentially, outside the concurrent task group.
    public var isParallelSafe: Bool { false }

    /// What starts `swift test`, reads the clock around it and samples the load after it.
    private let launcher: ToolLauncher

    /// Creates a new TestRunner instance.
    public init() {
        self.init(launcher: .live)
    }

    /// Creates a runner whose tool launches go through `launcher`.
    ///
    /// - Parameter launcher: What starts `swift test`. Replaceable so a test can decide the
    ///   exit code, the elapsed time and the load without running a suite.
    init(launcher: ToolLauncher) {
        self.launcher = launcher
    }

    /// Declares the suite cacheable on the whole source tree.
    ///
    /// A test result is a function of the source that produced it, and **this project already
    /// enforces the invariants that make that true**: `TemporalDeterminismAuditor` forbids
    /// wall-clock nondeterminism and asserting on elapsed time, `StochasticDeterminismAuditor`
    /// forbids unseeded randomness, and no test in the suite constructs a `URLSession`. Caching
    /// here is not a new assumption — it is the one the determinism checkers already police.
    ///
    /// The fingerprint also folds in `gateIdentityHash`: the gate binary's size and mtime plus
    /// the toolchain version, so a rebuild, a redeploy or a compiler change invalidates every
    /// cached result. A suite cannot be replayed across a toolchain it did not run under.
    ///
    /// **A cache hit means the tests did not run.** That is the point and it is worth stating
    /// plainly: this is 358 of the gate's ~490 seconds, and the run it saves is the pre-push
    /// hook immediately after a pre-commit hook that already ran them with nothing changed
    /// between. `--no-cache` forces execution when that is not what you want.
    public func cacheInputs(configuration: Configuration) -> CacheInputs? {
        SourceCacheInputs.wholeSource(
            projectRoot: configuration.resolvedProjectRoot,
            configuration: configuration
        )
    }

    /// Run the test suite.
    ///
    /// Executes `swift test` and parses any test failures.
    public func check(configuration: Configuration) async throws -> CheckResult {
        let startTime = ContinuousClock.now

        let projectRoot = configuration.resolvedProjectRoot.path
        let packagePath = (projectRoot as NSString).appendingPathComponent("Package.swift")
        guard FileManager.default.fileExists(atPath: packagePath) else { // SAFETY: CLI reads Package.swift from cwd; no user-supplied path component
            let duration = ContinuousClock.now - startTime
            return CheckResult(
                checkerId: id,
                status: .skipped,
                diagnostics: [
                    Diagnostic(
                        severity: .note,
                        message: "No Package.swift found; skipping test run.",
                        ruleId: "test-skip"
                    )
                ],
                duration: duration
            )
        }

        let args = testArguments(for: configuration)
        let run = try runSwiftTest(arguments: args, in: projectRoot, configuration: configuration)
        let output = run.output

        var result = Self.createResult(run: run, duration: ContinuousClock.now - startTime)

        // Test-outcome flip detection (scheduler-dependent behavior across runs).
        // Not after an expiry: the roster of a run that was stopped is missing every test it
        // had not reached, and storing it would make the next complete run look like a flip.
        if configuration.flipDetector.enabled && !run.expired {
            result = runFlipDetection(
                on: result,
                output: output,
                projectRoot: projectRoot,
                configuration: configuration,
                startTime: startTime
            )
        }

        // Deliberate stress runs of timing-tagged tests (per-release / nightly).
        if configuration.stress.runs > 1 {
            result = await runStress(
                on: result,
                projectRoot: projectRoot,
                configuration: configuration,
                startTime: startTime
            )
        }

        return result
    }

    /// Re-runs the `// TIMING:`-tagged tests `stress.runs` times (optionally under CPU
    /// contention) and folds any intra-batch flip into `result`. A test that is not
    /// unanimous across the identical runs is a definitive race. No tagged tests → a
    /// `.note`, no runs. Best-effort: a failed stress invocation never crashes the gate.
    private func runStress(
        on result: CheckResult,
        projectRoot: String,
        configuration: Configuration,
        startTime: ContinuousClock.Instant
    ) async -> CheckResult {
        let stress = configuration.stress
        let tagged = Self.timingTests(projectRoot: projectRoot, marker: stress.marker)
        guard !tagged.isEmpty else {
            let note = Diagnostic(
                severity: .note,
                message: "stress mode: no '\(stress.marker)' tagged tests found — nothing to stress",
                ruleId: "test.stress-empty"
            )
            return withAppended([note], to: result, startTime: startTime)
        }

        // One `--filter <name>` per tagged test (swift test ORs multiple filters).
        var filterArgs: [String] = []
        for name in tagged { filterArgs.append(contentsOf: ["--filter", name]) }

        var rosters: [[TestOutcome]] = []
        var failedInvocations = 0
        await Self.withCPUContention(enabled: stress.contention) {
            for _ in 0..<stress.runs {
                do {
                    let run = try self.runSwiftTest(
                        arguments: ["--parallel"] + filterArgs, in: projectRoot,
                        configuration: configuration, recordsDuration: false)
                    // A stress run that was stopped at its budget is not a roster: the tests
                    // it never reached would read as tests that vanished.
                    guard !run.expired else {
                        failedInvocations += 1
                        Self.logger.warning(
                            "stress invocation was stopped at its \(run.budget.seconds, privacy: .public)s budget after \(run.elapsed, privacy: .public)s; that run contributes no roster")
                        continue
                    }
                    rosters.append(TestRosterParser.parse(run.output))
                } catch {
                    failedInvocations += 1
                    Self.logger.warning(
                        "stress invocation failed; that run contributes no roster: \(error.localizedDescription, privacy: .public)")
                }
            }
        }

        // `flips` needs two rosters to compare and returns none below that, so too few
        // successful runs produce zero diagnostics — identical to "ran N times, found no
        // race". Stress mode exists to answer a question, and "could not ask" is not the
        // same answer as "no".
        guard rosters.count >= 2 else {
            let note = Diagnostic(
                severity: .warning,
                message: "stress mode could not run: \(failedInvocations) of \(stress.runs) invocations failed, leaving \(rosters.count) roster(s) — fewer than the two a comparison needs. No race was ruled out.",
                ruleId: "test.stress-unavailable")
            return withAppended([note], to: result, startTime: startTime)
        }

        let flips = StressAnalysis.flips(rosters: rosters)
        var diagnostics = StressAnalysis.diagnostics(for: flips, runs: rosters.count, strict: stress.strict)
        if failedInvocations > 0 {
            // Comparing fewer runs than were asked for is a weaker result, not the one
            // requested, and the count reported alongside a flip should be the count that
            // produced it.
            diagnostics.append(Diagnostic(
                severity: .note,
                message: "stress mode compared \(rosters.count) of \(stress.runs) requested runs; \(failedInvocations) invocation(s) failed",
                ruleId: "test.stress-partial"))
        }
        guard !diagnostics.isEmpty else { return result }
        return withAppended(diagnostics, to: result, startTime: startTime)
    }

    /// Appends `extra` to `result`, recomputing status to `.failed` if any error was added.
    private func withAppended(_ extra: [Diagnostic], to result: CheckResult, startTime: ContinuousClock.Instant) -> CheckResult {
        let merged = result.diagnostics + extra
        let status: CheckResult.Status = merged.contains { $0.severity == .error } ? .failed : result.status
        return CheckResult(
            checkerId: result.checkerId,
            status: status,
            diagnostics: merged,
            duration: ContinuousClock.now - startTime
        )
    }

    /// Unions the `// TIMING:`-tagged test names across every `.swift` file under `Tests/`.
    ///
    /// A test is tagged by the marker above its declaration or by the marker on one of its
    /// assertions; either way it is listed once.
    static func timingTests(projectRoot: String, marker: String) -> [String] {
        let testsDir = (projectRoot as NSString).appendingPathComponent("Tests")
        var names: [String] = []
        var seen: Set<String> = []
        for entry in FileTreeWalker(root: testsDir) {
            guard entry.relativePath.hasSuffix(".swift") else { continue }
            let path = entry.path
            guard let source = SourceFileReader.read(path, checker: "test") else { continue }
            // Two places the marker can be written, and both enrol: above the test function
            // (`TimingTestScanner`), and on a wall-clock assertion inside it, which is where
            // the temporal rule asks for it (`AssertionTimingScanner`).
            let tagged = TimingTestScanner.timingTests(in: source, marker: marker)
                + AssertionTimingScanner.timingTests(in: source, marker: marker)
            for name in tagged where !seen.contains(name) {
                seen.insert(name)
                names.append(name)
            }
        }
        return names
    }

    /// Runs `body` under best-effort background CPU load sized to `cores − 1`, torn down
    /// on exit. A no-op when `enabled` is false.
    static func withCPUContention(enabled: Bool, _ body: () async -> Void) async {
        guard enabled else { await body(); return }
        let flag = ContentionFlag()
        let count = max(1, ProcessInfo.processInfo.activeProcessorCount - 1)
        for _ in 0..<count {
            let thread = Thread {
                while !flag.isStopped { _ = (0..<10_000).reduce(0, +) }
            }
            thread.stackSize = 64 * 1024
            thread.start()
        }
        defer { flag.stop() }
        await body()
    }

    /// Persists this run's roster and folds any scheduler-dependent flips into `result`.
    ///
    /// A flip = a test whose pass/fail outcome changed while the package fingerprint did
    /// not, since the last run. Diagnostics are appended and (in strict mode) the status
    /// is recomputed. An empty roster (e.g. a build failure) never overwrites the stored
    /// history. All state IO is best-effort — the flip detector must never fail the gate.
    private func runFlipDetection(
        on result: CheckResult,
        output: String,
        projectRoot: String,
        configuration: Configuration,
        startTime: ContinuousClock.Instant
    ) -> CheckResult {
        let roster = TestRosterParser.parse(output)
        let rootURL = URL(fileURLWithPath: projectRoot)
        let key = rootURL.lastPathComponent.isEmpty ? "package" : rootURL.lastPathComponent
        let store = TestOutcomeStore.standard(projectRoot: rootURL)
        let previous = store.loadLatest(key: key)

        let (flipDiagnostics, newRecord) = Self.flipDetection(
            roster: roster,
            previous: previous,
            packageFingerprint: Self.packageFingerprint(projectRoot: projectRoot, traits: configuration.traits),
            commit: Self.currentCommit(projectRoot: projectRoot),
            loadProxy: configuration.parallelWorkers ?? ProcessInfo.processInfo.activeProcessorCount,
            strict: configuration.flipDetector.strict
        )

        if let newRecord {
            store.storeLatest(newRecord, key: key)
        }
        guard !flipDiagnostics.isEmpty else { return result }

        let merged = result.diagnostics + flipDiagnostics
        // A strict flip is an error → the gate must fail even if the suite itself passed.
        let status: CheckResult.Status = merged.contains { $0.severity == .error } ? .failed : result.status
        return CheckResult(
            checkerId: result.checkerId,
            status: status,
            diagnostics: merged,
            duration: ContinuousClock.now - startTime
        )
    }

    /// Digest of the package's `Sources`/`Tests` `.swift` files plus `Package.swift`.
    /// Two runs with an identical fingerprint are running byte-identical code under test.
    ///
    /// The traits are part of the package as built. A test compiled only under a trait changes
    /// outcome when the trait does, with no source changed — and with the traits outside this
    /// fingerprint that change was a "scheduler-dependent flip", an error under `strict`.
    /// No traits salt nothing, so a fingerprint recorded before `traits:` existed still matches.
    static func packageFingerprint(projectRoot: String, traits: [String]) -> String {
        let root = projectRoot as NSString
        var files: [String] = [root.appendingPathComponent("Package.swift")]
        for subdir in ["Sources", "Tests"] {
            let dir = root.appendingPathComponent(subdir)
            for entry in FileTreeWalker(root: dir) where entry.relativePath.hasSuffix(".swift") {
                files.append(entry.path)
            }
        }
        return CheckerFingerprint.compute(
            checkerId: "test-roster",
            inputs: CacheInputs(files: files, salt: traits.isEmpty ? "" : "traits=" + traits.joined(separator: ",")),
            gateHash: ""
        )
    }

    /// Short HEAD commit hash, or empty when git is unavailable. Best-effort.
    private static func currentCommit(projectRoot: String) -> String {
        // Debug rather than warning: a non-git directory is an expected input here and the
        // hash is metadata. The empty string it returns is indistinguishable from a repo
        // whose HEAD could not be read, which is the part worth recording.
        let output: ProcessRunner.Output
        do {
            output = try ProcessRunner.run(
                "/usr/bin/git",
                arguments: ["rev-parse", "--short", "HEAD"],
                currentDirectory: projectRoot)
        } catch {
            Self.logger.debug(
                "test runner could not read the HEAD commit; flip records will carry no commit: \(error.localizedDescription, privacy: .public)")
            return ""
        }
        guard output.exitCode == 0 else { return "" }
        return output.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Public API for Testing

    /// Test summary information extracted from output.
    public struct TestSummary: Sendable {
        /// Total number of tests executed.
        public let totalTests: Int

        /// Number of tests that failed.
        public let failedTests: Int
    }

    /// Parse test output into diagnostics.
    ///
    /// Supports both Swift Testing and XCTest output formats.
    ///
    /// - Parameter output: The raw output from `swift test`
    /// - Returns: An array of diagnostics for any test failures
    public static func parseTestOutput(_ output: String) -> [Diagnostic] {
        var diagnostics: [Diagnostic] = []

        // Parse Swift Testing format:
        // Test "name" recorded an issue at File.swift:line:column: message
        let swiftTestingPattern = #"Test \"[^\"]+\" recorded an issue at ([^:]+):(\d+):(\d+): (.+)$"#

        do {
            let regex = try NSRegularExpression(pattern: swiftTestingPattern, options: .anchorsMatchLines)
            let range = NSRange(output.startIndex..., in: output)
            let matches = regex.matches(in: output, options: [], range: range)

            for match in matches {
                guard match.numberOfRanges == 5 else { continue }

                let fileRange = Range(match.range(at: 1), in: output)
                let lineRange = Range(match.range(at: 2), in: output)
                let columnRange = Range(match.range(at: 3), in: output)
                let messageRange = Range(match.range(at: 4), in: output)

                guard let fileRange, let lineRange, let columnRange, let messageRange else { continue }

                let file = String(output[fileRange])
                let line = Int(output[lineRange])
                let column = Int(output[columnRange])
                let message = String(output[messageRange])

                diagnostics.append(Diagnostic(
                    severity: .error,
                    message: message,
                    filePath: file,
                    lineNumber: line,
                    columnNumber: column,
                    ruleId: "test-failure"
                ))
            }
        } catch {
            logger.warning("Failed to compile Swift Testing regex: \(error.localizedDescription, privacy: .public)")
        }

        // Parse XCTest format:
        // /path/to/File.swift:line: error: -[TestClass testMethod] : message
        let xcTestPattern = #"^(.+?):(\d+): error: -\[[^\]]+\] : (.+)$"#

        do {
            let regex = try NSRegularExpression(pattern: xcTestPattern, options: .anchorsMatchLines)
            let range = NSRange(output.startIndex..., in: output)
            let matches = regex.matches(in: output, options: [], range: range)

            for match in matches {
                guard match.numberOfRanges == 4 else { continue }

                let fileRange = Range(match.range(at: 1), in: output)
                let lineRange = Range(match.range(at: 2), in: output)
                let messageRange = Range(match.range(at: 3), in: output)

                guard let fileRange, let lineRange, let messageRange else { continue }

                let file = String(output[fileRange])
                let line = Int(output[lineRange])
                let message = String(output[messageRange])

                diagnostics.append(Diagnostic(
                    severity: .error,
                    message: message,
                    filePath: file,
                    lineNumber: line,
                    ruleId: "test-failure"
                ))
            }
        } catch {
            logger.warning("Failed to compile XCTest regex: \(error.localizedDescription, privacy: .public)")
        }

        return diagnostics
    }

    // Roster parsing moved to VigilKit.TestRosterParser (Phase 4 extraction) —
    // the flip detector and stress analysis fingerprint what it produces.

    /// Builds diagnostics for scheduler-dependent outcome flips.
    ///
    /// Each flip is framed as "scheduler-dependent behavior detected — find the window"
    /// rather than "flaky test", and surfaces both commits so the regression window is
    /// bounded. Severity is `.warning` by default, `.error` under `strict`.
    ///
    /// - Parameters:
    ///   - flips: The flips detected by `FlipDetector`.
    ///   - strict: When true, emit `.error` instead of `.warning`.
    /// - Returns: One diagnostic per flip.
    public static func flipDiagnostics(for flips: [TestOutcomeFlip], strict: Bool) -> [Diagnostic] {
        flips.map { flip in
            let direction = "\(flip.previouslyPassed ? "pass" : "fail")→\(flip.nowPassed ? "pass" : "fail")"
            let scope = flip.suite.isEmpty ? flip.test : "\(flip.suite).\(flip.test)"
            return Diagnostic(
                severity: strict ? .error : .warning,
                message: "scheduler-dependent behavior detected: '\(scope)' flipped \(direction) with no change to its package (previous \(flip.previousCommit), current \(flip.currentCommit)) — find the window",
                ruleId: "test.outcome-flip",
                suggestedFix: "The test's package is byte-identical across these two runs, so the flip is a race, not a code change. Reproduce under load and fix the timing window."
            )
        }
    }

    /// Composes roster parsing, flip detection, and diagnostic mapping for one run.
    ///
    /// Returns the flip diagnostics plus the record to persist. When the roster is empty
    /// — e.g. a build failure meant no tests ran — this returns **no** record so the caller
    /// does not overwrite (and lose) the last good roster, and emits no flip diagnostics.
    ///
    /// - Parameters:
    ///   - roster: The parsed per-test outcomes for this run.
    ///   - previous: The last persisted record for this package (nil on first run).
    ///   - packageFingerprint: Digest of the package sources + manifest at run time.
    ///   - commit: Short commit hash at run time.
    ///   - loadProxy: Concurrent worker/gate count at run time.
    ///   - strict: When true, flip diagnostics are `.error` instead of `.warning`.
    /// - Returns: The flip diagnostics and the record to persist (nil to skip persistence).
    public static func flipDetection(
        roster: [TestOutcome],
        previous: TestRunRecord?,
        packageFingerprint: String,
        commit: String,
        loadProxy: Int,
        strict: Bool
    ) -> (diagnostics: [Diagnostic], newRecord: TestRunRecord?) {
        // No tests ran (e.g. compile failure) — do not disturb the stored history.
        guard !roster.isEmpty else { return ([], nil) }

        let current = TestRunRecord(
            packageFingerprint: packageFingerprint,
            commit: commit,
            loadProxy: loadProxy,
            outcomes: roster
        )
        let flips = FlipDetector.flips(previous: previous, current: current)
        return (flipDiagnostics(for: flips, strict: strict), current)
    }

    // StressFlip / stress-flip analysis moved to VigilKit.StressAnalysis
    // (Phase 4 extraction) — orchestration (spawning, contention) stays here.

    /// Parse test summary from output.
    ///
    /// Extracts total test count and failure count from the test run summary line.
    ///
    /// - Parameter output: The raw test output
    /// - Returns: A TestSummary if found, nil otherwise
    public static func parseTestSummary(_ output: String) -> TestSummary? {
        // Swift Testing format: "Test run with X tests [in Y suites] passed/failed [after Z seconds] [with N issues]"
        let passedPattern = #"Test run with (\d+) tests.*passed"#
        let failedPattern = #"Test run with (\d+) tests.*failed.*with (\d+) issues"#
        let failedNoCountPattern = #"Test run with (\d+) tests.*failed"#

        // Try failed with issue count first
        do {
            let regex = try NSRegularExpression(pattern: failedPattern)
            if let match = regex.firstMatch(in: output, range: NSRange(output.startIndex..., in: output)) {
                if let totalRange = Range(match.range(at: 1), in: output),
                   let failedRange = Range(match.range(at: 2), in: output),
                   let total = Int(output[totalRange]),
                   let failed = Int(output[failedRange]) {
                    return TestSummary(totalTests: total, failedTests: failed)
                }
            }
        } catch {
            logger.warning("Failed to compile test summary failed-pattern regex: \(error.localizedDescription, privacy: .public)")
        }

        // Try failed without issue count
        do {
            let regex = try NSRegularExpression(pattern: failedNoCountPattern)
            if let match = regex.firstMatch(in: output, range: NSRange(output.startIndex..., in: output)) {
                if let totalRange = Range(match.range(at: 1), in: output),
                   let total = Int(output[totalRange]) {
                    return TestSummary(totalTests: total, failedTests: 1)
                }
            }
        } catch {
            logger.warning("Failed to compile test summary failed-no-count regex: \(error.localizedDescription, privacy: .public)")
        }

        // Try passed
        do {
            let regex = try NSRegularExpression(pattern: passedPattern)
            if let match = regex.firstMatch(in: output, range: NSRange(output.startIndex..., in: output)) {
                if let totalRange = Range(match.range(at: 1), in: output),
                   let total = Int(output[totalRange]) {
                    return TestSummary(totalTests: total, failedTests: 0)
                }
            }
        } catch {
            logger.warning("Failed to compile test summary passed-pattern regex: \(error.localizedDescription, privacy: .public)")
        }

        return nil
    }

    /// Create a CheckResult from a transcript of `swift test`, without the record of the run.
    ///
    /// For callers that hold output and an exit code only. The budget reported for a
    /// cut-off run is the one the process kernel named in the transcript; the load is not
    /// known. ``createResult(run:duration:)`` is what the checker itself uses.
    ///
    /// - Parameters:
    ///   - output: The raw test output
    ///   - exitCode: The exit code from `swift test`
    ///   - duration: How long the tests took
    /// - Returns: A CheckResult summarizing the test run
    public static func createResult(
        output: String,
        exitCode: Int32,
        duration: Duration
    ) -> CheckResult {
        createResult(
            run: ToolRun(
                transcriptOf: "swift test", checkerId: "test",
                output: output, exitCode: exitCode, elapsed: duration),
            duration: duration)
    }

    /// Create a CheckResult from a run of `swift test`.
    ///
    /// Three outcomes are not a test failure and each says so in its own words: a run
    /// stopped at its budget (`test-timeout`), a run that passed and then could not be signed
    /// (`test-codesign`), and a run that failed without recording a single test failure
    /// (`test-unparsed-failure`) — a build error, a crash, a missing toolchain. The last used
    /// to be `✗ FAILED` over an empty list.
    ///
    /// - Parameters:
    ///   - run: What launching `swift test` produced.
    ///   - duration: How long the checker took.
    /// - Returns: A CheckResult summarizing the test run
    public static func createResult(run: ToolRun, duration: Duration) -> CheckResult {
        let output = run.output
        var diagnostics = parseTestOutput(output)

        let status: CheckResult.Status
        if run.exitCode == 0 {
            status = .passed
        } else if run.expired {
            // Asked before anything else that could excuse a non-zero exit. A run that was
            // terminated has usually printed a "passed" line for whichever bundles finished
            // first, and that line says nothing about the ones that had not started.
            status = .failed
            diagnostics.append(run.expiryDiagnostic())
        } else {
            let hasTestFailures = !diagnostics.isEmpty
            let summary = parseTestSummary(output)
            let allTestsPassed = summary.map { $0.failedTests == 0 } ?? false

            if !hasTestFailures && allTestsPassed && isCodeSigningError(output) {
                status = .passed
                diagnostics.append(Diagnostic(
                    severity: .warning,
                    message: "Ad-hoc code signing failed (tests passed)",
                    ruleId: "test-codesign"
                ))
            } else {
                status = .failed
                // A failure must always say something. `swift test` exits non-zero for a
                // target that does not compile, a crashed test process and a package that
                // does not resolve, and none of those prints a line `parseTestOutput` knows.
                if !hasTestFailures {
                    diagnostics.append(run.unparsedFailureDiagnostic(ruleId: "test-unparsed-failure"))
                }
            }
        }

        return CheckResult(
            checkerId: "test",
            status: status,
            diagnostics: diagnostics,
            duration: duration
        )
    }

    /// True if the toolchain reported that it could not sign a built product.
    ///
    /// Read line by line, and never from a line that reports on a test: a test or suite is
    /// free to be *named* "Passes on codesign failed variant", and this package has one. The
    /// name appearing in the output is not the toolchain failing to sign anything.
    private static func isCodeSigningError(_ output: String) -> Bool {
        output.split(whereSeparator: \.isNewline).contains { line in
            guard line.contains("Code Signing subsystem") || line.contains("codesign failed") else {
                return false
            }
            return !line.contains("Test \"") && !line.contains("Suite \"") && !line.contains("Test Case ")
        }
    }

    /// Generate test arguments based on configuration.
    ///
    /// - Parameter configuration: The project configuration
    /// - Returns: Arguments to pass to `swift test`
    public func testArguments(for configuration: Configuration) -> [String] {
        var args: [String] = []

        // Always use parallel testing
        args.append("--parallel")

        // Apply test filter if specified
        if let filter = configuration.testFilter {
            args.append("--filter")
            args.append(filter)
        }

        return args
    }

    // MARK: - Private Implementation

    /// The environment for the spawned `swift test`, with this run's own control
    /// variables removed — and, with them, the repository git scoped to a hook.
    ///
    /// `QG_NO_INDEX_BUILD` tells `StoreLocator` "do not compile to produce an index;
    /// degrade to AST-only". That is correct for *this* process's checkers — a
    /// portfolio sweep must not rebuild every project. It is wrong for the project's
    /// **test suite**, which is a separate program under test whose fixtures build
    /// their own index stores. Inherited, it makes those fixtures silently
    /// unavailable and every index-backed expectation fail.
    ///
    /// The bug hid for months because it needs a *cold* fixture: with a warm
    /// `.build`, `StoreLocator` finds an existing store and returns before it would
    /// have thrown. Only a clean checkout forces the build that the flag forbids, so
    /// local hooks structurally could not see it — the first self-hosted CI run did.
    ///
    /// Same leak class as `GIT_INDEX_FILE`: a variable scoped to the tool leaking into a
    /// child that is not the tool. That one is removed here too, by
    /// `ChildProcessEnvironment.withoutGitRepositoryScope(_:)` — `swift test` resolves
    /// dependencies with git before it builds, and a project's own tests routinely create
    /// repositories of their own, neither of which should happen inside the repository a
    /// hook happens to be running for.
    static func childEnvironment(from parent: [String: String]) -> [String: String] {
        var environment = ChildProcessEnvironment.withoutGitRepositoryScope(parent)
        environment.removeValue(forKey: "QG_NO_INDEX_BUILD")
        return environment
    }

    /// Runs `swift test` under the checker's budget and records the run.
    ///
    /// The budget is `budgets.test` when the configuration sets one, and otherwise follows
    /// the last successful run recorded for this package.
    ///
    /// - Parameter recordsDuration: Whether a success is recorded as the suite's duration.
    ///   `false` for a stress run, which executes a filtered handful of tests: recording its
    ///   few seconds would size the next whole-suite run against a figure that is not the
    ///   suite's.
    private func runSwiftTest(
        arguments: [String], in root: String, configuration: Configuration,
        recordsDuration: Bool = true
    ) throws -> ToolRun {
        // SAFETY: runs swift test to execute the project's test suite
        let run = try launcher.run(ToolLauncher.Request(
            checkerId: id,
            executable: SwiftExecutable.path(),
            // Here rather than in `testArguments`, because the stress re-runs build their own
            // argument list and reach `swift test` only through this function. A stress run
            // without the suite's traits would rebuild the package without them and re-run
            // tests that were never in the suite it is checking.
            // The solver threshold likewise: `build` compiles with it when a repository opts in,
            // and a `swift test` without it would recompile every product `build` just made.
            arguments: ["test"] + arguments + configuration.build.compilerArguments
                + PackageTraits.arguments(enabling: configuration.traits),
            directory: root,
            environment: Self.childEnvironment(from: ProcessInfo.processInfo.environment),
            budget: CheckerBudget.allowance(for: id, root: root, configuration: configuration)))

        // Recorded only on success. A killed or failing run says nothing about how long the
        // suite takes when it works, and feeding a timeout back in would ratchet the budget
        // up on exactly the runs that should not extend it.
        if run.exitCode == 0 && recordsDuration {
            CheckerBudget.record(run.elapsed, named: id, root: root)
        }
        return run
    }

}

/// Thread-safe stop flag for the best-effort CPU-contention harness.
// Justification: a single Bool guarded by NSLock for cross-thread stop signaling; no data race is possible.
private final class ContentionFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false

    /// Whether the harness has been asked to stop.
    var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    /// Signals every contention thread to exit.
    func stop() {
        lock.lock()
        stopped = true
        lock.unlock()
    }
}
