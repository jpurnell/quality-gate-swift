import Foundation
import QualityGateCore
import QualityGateLogging
import SwiftDeterminism

/// What one run is asked to do.
public struct MutationRequest: Sendable {
    /// Package-relative Swift source files to mutate.
    public var files: [String]
    /// The scope's name, for the report.
    public var scope: String
    /// Run at most this many new mutants (a seeded sample beyond it); `nil` is no cap.
    public var maxMutants: Int?
    /// Stop starting mutants after this many minutes; `nil` is no cap (a first pass is exhaustive).
    public var maxMinutes: Double?
    /// When there is history and the estimate exceeds this, sample down to fit; `nil` is no cap.
    public var targetMinutes: Double?
    /// The sampling seed.
    public var seed: UInt64

    /// Creates a request.
    public init(files: [String], scope: String, maxMutants: Int? = nil, maxMinutes: Double? = nil,
                targetMinutes: Double? = nil, seed: UInt64 = 42) {
        self.files = files
        self.scope = scope
        self.maxMutants = maxMutants
        self.maxMinutes = maxMinutes
        self.targetMinutes = targetMinutes
        self.seed = seed
    }
}

/// Runs mutants in a scratch clone and writes the report, the result store and the duration history.
///
/// The working tree is read, never written: every edit lands in ``ScratchClone``. The tree's digest is taken before
/// and after, and a difference is reported (it means something else edited the tree while the run was going).
public struct MutationEngine: Sendable {
    private static let logger = Logger(subsystem: "com.quality-gate", category: "MutationEngine")
    let root: String
    let shell: any MutationShell
    let swift: String
    let clock: @Sendable () -> Double

    /// Creates an engine for the package at `root`.
    public init(root: String, shell: any MutationShell = LiveShell(), swift: String = SwiftExecutable.path(),
                clock: @escaping @Sendable () -> Double = { ProcessInfo.processInfo.systemUptime }) {
        self.root = root
        self.shell = shell
        self.swift = swift
        self.clock = clock
    }

    /// Limits for steps that have no history: a cold build of a large package.
    static let coldStepLimit: Double = 3600

    var workDirectory: String { ScratchClone.workDirectory(root: root) }
    var historyPath: String { workDirectory + "/durations.json" }
    var storePath: String { workDirectory + "/results.json" }
    /// Where the latest report is written.
    public var reportPath: String { workDirectory + "/report.json" }

    /// Runs the request.
    public func run(_ request: MutationRequest) -> MutationReport {
        let toolchain = toolchainVersion()
        var report = MutationReport(scope: request.scope, seed: request.seed, toolchain: toolchain)
        report.filesInScope = request.files.sorted()
        guard !request.files.isEmpty else { return report }

        if let refusal = claimWorkDirectory(&report) { return refusal }
        defer { OwnerRecord.release(root: root) }

        let treeFiles = SourceTree.files(root: root, shell: shell)
        let digestBefore = SourceTree.digest(root: root, files: treeFiles)
        let clone = ScratchClone(root: root)
        do {
            try clone.sync(files: treeFiles)
        } catch {
            return refuse(report, reason: "the scratch clone could not be synced: \(error.localizedDescription)")
        }

        let describe = shell.run(swift, ["package", "describe", "--type", "json"], in: clone.path, timeout: 600)
        guard describe.exitCode == 0, let targets = try? PackageTargets(describeJSON: jsonBody(describe.log)) else { // silent: the failure is reported as not analyzed, with the tool's output
            return refuse(report, reason: "`swift package describe` failed in the clone: \(tail(describe.log))")
        }

        var history = DurationHistory.load(from: historyPath)
        var store = ResultStore.load(from: storePath)
        let context = RunContext(
            request: request, targets: targets, clone: clone, toolchain: toolchain,
            deadline: request.maxMinutes.map { clock() + $0 * 60 })

        let groups = groupByTarget(request.files, targets: targets, report: &report)
        for (target, files) in groups.sorted(by: { $0.key < $1.key }) {
            runTarget(target, files: files, context: context, history: &history, store: &store, report: &report)
        }

        report.results.sort { ($0.mutant.file, $0.mutant.utf8Offset, $0.mutant.op.rawValue) < ($1.mutant.file, $1.mutant.utf8Offset, $1.mutant.op.rawValue) }
        save(history: history, store: store, report: &report)
        let digestAfter = SourceTree.digest(root: root, files: SourceTree.files(root: root, shell: shell))
        if digestAfter != digestBefore {
            report.notes.append("the working tree changed while the run was going (this run never writes it); results describe the tree as it was at the start")
        }
        write(report)
        return report
    }

