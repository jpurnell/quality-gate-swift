import Foundation
import QualityGateCore

/// Runs git about one directory and no other.
///
/// A hook exports `GIT_DIR` and `GIT_INDEX_FILE`, which would point every command at the
/// hook's repository whatever directory it was given; they are removed. The command is
/// started inside the directory, so it does not depend on where this process happens to be.
struct Git: Sendable {
    /// The environment git inherits, before the repository variables are removed.
    var environment: [String: String] = ProcessInfo.processInfo.environment

    func run(_ arguments: [String], in directory: String, timeout: TimeInterval = 300) throws -> ProcessRunner.Output {
        try ProcessRunner.run(
            "/usr/bin/env", arguments: ["git"] + arguments, currentDirectory: directory,
            environment: ChildProcessEnvironment.withoutGitRepositoryScope(environment), timeout: timeout)
    }
}
