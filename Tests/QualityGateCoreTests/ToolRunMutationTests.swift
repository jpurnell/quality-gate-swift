import Foundation
import Testing
@testable import QualityGateCore

// Justification: `readings` is only touched under `lock`; the class holds no other state.
private final class ScriptedClock: @unchecked Sendable {
    private let lock = NSLock()
    private var readings: [TimeInterval]

    init(_ readings: [TimeInterval]) { self.readings = readings }

    func next() -> TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return readings.isEmpty ? 0 : readings.removeFirst()
    }
}

/// ``ToolRun``'s figures: sub-second elapsed time, the expiry code, the quoted tail's length,
/// the whole-second threshold, and the machine-load reading.
@Suite("ToolRun figures")
struct ToolRunMutationTests {

    private static let budget = CheckerBudget.Allowance(checkerId: "build", seconds: 600, source: .runnerDefault)

    private static func run(output: String, exitCode: Int32) -> ToolRun {
        ToolRun(
            checkerId: "build", command: "swift build", directory: nil, stdout: output, stderr: "",
            exitCode: exitCode, budget: budget, elapsed: 1, load: nil)
    }

    @Test("a transcript's elapsed time keeps its fraction of a second")
    func transcriptElapsed() {
        let run = ToolRun(
            transcriptOf: "swift build", checkerId: "build", output: "", exitCode: 0,
            elapsed: .milliseconds(1_500))
        #expect(abs(run.elapsed - 1.5) < 1e-6)
    }

    @Test("the expiry code is 124, and a run exiting with it expired")
    func expiryCode() {
        #expect(ToolRun.expiryExitCode == 124)
        #expect(Self.run(output: "", exitCode: 124).expired)
        #expect(!Self.run(output: "", exitCode: 1).expired)
    }

    @Test("the quoted tail is the last twenty lines")
    func tailLength() {
        let output = (1...21).map { "line \($0)" }.joined(separator: "\n")
        let message = Self.run(output: output, exitCode: 1)
            .unparsedFailureDiagnostic(ruleId: "build-unparsed-failure").message
        let lines = message.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        #expect(Array(lines.suffix(21)) == ["  last 20 of 21 lines of output:"] + (2...21).map { "    | line \($0)" })
    }

    @Test("whole seconds from ten up, tenths below", arguments: [
        (10.4, "10"), (10.0, "10"), (9.5, "9.5"), (12.6, "13"),
    ])
    func figure(interval: Double, expected: String) {
        #expect(ToolRun.figure(interval) == expected)
    }

    @Test("a launch's elapsed time is the clock's difference, fractions included")
    func launcherElapsed() throws {
        let clock = ScriptedClock([5.0, 5.5])
        let launcher = ToolLauncher(
            launch: { _ in .init(stdout: "", stderr: "", exitCode: 0) },
            monotonicSeconds: { clock.next() },
            load: { nil })
        let run = try launcher.run(.init(
            checkerId: "build", executable: "/usr/bin/true", arguments: [], directory: nil,
            environment: nil, budget: Self.budget))
        #expect(abs(run.elapsed - 0.5) < 1e-6)
    }

    @Test("the machine's load is read on this platform, with its processor count")
    func currentLoad() {
        #expect(MachineLoad.current()?.activeProcessors == ProcessInfo.processInfo.activeProcessorCount)
    }
}