    // MARK: Run phases

    /// What every target of one run shares.
    private struct RunContext {
        let request: MutationRequest
        let targets: PackageTargets
        let clone: ScratchClone
        let toolchain: String
        let deadline: Double?
    }

    /// Claims the work directory, or returns the refusal to report when it cannot be claimed.
    private func claimWorkDirectory(_ report: inout MutationReport) -> MutationReport? {
        let claim: OwnerRecord.Claim
        do {
            claim = try OwnerRecord.claim(root: root)
        } catch {
            return refuse(report, reason: "the mutation work directory could not be claimed: \(error.localizedDescription)")
        }
        switch claim {
        case .held(let pid):
            return refuse(report, reason: "another mutation run (pid \(pid)) is using .build/\(GateArtifacts.mutation)")
        case .tookOverStale(let pid, let started):
            report.notes.append("a record left by a run that is no longer alive (pid \(pid), started \(started)) was taken over; its clone is re-synced, not trusted")
        case .acquired:
            break
        }
        return nil
    }

    /// The requested files by owning target; a file no target contains is reported as not analyzed.
    private func groupByTarget(
        _ files: [String], targets: PackageTargets, report: inout MutationReport
    ) -> [String: [String]] {
        var groups: [String: [String]] = [:]
        for file in files {
            guard let owner = targets.owner(of: file) else {
                report.notAnalyzed.append(NotAnalyzed(path: file, reason: "no target of the package contains this file"))
                continue
            }
            groups[owner.name, default: []].append(file)
        }
        return groups
    }

    private func isPastDeadline(_ context: RunContext) -> Bool {
        guard let deadline = context.deadline else { return false }
        return clock() >= deadline
    }

    /// Enumerates, baselines and runs the mutants of one target's files.
    private func runTarget(
        _ target: String, files: [String], context: RunContext,
        history: inout DurationHistory, store: inout ResultStore, report: inout MutationReport
    ) {
        if isPastDeadline(context) {
            report.complete = false
            report.incompleteReason = "maxMinutes reached before \(target) was started"
            report.notAnalyzed += files.map { NotAnalyzed(path: $0, reason: "maxMinutes reached before this file's target was started") }
            return
        }
        let clone = context.clone
        let tests = context.targets.testTargets(for: target)
        let enumerated = files.sorted().map { file in
            (file, MutantEnumerator.enumerate(source: clone.read(file) ?? "", file: file))
        }
        for (_, found) in enumerated {
            report.skippedByRule.merge(found.skipped, uniquingKeysWith: +)
        }
        guard !tests.isEmpty else {
            for (_, found) in enumerated {
                report.results += found.mutants.map { MutantResult(mutant: $0, outcome: .uncovered, seconds: 0, tests: [], reused: false) }
            }
            report.notes.append("\(target): no test target depends on it, so every line is uncovered")
            return
        }
        let baseline = runBaseline(target: target, tests: tests, files: files, clone: clone)
        guard case .ready(let record, let coverage) = baseline else {
            if case .failed(let reason) = baseline {
                report.notAnalyzed += files.map { NotAnalyzed(path: $0, reason: reason) }
            }
            return
        }
        report.baselines.append(record)
        let firstMutantLimit = max(2 * record.seconds, 300)
        let testsKey = testsDigest(tests: tests, targets: context.targets, clone: clone)

        var pending = partition(
            enumerated, coverage: coverage, tests: tests, testsKey: testsKey, context: context,
            store: store, report: &report)
        pending = select(pending, request: context.request, history: history, report: &report)
        report.estimatedSeconds = history.budget(mutants: pending.count).map { ($0 * 10).rounded() / 10 }

        for (index, (mutant, key)) in pending.enumerated() {
            if isPastDeadline(context) {
                report.complete = false
                report.incompleteReason = "maxMinutes reached with \(pending.count - index) mutants of \(target) not run"
                break
            }
            let result = runMutant(mutant, tests: tests, clone: clone, history: &history, firstMutantLimit: firstMutantLimit)
            store.record(key: key, mutant: mutant.id, outcome: result.outcome)
            report.results.append(result)
            report.timeoutSeconds = history.timeout(firstMutantLimit: firstMutantLimit)
        }
    }

