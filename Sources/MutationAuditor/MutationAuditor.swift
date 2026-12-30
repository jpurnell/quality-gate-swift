import Foundation
import QualityGateCore

/// Tests must fail when the code is wrong.
///
/// Two observers in one checker. **Mutants:** small deliberate faults (`>=` → `>`, `+` → `-`, a constant moved by one,
/// a condition negated) are applied one at a time to a scratch clone of the package, the tests that exercise the file
/// are run, and every fault no test noticed is reported where it was made. **Regression replay:** a pushed `fix:`
/// commit's tests are run against the source it fixed, and must fail there.
///
/// Opt-in and advisory in 3.18.0 (ADR-001): every finding is a warning or a note. Proposal:
/// `project/plans/proposals/TestsMustFailWhenCodeIsWrong.md`.
public struct MutationAuditor: QualityChecker {
    /// The checker's id, as `--check` takes it.
    public let id = "mutation"
    /// The checker's display name.
    public let name = "Mutation Auditor"
    /// One sentence for the README's checker table.
    public let summary = "Reports faults the tests do not notice: mutants that survive the tests, run in a scratch clone of the package, and fix commits whose tests pass against the code they fixed."
    /// Correctness: it measures whether the tests would notice a wrong answer.
    public let category = CheckerCategory.correctness
    /// It reads code.
    public let kind = CheckerKind.code
    /// It writes only under `.build`, which is not the tree.
    public let effect = CheckerEffect.readOnly
    /// It builds and runs the package's tests.
    public let executesProjectCode = true
    /// Same tree, seed and history give the same verdicts; a timeout is relative to this host's recent durations.
    public let hermeticity = Hermeticity.hermetic
    /// It owns the build directory of its clone, so it does not run beside other checkers that build.
    public var isParallelSafe: Bool { false }

    /// What to examine when the caller names it, overriding `mutation.scope`.
    public enum Target: Sendable, Equatable {
        /// `mutation.scope` from the configuration.
        case configured
        /// These files.
        case files([String])
        /// Every source file of these targets.
        case modules([String])
        /// Only replay the `fix:` commits in this range; no mutants.
        case regression(String)
        /// At a push the run did not name `mutation` for: replay the pushed `fix:` commits
        /// (`mutation.regression.onPush`); no mutants.
        case pushedFixes
    }

    /// The auditor to add at a push boundary, or `nil`.
    ///
    /// `mutation` runs only when named (`CheckerSelection.onRequestOnly`), so the pre-push hook's `--check all` does
    /// not select it. With `mutation.regression.onPush: true` the pushed fix commits are still replayed, by an
    /// auditor that runs no mutants. A run that named `mutation` already does both.
    public static func atPushBoundary(
        selected: [String], configuration: Configuration, pushedRanges: [String]?
    ) -> MutationAuditor? {
        guard configuration.mutation.regressionOnPush, let ranges = pushedRanges, !ranges.isEmpty,
              !selected.contains("mutation") else { return nil }
        return MutationAuditor(target: .pushedFixes, pushedRanges: ranges)
    }

    let target: Target
    let pushedRanges: [String]?
    let shell: any MutationShell
    let rootOverride: String?

    /// Creates the checker.
    ///
    /// - Parameters:
    ///   - target: What to examine.
    ///   - pushedRanges: At a pre-push boundary, the `remote..local` ranges being pushed; replayed when
    ///     `mutation.regression.onPush` is on.
    public init(target: Target = .configured, pushedRanges: [String]? = nil) {
        self.init(target: target, pushedRanges: pushedRanges, shell: LiveShell(), root: nil)
    }

    init(target: Target, pushedRanges: [String]?, shell: any MutationShell, root: String?) {
        self.target = target
        self.pushedRanges = pushedRanges
        self.shell = shell
        self.rootOverride = root
    }

