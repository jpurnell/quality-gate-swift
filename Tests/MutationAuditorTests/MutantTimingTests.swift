import Foundation
import Testing
@testable import MutationAuditor

@Suite("MutantTiming")
struct MutantTimingTests {

    // Edges found by running the checker on this file: each test kills a mutant that survived.

    @Test("the default history keeps the last 200 samples")
    func defaultCapacity() throws {
        var history = DurationHistory()
        for seconds in 0..<201 { history.record(Double(seconds)) }
        #expect(history.samples.count == 200)
        let oldest = try #require(history.samples.first)
        #expect(abs(oldest - 1) < 1e-12)
    }

    @Test("a capacity below one keeps one sample")
    func capacityFloor() {
        var history = DurationHistory(capacity: 0)
        history.record(4)
        history.record(5)
        #expect(history.samples.count == 1)
    }

    @Test("a duration under a second is a duration")
    func subSecond() {
        var history = DurationHistory()
        history.record(0.5)
        #expect(history.samples.count == 1)
        #expect(abs(history.mean - 0.5) < 1e-12)
    }

    @Test("no samples have mean 0; one sample has deviation 0; two have the n − 1 deviation")
    func smallSamples() {
        #expect(abs(DurationHistory().mean) < 1e-12)
        var one = DurationHistory()
        one.record(7)
        #expect(abs(one.standardDeviation) < 1e-12)
        var two = DurationHistory()
        two.record(1)
        two.record(3)
        #expect(abs(two.standardDeviation - 2.0.squareRoot()) < 1e-12)
    }

    @Test("the deviation is computed stably when the durations sit far from zero")
    func stableDeviation() {
        // Σ(x+m)(x−m) equals Σ(x−m)² in algebra but not in floating point: the difference is 2m·Σ(x−m), and the
        // rounding left in Σ(x−m) is multiplied by a large mean. The two-pass form gives 0.1528; the other gives 18.9.
        var history = DurationHistory()
        for seconds in [1e9 + 0.1, 1e9 + 0.2, 1e9 + 0.4] { history.record(seconds) }
        #expect(abs(history.standardDeviation - 0.152752) < 1e-3)
    }

    @Test("a negative mutant count costs nothing")
    func negativeBudget() throws {
        var history = DurationHistory()
        for seconds in [10.0, 11.0, 12.0] { history.record(seconds) }
        let budget = try #require(history.budget(mutants: -2))
        #expect(abs(budget) < 1e-12)
    }


    private func close(_ a: [Double], _ b: [Double]) -> Bool {
        a.count == b.count && zip(a, b).allSatisfy { abs($0 - $1) < 1e-9 }
    }

    @Test("mean and standard deviation of a known sample")
    func statistics() {
        var history = DurationHistory()
        for seconds in [2.0, 4.0, 4.0, 4.0, 5.0, 5.0, 7.0, 9.0] { history.record(seconds) }
        #expect(abs(history.mean - 5.0) < 1e-9)
        // Sample standard deviation (n - 1): sqrt(32 / 7).
        #expect(abs(history.standardDeviation - (32.0 / 7.0).squareRoot()) < 1e-9)
        #expect(abs(history.limit - (5.0 + 3 * (32.0 / 7.0).squareRoot())) < 1e-9)
    }

    @Test("with fewer than three samples the first-mutant limit rules")
    func firstMutantLimit() {
        var history = DurationHistory()
        #expect(abs(history.timeout(firstMutantLimit: 600) - 600) < 1e-9)
        history.record(10)
        history.record(12)
        #expect(abs(history.timeout(firstMutantLimit: 600) - 600) < 1e-9)
        history.record(11)
        #expect(abs(history.timeout(firstMutantLimit: 600) - (11 + 3 * 1.0)) < 1e-9)
    }

    @Test("the window keeps only the most recent samples")
    func window() {
        var history = DurationHistory(capacity: 3)
        for seconds in [100.0, 1.0, 2.0, 3.0] { history.record(seconds) }
        #expect(close(history.samples, [1.0, 2.0, 3.0]))
    }