    /// Records the uncovered and previously-decided mutants, and returns the rest, each with its result-store key.
    private func partition(
        _ enumerated: [(String, MutantEnumeration)], coverage: CoverageMap, tests: [String], testsKey: String,
        context: RunContext, store: ResultStore, report: inout MutationReport
    ) -> [(Mutant, String)] {
        var pending: [(Mutant, String)] = []
        for (file, found) in enumerated {
            let source = context.clone.read(file) ?? ""
            let key = ResultStore.key(fileDigest: SourceTree.contentDigest(Data(source.utf8)), testsDigest: testsKey,
                                      toolchain: context.toolchain)
            for mutant in found.mutants {
                if !coverage.isCovered(file: file, line: mutant.line) {
                    report.results.append(MutantResult(mutant: mutant, outcome: .uncovered, seconds: 0, tests: tests, reused: false))
                } else if let stored = store.lookup(key: key, mutant: mutant.id) {
                    report.results.append(MutantResult(mutant: mutant, outcome: stored, seconds: 0, tests: tests, reused: true))
                } else {
                    pending.append((mutant, key))
                }
            }
        }
        return pending
    }

    /// Saves the duration history and result store, noting a failure in the report.
    private func save(history: DurationHistory, store: ResultStore, report: inout MutationReport) {
        do {
            try history.save(to: historyPath)
            try store.save(to: storePath)
        } catch {
            Self.logger.error("mutation history or result store not saved: \(error.localizedDescription, privacy: .public)")
            report.notes.append("the duration history or result store could not be saved: \(error.localizedDescription)")
        }
    }

    // MARK: Baseline

    enum Baseline {
        case ready(BaselineRecord, CoverageMap)
        case failed(String)
    }

    func buildArguments(_ test: String) -> [String] { ["build", "--enable-code-coverage", "--target", test] }

    func testArguments(_ tests: [String], coverage: Bool) -> [String] {
        let filter = "^(" + tests.joined(separator: "|") + ")\\."
        return ["test", "--skip-build"] + (coverage ? ["--enable-code-coverage"] : []) + ["--filter", filter]
    }

    func runBaseline(target: String, tests: [String], files: [String], clone: ScratchClone) -> Baseline {
        var seconds = 0.0
        for test in tests {
            let build = shell.run(swift, buildArguments(test), in: clone.path, timeout: Self.coldStepLimit)
            seconds += build.seconds
            guard build.exitCode == 0, !build.timedOut else {
                return .failed("the baseline build of \(test) failed: \(tail(build.log))")
            }
        }
        var first = shell.run(swift, testArguments(tests, coverage: true), in: clone.path, timeout: Self.coldStepLimit)
        seconds += first.seconds
        // `swift test --skip-build` loads every test bundle of the package, and a targeted build makes one. A new
        // clone has none of the others, so it is built in full once; the clone persists, so later runs find them.
        if first.exitCode != 0, TestOutput.isMissingBundle(first.log) {
            let full = shell.run(swift, ["build", "--build-tests", "--enable-code-coverage"], in: clone.path, timeout: Self.coldStepLimit)
            seconds += full.seconds
            guard full.exitCode == 0, !full.timedOut else {
                return .failed("the clone's first full test build failed: \(tail(full.log))")
            }
            first = shell.run(swift, testArguments(tests, coverage: true), in: clone.path, timeout: Self.coldStepLimit)
            seconds += first.seconds
        }
        let ran = TestOutput.testsRan(first.log)
        guard first.exitCode == 0, !first.timedOut else {
            return .failed("the baseline is red: \(tests.joined(separator: ", ")) failed before any mutant (\(tail(first.log)))")
        }
        guard ran > 0 else {
            return .failed("the baseline ran no tests: the filter for \(tests.joined(separator: ", ")) matched nothing")
        }
        let coverage: CoverageMap
        switch exportCoverage(tests: tests, files: files, clone: clone) {
        case .success(let map): coverage = map
        case .failure(let reason): return .failed(reason.message)
        }
        let second = shell.run(swift, testArguments(tests, coverage: false), in: clone.path, timeout: Self.coldStepLimit)
        guard second.exitCode == 0, !second.timedOut, TestOutput.testsRan(second.log) == ran else {
            return .failed("the baseline is not repeatable: a second unmutated run of \(tests.joined(separator: ", ")) gave a different result")
        }
        return .ready(BaselineRecord(tests: tests, testsRan: ran, seconds: (seconds * 10).rounded() / 10), coverage)
    }

    struct CoverageFailure: Error {
        let message: String
    }