    /// Replays fix commits when asked to, then runs the mutants for the resolved scope.
    public func check(configuration: Configuration) async throws -> CheckResult {
        let started = ContinuousClock.now
        let root = rootOverride ?? FileManager.default.currentDirectoryPath
        let config = configuration.mutation
        var diagnostics: [Diagnostic] = []

        var ranges: [String] = []
        switch target {
        case .regression(let range):
            ranges = [range]
        default:
            if config.regressionOnPush { ranges = pushedRanges ?? [] }
        }
        if !ranges.isEmpty {
            let validator = RegressionValidator(root: root, shell: shell)
            for range in ranges {
                diagnostics += MutationDiagnostics.regression(validator.validate(range: range), range: range)
            }
        }

        switch target {
        case .regression, .pushedFixes:
            return result(diagnostics, started: started)
        default:
            break
        }

        let scope = resolveScope(root: root, config: config)
        diagnostics += scope.exempt.map { file, exemption in
            Diagnostic(severity: .note, message: "not mutated, by decision: \(exemption.reason)", filePath: file,
                       ruleId: "mutation.exempt")
        }
        let engine = MutationEngine(root: root, shell: shell)
        let report = engine.run(MutationRequest(
            files: scope.files, scope: scope.name, maxMutants: config.maxMutantsPerRun, maxMinutes: config.maxMinutes,
            targetMinutes: config.targetMinutes, seed: config.seed))
        let ledger = EquivalenceLedger.load(root: root)
        let (acknowledged, ledgerDiagnostics) = ledger.apply(to: report, root: root)
        diagnostics += ledgerDiagnostics
        diagnostics += MutationDiagnostics.mutants(acknowledged, emptyScopeReason: scope.emptyReason)
        return result(diagnostics, started: started)
    }

    func result(_ diagnostics: [Diagnostic], started: ContinuousClock.Instant) -> CheckResult {
        let status: CheckResult.Status = diagnostics.contains { $0.severity != .note } ? .warning : .passed
        return CheckResult(checkerId: id, status: status, diagnostics: diagnostics, duration: ContinuousClock.now - started)
    }

    struct Scope {
        let name: String
        let files: [String]
        let exempt: [(String, MutationExemption)]
        let emptyReason: String
    }

    func resolveScope(root: String, config: MutationConfig) -> Scope {
        let candidates: [String]
        let name: String
        switch target {
        case .files(let files):
            candidates = files
            name = "files"
        case .modules(let modules):
            candidates = SourceTree.files(root: root, shell: shell).filter { file in
                modules.contains { file.hasPrefix("Sources/\($0)/") }
            }
            name = "module"
        case .configured, .regression, .pushedFixes:
            if config.scope == "all" {
                candidates = SourceTree.files(root: root, shell: shell)
                name = "all"
            } else {
                candidates = changedFiles(root: root)
                name = "changed"
            }
        }
        var files: [String] = []
        var exempt: [(String, MutationExemption)] = []
        for file in Set(candidates).sorted() where Self.isMutable(file) {
            if let exemption = config.exemption(for: file) {
                exempt.append((file, exemption))
            } else {
                files.append(file)
            }
        }
        let emptyReason = name == "changed"
            ? "no changed Swift source file, so nothing was mutated; run with --module or scope: all to measure existing code"
            : "no Swift source file in scope"
        return Scope(name: name, files: files, exempt: exempt, emptyReason: emptyReason)
    }

    /// A Swift source file that is not a test, not the manifest and not a build product.
    static func isMutable(_ file: String) -> Bool {
        file.hasSuffix(".swift") && file != "Package.swift" && !file.hasPrefix("Package@")
            && !file.hasPrefix("Tests/") && !file.contains("/Tests/") && !file.hasPrefix(".build/")
            && !file.contains("/.build/") && !file.hasSuffix("Tests.swift")
    }

