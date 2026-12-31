import Foundation
import Testing
@testable import BuildChecker
@testable import QualityGateCore

// The git hooks warmed the build with their own `swift build --build-tests`. That was a second
// definition of the build, and it drifted from the checker's: a different `swift` whenever the
// hook's PATH differed from the gate's, and none of the configured traits or flags. Either
// difference left products the `build` checker then rebuilt under its timer. `warm` launches
// through the same code as the check, so these tests pin the two launches to each other.

// Justification: `recorded` is only touched under `lock`; the class holds no other state.
private final class Invocations: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [ToolLauncher.Invocation] = []

    func record(_ invocation: ToolLauncher.Invocation) {
        lock.lock(); defer { lock.unlock() }
        recorded.append(invocation)
    }

    var all: [ToolLauncher.Invocation] {
        lock.lock(); defer { lock.unlock() }
        return recorded
    }
}

private func recordingLauncher(_ seen: Invocations) -> ToolLauncher {
    ToolLauncher(
        launch: { invocation in
            seen.record(invocation)
            return ToolLauncher.Output(stdout: "", stderr: "", exitCode: 0)
        },
        monotonicSeconds: { 0 },
        load: { nil })
}

private func scratchPackage() throws -> URL {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("qg-build-warm-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try "// swift-tools-version: 6.0\n".write(
        to: root.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)
    return root
}

@Suite("build: warm runs exactly the build the check runs")
struct BuildWarmTests {

    private func configuration(root: URL) -> Configuration {
        var configuration = Configuration()
        configuration.projectRoot = root
        configuration.traits = ["OAuth"]
        configuration.build = BuildCheckerConfig(solverExpressionTimeThreshold: 500)
        return configuration
    }

    @Test("Warm and check launch the same driver, arguments, directory and environment")
    func sameLaunch() async throws {
        let root = try scratchPackage()
        defer { try? FileManager.default.removeItem(at: root) } // silent: scratch cleanup
        let configuration = configuration(root: root)

        let seen = Invocations()
        let checker = BuildChecker(launcher: recordingLauncher(seen))
        _ = try checker.warm(configuration: configuration)
        _ = try await checker.check(configuration: configuration)

        let launches = seen.all
        try #require(launches.count == 2)
        let (warm, check) = (launches[0], launches[1])
        #expect(warm.executable == SwiftExecutable.path())
        #expect(warm.executable == check.executable)
        #expect(warm.arguments == check.arguments)
        #expect(warm.arguments == [
            "build", "--build-tests",
            "-Xswiftc", "-Xfrontend", "-Xswiftc", "-solver-expression-time-threshold=500",
            "--traits", "OAuth",
        ])
        #expect(warm.directory == check.directory)
        #expect(warm.environment == check.environment)
    }

    @Test("Warm gets at least the cold-tree budget, even when the check's history is short")
    func coldBudget() throws {
        let root = try scratchPackage()
        defer { try? FileManager.default.removeItem(at: root) } // silent: scratch cleanup
        CheckerBudget.record(5, named: "build", root: root.path)

        let seen = Invocations()
        _ = try BuildChecker(launcher: recordingLauncher(seen)).warm(configuration: configuration(root: root))

        #expect(seen.all.map(\.timeout) == [3_600])
        #expect(CheckerBudget.allowance(for: "build", root: root.path, configuration: Configuration()).seconds == 900)
    }

    @Test("A configured build budget larger than the cold figure is kept")
    func configuredBudgetKept() throws {
        var configuration = Configuration()
        configuration.budgets = try CheckerBudgetsConfig(["build": 7_200])
        let allowance = BuildChecker.warmAllowance(root: "/nonexistent", configuration: configuration)
        #expect(allowance.seconds == 7_200)
        #expect(allowance.source == .configured)
    }

    @Test("Warming records nothing: the check's history stays the check's")
    func recordsNothing() throws {
        let root = try scratchPackage()
        defer { try? FileManager.default.removeItem(at: root) } // silent: scratch cleanup

        _ = try BuildChecker(launcher: recordingLauncher(Invocations())).warm(configuration: configuration(root: root))

        #expect(CheckerBudget.lastSuccess(named: "build", root: root.path) == nil)
    }

    @Test("No Package.swift: nothing to warm, nothing launched")
    func noManifest() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("qg-build-warm-empty-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) } // silent: scratch cleanup

        let seen = Invocations()
        var configuration = Configuration()
        configuration.projectRoot = root
        let run = try BuildChecker(launcher: recordingLauncher(seen)).warm(configuration: configuration)

        #expect(run == nil)
        #expect(seen.all.isEmpty)
    }
}