    @Test("a non-finite or negative duration is not recorded")
    func rejectsNonsense() {
        var history = DurationHistory()
        history.record(.nan)
        history.record(-1)
        history.record(.infinity)
        #expect(history.samples.isEmpty)
    }

    @Test("a later pass is budgeted at count times the limit")
    func budget() throws {
        var history = DurationHistory()
        for seconds in [10.0, 11.0, 12.0] { history.record(seconds) }
        let budget = try #require(history.budget(mutants: 4))
        #expect(abs(budget - 4 * (11 + 3 * 1.0)) < 1e-9)
        #expect(DurationHistory().budget(mutants: 4) == nil)
    }

    @Test("the history survives a round trip through its file")
    func persistence() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("qg-mut-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) } // silent: test cleanup
        var history = DurationHistory()
        history.record(3)
        history.record(4)
        try history.save(to: file.path)
        #expect(close(DurationHistory.load(from: file.path).samples, [3, 4]))
        #expect(DurationHistory.load(from: file.path + ".missing").samples.isEmpty)
    }
}

@Suite("TestOutput")
struct TestOutputTests {
    @Test("a test count too large for an Int is no tests, so a baseline cannot pass on it")
    func overflowingCount() {
        #expect(TestOutput.testsRan("Test run with 99999999999999999999 tests in 1 suite passed") == 0)
    }

    @Test("a test bundle that was never built is recognised, and an ordinary failure is not")
    func missingBundle() {
        #expect(TestOutput.isMissingBundle("error: /c/.build/out/Products/Debug/XTests.xctest doesn't exist in file system"))
        #expect(!TestOutput.isMissingBundle("Test run with 3 tests in 1 suite failed"))
        #expect(!TestOutput.isMissingBundle("error: /c/notes.txt doesn't exist in file system"))
    }


    @Test("tests ran is read from Swift Testing and XCTest summaries, summed")
    func testsRan() {
        let log = """
            Test Suite 'All tests' passed at 2026-12-29.
                 Executed 12 tests, with 0 failures (0 unexpected) in 0.5 seconds
            ✔ Test run with 30 tests in 4 suites passed after 1.2 seconds.
            """
        #expect(TestOutput.testsRan(log) == 42)
        #expect(TestOutput.testsRan("✔ Test run with 1 test in 1 suite passed") == 1)
        #expect(TestOutput.testsRan("Build complete!") == 0)
    }

    @Test("a compile error is recognised, colour codes or not")
    func compileError() {
        #expect(TestOutput.hasCompileError("/a/b/F.swift:3:7: error: cannot find 'x' in scope"))
        #expect(TestOutput.hasCompileError("/a/F.swift:3:7: \u{1B}[1;31merror: \u{1B}[0mmissing return"))
        #expect(!TestOutput.hasCompileError("/a/F.swift:3:7: warning: unused"))
    }
}

@Suite("MutantClassification")
struct MutantClassificationTests {

    private func step(_ exit: Int32, timedOut: Bool = false, log: String = "") -> StepResult {
        StepResult(exitCode: exit, timedOut: timedOut, seconds: 1, log: log)
    }

    @Test("build and test outcomes map to the four run classes", arguments: [
        (1 as Int32, false, nil as Int32?, false, MutantClass.unviable),
        (0, true, nil, false, .timeout),
        (0, false, 0, false, .survived),
        (0, false, 1, false, .killed),
        (0, false, 0, true, .timeout),
    ])
    func classes(buildExit: Int32, buildTimedOut: Bool, testExit: Int32?, testTimedOut: Bool, expected: MutantClass) {
        let test = testExit.map { step($0, timedOut: testTimedOut) } ?? (testTimedOut ? step(0, timedOut: true) : nil)
        #expect(MutantClass.classify(build: step(buildExit, timedOut: buildTimedOut), test: test) == expected)
    }

    @Test("a test run that crashed counts as killed")
    func crashKills() {
        #expect(MutantClass.classify(build: step(0), test: step(134, log: "Fatal error: Index out of range")) == .killed)
    }

    @Test("only killed and timeout count as detected")
    func detected() {
        #expect(MutantClass.allCases.filter(\.isDetected) == [.killed, .timeout])
    }
}