    /// Files changed against the merge base with the upstream (or `main`), plus uncommitted and untracked ones.
    func changedFiles(root: String) -> [String] {
        var base: String?
        for candidate in ["@{upstream}", "origin/HEAD", "origin/main", "main"] {
            let found = shell.run("/usr/bin/git", ["merge-base", "HEAD", candidate], in: root, timeout: 60)
            if found.exitCode == 0, let sha = ContainedPath.lines(found.log).first { base = sha; break }
        }
        var files: Set<String> = []
        let lists: [[String]] = [
            base.map { ["diff", "--name-only", "--diff-filter=AMR", $0] } ?? [],
            ["diff", "--name-only", "--diff-filter=AMR", "HEAD"],
            ["ls-files", "-o", "--exclude-standard"],
        ]
        for arguments in lists where !arguments.isEmpty {
            let listed = shell.run("/usr/bin/git", arguments, in: root, timeout: 120)
            guard listed.exitCode == 0 else { continue }
            files.formUnion(ContainedPath.lines(listed.log))
        }
        return files.filter { ContainedPath.join(root, $0).map { FileManager.default.fileExists(atPath: $0) } ?? false }.sorted()
    }
}

/// Turning reports into diagnostics: one per survivor, so every output format works unchanged.
public enum MutationDiagnostics {
    /// `file:line:col: severity: [rule] message`, the form Xcode and terminals make clickable. A diagnostic with a
    /// recommendation is followed by a `note: [mutation.fix]` at the same place, which Xcode attaches to it.
    public static func render(_ diagnostics: [Diagnostic]) -> String {
        diagnostics.flatMap { diagnostic -> [String] in
            let place = [diagnostic.filePath, diagnostic.lineNumber.map(String.init), diagnostic.columnNumber.map(String.init)]
                .compactMap { $0 }.joined(separator: ":")
            let prefix = place.isEmpty ? "" : place + ": "
            let line = "\(prefix)\(diagnostic.severity.rawValue): [\(diagnostic.ruleId ?? "mutation")] \(diagnostic.message)"
            guard let fix = diagnostic.suggestedFix else { return [line] }
            return [line, "\(prefix)note: [mutation.fix] \(fix)"]
        }.joined(separator: "\n")
    }

    /// Diagnostics for a mutant run.
    public static func mutants(_ report: MutationReport, emptyScopeReason: String) -> [Diagnostic] {
        var diagnostics: [Diagnostic] = []
        if report.filesInScope.isEmpty {
            // Never `.skipped`: skipped counts as passing, and a run that examined nothing has not passed.
            return [Diagnostic(severity: .warning, message: "mutation: nothing examined — \(emptyScopeReason)",
                               ruleId: "mutation.nothing-examined")]
        }
        for result in report.results where result.outcome == .survived && !result.acknowledgedEquivalent {
            let mutant = result.mutant
            let place = mutant.function.map { " in \($0)" } ?? ""
            diagnostics.append(Diagnostic(
                severity: .warning,
                message: "`\(mutant.original)` → `\(mutant.replacement)`\(place): no test failed (\(result.tests.joined(separator: ", ")))",
                filePath: mutant.file, lineNumber: mutant.line, columnNumber: mutant.column, ruleId: "mutation.survived",
                suggestedFix: MutationAdvice.recommend(for: mutant)))
        }
        let uncovered = Dictionary(grouping: report.results.filter { $0.outcome == .uncovered }) { "\($0.mutant.file):\($0.mutant.line)" }
        for (_, group) in uncovered.sorted(by: { $0.key < $1.key }) {
            guard let first = group.first else { continue }
            diagnostics.append(Diagnostic(
                severity: .note, message: "no test executes this line (\(group.count) mutant\(group.count == 1 ? "" : "s") not run)",
                filePath: first.mutant.file, lineNumber: first.mutant.line, ruleId: "mutation.uncovered",
                suggestedFix: MutationAdvice.uncovered(function: first.mutant.function)))
        }
        for record in report.notAnalyzed {
            diagnostics.append(Diagnostic(severity: .warning, message: "not analyzed: \(record.reason)", filePath: record.path,
                                          ruleId: "mutation.not-analyzed"))
        }
        if !report.complete {
            diagnostics.append(Diagnostic(severity: .warning, message: "mutation run incomplete: \(report.incompleteReason ?? "capped"); a partial run is never a pass",
                                          ruleId: "mutation.incomplete"))
        }
        for note in report.notes {
            diagnostics.append(Diagnostic(severity: .note, message: note, ruleId: "mutation.run-note"))
        }
        let examined = Set(report.results.map(\.mutant.file)).count
        let coverage = AnalysisCoverage(unit: "file", found: report.filesInScope.count, examined: examined,
                                        unanalyzed: Dictionary(grouping: report.notAnalyzed, by: \.reason).mapValues(\.count))
        diagnostics.append(coverage.diagnostic(checkerId: "mutation", corpusHint: nil))
        diagnostics.append(Diagnostic(severity: .note, message: "mutation: " + report.summaryLine, ruleId: "mutation.summary"))
        return diagnostics
    }

