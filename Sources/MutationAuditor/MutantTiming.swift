import Foundation

/// Recent per-mutant durations for one repository, and the timeout and budget derived from them.
///
/// The owner's rule (proposal §16a): a mutant's timeout, and a later pass's budget per mutant, is the **mean plus three
/// standard deviations** of recent per-mutant durations. A multiple of the warm baseline is not used: the warm baseline
/// recompiles nothing, so it under-states every mutant (the spike misclassified 5 of 15 Core mutants that way).
public struct DurationHistory: Sendable, Codable, Equatable {
    /// The most recent durations, oldest first, in seconds.
    public private(set) var samples: [Double]
    /// How many samples are kept.
    public let capacity: Int

    /// Samples needed before the statistics replace the first-mutant limit.
    public static let minimumSamples = 3

    /// Creates an empty history keeping at most `capacity` samples.
    public init(capacity: Int = 200) {
        self.samples = []
        self.capacity = max(1, capacity)
    }

    /// Adds one duration. A non-finite or negative value is not a duration and is not kept.
    public mutating func record(_ seconds: Double) {
        guard seconds.isFinite, seconds >= 0 else { return }
        samples.append(seconds)
        if samples.count > capacity { samples.removeFirst(samples.count - capacity) }
    }

    /// The mean, or 0 with no samples.
    public var mean: Double {
        guard !samples.isEmpty else { return 0 }
        return samples.reduce(0, +) / Double(samples.count)
    }

    /// The sample standard deviation (n − 1), or 0 with fewer than two samples.
    public var standardDeviation: Double {
        guard samples.count > 1 else { return 0 }
        let mean = self.mean
        let squares = samples.reduce(0) { $0 + ($1 - mean) * ($1 - mean) }
        return (squares / Double(samples.count - 1)).squareRoot()
    }

    /// Mean plus three standard deviations.
    public var limit: Double { mean + 3 * standardDeviation }

    /// The timeout for the next mutant: `limit` once there are enough samples, otherwise `firstMutantLimit`.
    public func timeout(firstMutantLimit: Double) -> Double {
        samples.count >= Self.minimumSamples ? limit : firstMutantLimit
    }

    /// The expected cost of running `mutants` more, or `nil` while there is too little history to say.
    public func budget(mutants: Int) -> Double? {
        guard samples.count >= Self.minimumSamples else { return nil }
        return Double(max(0, mutants)) * limit
    }

    /// Reads a history; a missing or unreadable file is an empty history, since the first pass needs none.
    public static func load(from path: String) -> DurationHistory {
        guard let data = FileManager.default.contents(atPath: path),
              let history = try? JSONDecoder().decode(DurationHistory.self, from: data) // silent: an unreadable history is rebuilt by the next run, which is the first-pass case
        else { return DurationHistory() }
        return history
    }

    /// Writes the history.
    public func save(to path: String) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(self).write(to: URL(fileURLWithPath: path), options: .atomic)
    }
}

/// What one build or test step did.
public struct StepResult: Sendable, Equatable {
    /// The exit status.
    public let exitCode: Int32
    /// Whether it was stopped at its time limit.
    public let timedOut: Bool
    /// How long it took.
    public let seconds: Double
    /// Its combined output.
    public let log: String

    /// Creates a step result.
    public init(exitCode: Int32, timedOut: Bool, seconds: Double, log: String) {
        self.exitCode = exitCode
        self.timedOut = timedOut
        self.seconds = seconds
        self.log = log
    }
}

/// Reading `swift build` and `swift test` output.
public enum TestOutput {
    /// Tests run, summed over Swift Testing ("Test run with N tests") and XCTest ("Executed N tests") summaries.
    ///
    /// The baseline must show a number above zero: `swift test` exits 0 when its filter matches nothing.
    public static func testsRan(_ log: String) -> Int {
        let pattern = /Test run with (\d+) tests?|Executed (\d+) tests?/
        return log.matches(of: pattern).reduce(0) { total, match in
            total + (Int(match.output.1 ?? match.output.2 ?? "") ?? 0)
        }
    }

    /// Whether `swift test --skip-build` stopped because a test bundle of another target was never built.
    public static func isMissingBundle(_ log: String) -> Bool {
        ContainedPath.lines(log).contains { $0.contains(".xctest") && $0.contains("doesn't exist in file system") }
    }

    /// Whether the output reports a Swift compile error.
    public static func hasCompileError(_ log: String) -> Bool {
        log.contains(/\.swift:\d+:\d+: (?:\x{1B}\[[0-9;]*m)*error:/)
    }
}

/// The verdict on one mutant.
public enum MutantClass: String, Sendable, Codable, CaseIterable {
    /// The tests failed or crashed.
    case killed
    /// A step ran past its limit, confirmed by one retry at twice the limit.
    case timeout
    /// Every test passed: no test noticed the fault.
    case survived
    /// The mutant did not build.
    case unviable
    /// No test executes the line; not run.
    case uncovered

    /// Killed and timeout count as detected.
    public var isDetected: Bool { self == .killed || self == .timeout }

    /// The class for one run of build then test (`test` is `nil` when the build did not succeed).
    public static func classify(build: StepResult, test: StepResult?) -> MutantClass {
        if build.timedOut { return .timeout }
        guard build.exitCode == 0 else { return .unviable }
        guard let test else { return .unviable }
        if test.timedOut { return .timeout }
        return test.exitCode == 0 ? .survived : .killed
    }
}
