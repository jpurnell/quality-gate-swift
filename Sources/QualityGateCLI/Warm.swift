import ArgumentParser
import BuildChecker
import Foundation
import QualityGateCore
import QualityGateLogging

/// `quality-gate warm` — compile what the `build` checker is about to compile, without a verdict.
///
/// The git hooks run this before the gate, so that compiling a cold tree happens outside the
/// `build` checker's budget. It is the checker's own launch (`BuildChecker.warm(configuration:)`):
/// the same `swift`, arguments and environment. The hooks used to warm with a `swift build
/// --build-tests` of their own, which took `swift` from the hook's `PATH` and passed none of
/// the configured traits or flags; whenever either differed, the check rebuilt everything under
/// its timer regardless.
///
/// Always exits 0 once the build has been started, whatever the build's own result: a failing
/// build is the `build` checker's finding to report, with its diagnostics. An unreadable
/// configuration, or a `swift` that cannot be started, still fails.
struct Warm: AsyncParsableCommand {

    private static let logger = Logger(subsystem: "com.quality-gate", category: "WarmCommand")

    static let configuration = CommandConfiguration(
        commandName: "warm",
        abstract: "Compile what the build checker would, without judging it (what the git hooks run first).",
        discussion: """
            Runs the build checker's own `swift build` — the same swift, --build-tests, configured traits and \
            build flags — under the cold-tree budget, and records nothing. Exits 0 once the build ran, pass or \
            fail: judging it is the build checker's job.
            """)

    @Option(name: .shortAndLong, help: "Path to configuration file")
    var config: String = ".quality-gate.yml"

    func run() async throws {
        let configuration = try LayeredConfig.resolve(repoConfigPath: config).configuration
        guard let run = try BuildChecker().warm(configuration: configuration) else {
            print("warm: no Package.swift here; nothing to build.")
            return
        }
        let outcome = run.exitCode == 0 ? "built" : "build exited \(run.exitCode); the build checker will report why"
        print("warm: \(run.command) — \(outcome) in \(Int(run.elapsed.rounded()))s")
        Self.logger.info("warm: \(run.command, privacy: .public) exited \(run.exitCode, privacy: .public)")
    }
}