    /// Diagnostics for replayed fix commits.
    public static func regression(_ results: [RegressionValidator.CommitResult], range: String) -> [Diagnostic] {
        var diagnostics: [Diagnostic] = []
        for commit in results {
            diagnostics.append(contentsOf: regressionDiagnostics(commit))
        }
        diagnostics.append(Diagnostic(severity: .note, message: "mutation regression: \(results.count) fix commit\(results.count == 1 ? "" : "s") in \(range) replayed — " +
                                      Dictionary(grouping: results, by: \.verdict.rawValue).sorted { $0.key < $1.key }.map { "\($0.value.count) \($0.key)" }.joined(separator: " · "),
                                      ruleId: "mutation.regression-summary"))
        return diagnostics
    }

    /// The diagnostics for one replayed fix commit: its verdict, then any test file that does not compile on the parent.
    private static func regressionDiagnostics(_ commit: RegressionValidator.CommitResult) -> [Diagnostic] {
        let short = String(commit.sha.prefix(10))
        var diagnostics = verdictDiagnostics(commit, short: short)
        if commit.verdict != .unbuildable {
            for file in commit.files where file.verdict == .unbuildable {
                diagnostics.append(Diagnostic(
                    severity: .note,
                    message: "\(short) \(commit.subject): this test does not compile against the parent's source (it likely uses API the fix added), so it cannot show the old bug",
                    filePath: file.path, ruleId: "mutation.regression-unbuildable"))
            }
        }
        return diagnostics
    }

    /// The diagnostics a commit's verdict produces.
    private static func verdictDiagnostics(_ commit: RegressionValidator.CommitResult, short: String) -> [Diagnostic] {
        var diagnostics: [Diagnostic] = []
        switch commit.verdict {
        case .reproduced:
            diagnostics.append(Diagnostic(severity: .note, message: "\(short) \(commit.subject): its tests fail on the parent's source, as a regression test should (\(commit.seconds) s)",
                                          ruleId: "mutation.regression-reproduced"))
        case .notReproduced:
            for file in commit.files where file.verdict == .notReproduced {
                diagnostics.append(Diagnostic(
                    severity: .warning,
                    message: "\(short) \(commit.subject): this test passes on the source the commit fixed, so it does not show the bug it guards (\(file.suites.joined(separator: ", ")))",
                    filePath: file.path, ruleId: "mutation.regression-not-reproduced",
                    suggestedFix: "Make the test exercise the input that failed before the fix; check it fails with `quality-gate mutation --regression \(short)`."))
            }
        case .unbuildable:
            diagnostics.append(Diagnostic(severity: .note, message: "\(short) \(commit.subject): \(commit.detail ?? "its tests do not compile against the parent's source")",
                                          ruleId: "mutation.regression-unbuildable"))
        case .noTest:
            diagnostics.append(Diagnostic(severity: .warning, message: "\(short) \(commit.subject): a fix with no test",
                                          ruleId: "mutation.regression-no-test"))
        case .noSuite:
            diagnostics.append(Diagnostic(severity: .warning, message: "\(short) \(commit.subject): \(commit.detail ?? "no test ran"), so nothing was learned",
                                          ruleId: "mutation.regression-no-suite"))
        case .notAnalyzed:
            diagnostics.append(Diagnostic(severity: .warning, message: "\(short) \(commit.subject): not analyzed — \(commit.detail ?? "unknown reason")",
                                          ruleId: "mutation.regression-not-analyzed"))
        }
        return diagnostics
    }
}
