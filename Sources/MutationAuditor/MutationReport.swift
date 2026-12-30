import Foundation

/// The verdict on one mutant, as recorded.
public struct MutantResult: Sendable, Codable, Equatable {
    /// The mutant.
    public let mutant: Mutant
    /// Its class.
    public let outcome: MutantClass
    /// Build plus test time, in seconds (0 when not run).
    public let seconds: Double
    /// The test targets that ran against it.
    public let tests: [String]
    /// Whether the verdict was reused from a stored run on the same source, tests, operators and toolchain.
    public let reused: Bool
    /// Whether a valid, digest-bound acknowledgement says this survivor is equivalent (ADR-003).
    public var acknowledgedEquivalent: Bool
    /// For a survivor, the test it asks for (`MutationAdvice`); `nil` for every other outcome.
    public let advice: String?

    /// Creates a result.
    public init(mutant: Mutant, outcome: MutantClass, seconds: Double, tests: [String], reused: Bool,
                acknowledgedEquivalent: Bool = false) {
        self.mutant = mutant
        self.outcome = outcome
        self.seconds = seconds
        self.tests = tests
        self.reused = reused
        self.acknowledgedEquivalent = acknowledgedEquivalent
        self.advice = outcome == .survived ? MutationAdvice.recommend(for: mutant) : nil
    }
}

/// A file or target the run could not examine, and why. Never a pass.
public struct NotAnalyzed: Sendable, Codable, Equatable {
    /// The file (or target directory).
    public let path: String
    /// Why.
    public let reason: String

    /// Creates a record.
    public init(path: String, reason: String) {
        self.path = path
        self.reason = reason
    }
}

/// One baseline: the tests a target group runs, unmutated, with coverage.
public struct BaselineRecord: Sendable, Codable, Equatable {
    /// The test targets.
    public let tests: [String]
    /// Tests run in the first pass.
    public let testsRan: Int
    /// Build plus first test pass, in seconds.
    public let seconds: Double
}

/// The whole run: the JSON contract for assistants and the dashboard (proposal §5).
public struct MutationReport: Sendable, Codable, Equatable {
    /// Bumped on any incompatible change.
    public var schemaVersion = 1
    /// What was asked for: `changed`, `files`, `module` or `all`.
    public var scope: String
    /// The sampling seed.
    public var seed: UInt64
    /// False when a cap stopped the run or a sample was taken: then it is a warning, never a pass.
    public var complete: Bool
    /// Why the run is incomplete, when it is.
    public var incompleteReason: String?
    /// Baselines, one per target group.
    public var baselines: [BaselineRecord]
    /// Every mutant's verdict, uncovered ones included.
    public var results: [MutantResult]
    /// What could not be examined.
    public var notAnalyzed: [NotAnalyzed]
    /// Sites a skip rule declined, by rule.
    public var skippedByRule: [String: Int]
    /// Files in scope.
    public var filesInScope: [String]
    /// The operator set the mutants came from.
    public var operatorSetVersion: Int
    /// The compiler that built them.
    public var toolchain: String
    /// Per-mutant timeout in force at the end, and the history it came from.
    public var timeoutSeconds: Double?
    /// The estimated cost of this run's new mutants under the history rule, when there was history.
    public var estimatedSeconds: Double?
    /// Notes about the run itself (a stale owner record taken over, a working tree that changed underneath it).
    public var notes: [String]

    /// Creates an empty report.
    public init(scope: String, seed: UInt64, toolchain: String) {
        self.scope = scope
        self.seed = seed
        self.complete = true
        self.baselines = []
        self.results = []
        self.notAnalyzed = []
        self.skippedByRule = [:]
        self.filesInScope = []
        self.operatorSetVersion = MutantEnumerator.operatorSetVersion
        self.toolchain = toolchain
        self.notes = []
    }

    /// Counts by class.
    public var counts: [MutantClass: Int] {
        Dictionary(grouping: results, by: \.outcome).mapValues(\.count)
    }

    /// Survivors with a valid equivalence acknowledgement.
    public var acknowledged: Int { results.filter(\.acknowledgedEquivalent).count }

    /// (killed + timeout) / (killed + timeout + survived), with acknowledged equivalents left out of the denominator
    /// and counted separately. `nil` when nothing was run: no score is better than a made-up one.
    public var score: Double? {
        let detected = results.filter { $0.outcome.isDetected }.count
        let survived = results.filter { $0.outcome == .survived && !$0.acknowledgedEquivalent }.count
        let denominator = detected + survived
        guard denominator > 0 else { return nil }
        return Double(detected) / Double(denominator)
    }

    /// The one-line summary printed on every run, clean or not.
    public var summaryLine: String {
        let c = counts
        func n(_ k: MutantClass) -> Int { c[k] ?? 0 }
        let viable = n(.killed) + n(.timeout) + n(.survived)
        var parts = ["\(results.count) generated", "\(viable) viable", "\(n(.unviable)) unviable", "\(n(.killed)) killed",
                     "\(n(.timeout)) timeout", "\(n(.survived)) survived", "\(n(.uncovered)) uncovered"]
        if acknowledged > 0 { parts.append("\(acknowledged) acknowledged equivalent") }
        let reused = results.filter(\.reused).count
        if reused > 0 { parts.append("\(reused) reused") }
        let skipped = skippedByRule.values.reduce(0, +)
        if skipped > 0 { parts.append("\(skipped) skipped by rule") }
        let scoreText = score.map { "score " + ContainedPath.fixed($0, places: 3) } ?? "no score"
        let state = complete ? "complete" : "INCOMPLETE (\(incompleteReason ?? "capped"))"
        return parts.joined(separator: " · ") + " — \(scoreText) · scope \(scope) (\(filesInScope.count) files) · \(state)"
    }
}