    /// `llvm-cov export` over the test bundles that ran, restricted to the files in scope.
    func exportCoverage(tests: [String], files: [String], clone: ScratchClone) -> Result<CoverageMap, CoverageFailure> {
        let binPath = shell.run(swift, ["build", "--enable-code-coverage", "--show-bin-path"], in: clone.path, timeout: 600)
        let bin = ContainedPath.lines(binPath.log).last?.trimmingCharacters(in: .whitespaces) ?? ""
        guard binPath.exitCode == 0, !bin.isEmpty else { return .failure(CoverageFailure(message: "the build's products directory could not be found")) }
        let profile = bin + "/codecov/default.profdata"
        guard FileManager.default.fileExists(atPath: profile) else {
            return .failure(CoverageFailure(message: "the baseline wrote no coverage profile at \(profile)"))
        }
        let objects = tests.map { "\(bin)/\($0).xctest/Contents/MacOS/\($0)" }.filter { FileManager.default.fileExists(atPath: $0) }
        guard let firstObject = objects.first else {
            return .failure(CoverageFailure(message: "no test bundle for \(tests.joined(separator: ", ")) under \(bin)"))
        }
        var arguments = ["llvm-cov", "export", "-format=text", "-skip-expansions", "-skip-functions",
                         "-instr-profile", profile, firstObject]
        for object in objects.dropFirst() { arguments += ["-object", object] }
        arguments += files.compactMap { ContainedPath.join(clone.path, $0) }
        let export = shell.run("/usr/bin/xcrun", arguments, in: clone.path, timeout: 600)
        guard export.exitCode == 0 else { return .failure(CoverageFailure(message: "llvm-cov export failed: \(tail(export.log))")) }
        let data = Data(jsonBody(export.log))
        for prefix in [clone.path, URL(fileURLWithPath: clone.path).resolvingSymlinksInPath().path] {
            if let map = try? CoverageMap(llvmCovExport: data, root: prefix), files.contains(where: { map.contains(file: $0) }) { // silent: a map that does not parse is the failure reported below
                return .success(map)
            }
        }
        return .failure(CoverageFailure(message: "the coverage export has no record of the files in scope"))
    }

    // MARK: Mutants

    func runMutant(_ mutant: Mutant, tests: [String], clone: ScratchClone, history: inout DurationHistory,
                   firstMutantLimit: Double) -> MutantResult {
        guard let original = clone.read(mutant.file), let mutated = mutant.apply(to: original) else {
            return MutantResult(mutant: mutant, outcome: .unviable, seconds: 0, tests: tests, reused: false)
        }
        defer { try? clone.write(mutant.file, original) } // silent: the next sync rewrites any file that differs from the tree, so a failed restore cannot outlive the run
        do {
            try clone.write(mutant.file, mutated)
        } catch {
            Self.logger.error("a mutant could not be written to the clone: \(error.localizedDescription, privacy: .public)")
            return MutantResult(mutant: mutant, outcome: .unviable, seconds: 0, tests: tests, reused: false)
        }
        let limit = history.timeout(firstMutantLimit: firstMutantLimit)
        var (outcome, seconds) = attempt(tests: tests, clone: clone, limit: limit)
        if outcome == .timeout {
            // A timeout counts as detected, so it is confirmed at twice the limit before it is believed.
            (outcome, seconds) = attempt(tests: tests, clone: clone, limit: 2 * limit)
        }
        if outcome != .timeout { history.record(seconds) }
        return MutantResult(mutant: mutant, outcome: outcome, seconds: (seconds * 10).rounded() / 10, tests: tests, reused: false)
    }

    func attempt(tests: [String], clone: ScratchClone, limit: Double) -> (MutantClass, Double) {
        var seconds = 0.0
        for test in tests {
            let build = shell.run(swift, buildArguments(test), in: clone.path, timeout: max(1, limit - seconds))
            seconds += build.seconds
            guard build.exitCode == 0, !build.timedOut else {
                return (MutantClass.classify(build: build, test: nil), seconds)
            }
        }
        let test = shell.run(swift, testArguments(tests, coverage: false), in: clone.path, timeout: max(1, limit - seconds))
        seconds += test.seconds
        let passed = StepResult(exitCode: 0, timedOut: false, seconds: 0, log: "")
        return (MutantClass.classify(build: passed, test: test), seconds)
    }

