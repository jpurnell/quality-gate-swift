import Foundation
import QualityGateCore

/// How the mutation runs start a child process. A protocol so the orchestration can be tested without building.
public protocol MutationShell: Sendable {
    /// Runs `executable` with `arguments` in `directory`, stopping it after `timeout` seconds.
    func run(_ executable: String, _ arguments: [String], in directory: String, timeout: Double) -> StepResult
}

/// The real shell: `ProcessRunner`, a child environment without repository-scoped git variables, and a sweep of any
/// process still holding the scratch directory after a timeout.
public struct LiveShell: MutationShell {
    /// Creates the live shell.
    public init() {}

    /// Runs the step, merging stderr into the log, and sweeps stragglers after a timeout.
    public func run(_ executable: String, _ arguments: [String], in directory: String, timeout: Double) -> StepResult {
        let started = ProcessInfo.processInfo.systemUptime
        let environment = ChildProcessEnvironment.withoutGitRepositoryScope(ProcessInfo.processInfo.environment)
        do {
            // SAFETY: the executable is the toolchain's swift, git or xcrun; arguments are built by this module.
            let output = try ProcessRunner.run(
                executable, arguments: arguments, currentDirectory: directory, environment: environment,
                mergeStderr: true, timeout: timeout)
            let seconds = ProcessInfo.processInfo.systemUptime - started
            let timedOut = output.exitCode == 124 && seconds >= timeout * 0.98
            if timedOut { Self.sweep(directory) }
            return StepResult(exitCode: output.exitCode, timedOut: timedOut, seconds: seconds,
                              log: output.stdout + output.stderr)
        } catch {
            return StepResult(exitCode: -1, timedOut: false, seconds: ProcessInfo.processInfo.systemUptime - started,
                              log: "could not start \(executable): \(error.localizedDescription)")
        }
    }

    /// A timed-out `swift test` can leave its test runner behind, holding the build directory's lock. Anything whose
    /// command line names the scratch directory is ours and is stopped.
    static func sweep(_ directory: String) {
        guard directory.contains("/gate-mutation/") else { return }
        // SAFETY: pkill with a fixed path pattern under .build/gate-mutation, which only this module creates.
        _ = try? ProcessRunner.run("/usr/bin/pkill", arguments: ["-9", "-f", directory], timeout: 30) // silent: nothing left to stop is the usual case, and either way the next step reports what it finds
    }
}
