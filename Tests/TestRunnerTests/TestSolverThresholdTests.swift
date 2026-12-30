import Foundation
import Synchronization
import Testing
@testable import TestRunner
@testable import QualityGateCore

// `build.solverExpressionTimeThreshold` changes the compiler flags. When `build` passes it and
// `swift test` does not, the two compile the whole package twice in one `.build`, each
// invalidating the other's products. The threshold is opt-in; when a repository opts in,
// `swift test` has to compile with it too.

private func scratchPackage() throws -> URL {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("qg-test-solver-\(UUID().uuidString)")
    try FileManager.default.createDirectory(
        at: root.appendingPathComponent("Tests/PkgTests"), withIntermediateDirectories: true)
    try "// swift-tools-version: 6.1\n".write(
        to: root.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)
    return root
}

/// What the launcher was asked to run. Checked `Sendable`: the one stored property is a `Mutex`.
private final class Commands: Sendable {
    private let recorded = Mutex<[[String]]>([])

    func record(_ arguments: [String]) {
        recorded.withLock { $0.append(arguments) }
    }

    var all: [[String]] {
        recorded.withLock { $0 }
    }
}

private func recordingRunner(_ seen: Commands) -> TestRunner {
    TestRunner(launcher: ToolLauncher(
        launch: { invocation in
            seen.record(invocation.arguments)
            return .init(
                stdout: "􁁛  Test run with 1 test in 1 suite passed after 0.1 seconds.\n",
                stderr: "", exitCode: 0)
        },
        monotonicSeconds: { 0 },
        load: { nil }))
}

/// Removes a temporary fixture, recording a failure instead of discarding it.
private func removeFixture(_ url: URL) {
    do {
        try FileManager.default.removeItem(at: url)
    } catch {
        Issue.record("could not remove the fixture at \(url.path): \(error)")
    }
}

@Suite("test: compiles with the build checker's solver threshold")
struct TestSolverThresholdTests {

    @Test("An opted-in threshold reaches swift test with the same flags build uses")
    func optedInThresholdReachesSwiftTest() async throws {
        let root = try scratchPackage()
        defer { removeFixture(root) }
        let seen = Commands()
        var configuration = Configuration(build: BuildCheckerConfig(solverExpressionTimeThreshold: 500))
        configuration.projectRoot = root
        configuration.flipDetector.enabled = false

        _ = try await recordingRunner(seen).check(configuration: configuration)

        #expect(seen.all == [[
            "test", "--parallel",
            "-Xswiftc", "-Xfrontend", "-Xswiftc", "-solver-expression-time-threshold=500",
        ]])
    }

    @Test("Without the opt-in, swift test gets no solver flags")
    func noThresholdByDefault() async throws {
        let root = try scratchPackage()
        defer { removeFixture(root) }
        let seen = Commands()
        var configuration = Configuration()
        configuration.projectRoot = root
        configuration.flipDetector.enabled = false

        _ = try await recordingRunner(seen).check(configuration: configuration)

        #expect(seen.all == [["test", "--parallel"]])
    }

    @Test("The threshold is off unless configured")
    func defaultIsOff() {
        #expect(Configuration().build.solverExpressionTimeThreshold == nil)
        #expect(BuildCheckerConfig().compilerArguments.isEmpty)
    }

    @Test("Build and test take the threshold flags from one place")
    func oneSourceOfFlags() {
        let config = BuildCheckerConfig(solverExpressionTimeThreshold: 250)
        #expect(config.compilerArguments == [
            "-Xswiftc", "-Xfrontend", "-Xswiftc", "-solver-expression-time-threshold=250",
        ])
    }
}