    /// Applies the caps: `maxMutants`, then `targetMinutes` against the history estimate. Either one makes the run
    /// incomplete, and the sample is seeded, so the same tree and seed choose the same mutants.
    func select(_ pending: [(Mutant, String)], request: MutationRequest, history: DurationHistory,
                report: inout MutationReport) -> [(Mutant, String)] {
        var keep = pending.count
        if let cap = request.maxMutants, cap < keep {
            keep = max(0, cap)
            report.complete = false
            report.incompleteReason = "maxMutantsPerRun: \(keep) of \(pending.count) new mutants run, a seeded sample"
        }
        if let target = request.targetMinutes, history.samples.count >= DurationHistory.minimumSamples, history.limit > 0 {
            let ratio = (target * 60 / history.limit).rounded(.down)
            let fit = ratio.isFinite && ratio >= 0 && ratio < Double(Int.max) ? Int(ratio) : keep
            if fit < keep {
                keep = max(0, fit)
                report.complete = false
                report.incompleteReason = "targetMinutes: \(keep) of \(pending.count) new mutants fit at \(ContainedPath.fixed(history.limit, places: 1)) s each, a seeded sample"
            }
        }
        guard keep < pending.count else { return pending }
        var generator = Xoshiro256StarStar(seed: request.seed)
        return Array(pending.shuffled(using: &generator).prefix(keep))
            .sorted { ($0.0.file, $0.0.utf8Offset) < ($1.0.file, $1.0.utf8Offset) }
    }

    // MARK: Support

    func testsDigest(tests: [String], targets: PackageTargets, clone: ScratchClone) -> String {
        let directories = targets.targets.filter { tests.contains($0.name) }.map(\.path)
        let files = SourceTree.walk(root: clone.path).filter { file in directories.contains { file.hasPrefix($0 + "/") } }
        return SourceTree.digest(root: clone.path, files: files)
    }

    func toolchainVersion() -> String {
        let version = shell.run(swift, ["--version"], in: root, timeout: 60)
        return ContainedPath.lines(version.log).first { $0.contains("Swift version") } ?? "unknown"
    }

    func refuse(_ report: MutationReport, reason: String) -> MutationReport {
        var report = report
        report.notAnalyzed += report.filesInScope.map { NotAnalyzed(path: $0, reason: reason) }
        return report
    }

    func write(_ report: MutationReport) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(report) else { return } // silent: the report is also returned to the caller, which prints it
        try? data.write(to: URL(fileURLWithPath: reportPath), options: .atomic) // silent: as above; the file is a convenience copy
    }

    /// The JSON object in a tool's output, from its first `{`: SwiftPM can print progress lines before it.
    func jsonBody(_ log: String) -> Data {
        guard let start = log.firstIndex(of: "{") else { return Data() }
        return Data(log[start...].utf8)
    }

    func tail(_ log: String) -> String {
        let lines = ContainedPath.lines(log).suffix(3).joined(separator: " | ")
        return lines.count > 400 ? String(lines.suffix(400)) : lines
    }
}

/// Stored verdicts, keyed so a verdict is reused only while the mutated file, the tests that ran against it, the
/// operator set and the toolchain are all unchanged (proposal §16a, *Result reuse*).
public struct ResultStore: Sendable, Codable, Equatable {
    /// `key|mutantId` → class.
    public private(set) var entries: [String: MutantClass]

    /// Creates an empty store.
    public init() { entries = [:] }

    /// The key for one file's mutants.
    public static func key(fileDigest: String, testsDigest: String, toolchain: String) -> String {
        SourceTree.contentDigest(Data("\(fileDigest)\u{1F}\(testsDigest)\u{1F}\(MutantEnumerator.operatorSetVersion)\u{1F}\(toolchain)".utf8))
    }

    /// A stored verdict.
    public func lookup(key: String, mutant: String) -> MutantClass? { entries[key + "|" + mutant] }

    /// Stores a verdict.
    public mutating func record(key: String, mutant: String, outcome: MutantClass) {
        entries[key + "|" + mutant] = outcome
    }

    /// Reads a store; missing or unreadable is empty (the run is then a first pass).
    public static func load(from path: String) -> ResultStore {
        guard let data = FileManager.default.contents(atPath: path),
              let store = try? JSONDecoder().decode(ResultStore.self, from: data) // silent: an unreadable store means re-running, never a wrong verdict
        else { return ResultStore() }
        return store
    }

    /// Writes the store.
    public func save(to path: String) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(self).write(to: URL(fileURLWithPath: path), options: .atomic)
    }
}
