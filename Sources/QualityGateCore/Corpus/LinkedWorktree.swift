import Foundation
import QualityGateLogging

/// Where a linked git worktree's main checkout is.
///
/// ## Why the gate needs to know
///
/// A linked worktree is a second view of one repository, and it is checked out wherever was
/// convenient: beside the main checkout, or several directories below it. A path written
/// relative to the project root was written for the main checkout, and from a worktree at
/// `<repo>/.claude/worktrees/<name>` the same `../corpus` is a different directory — one that
/// does not exist. ``CorpusLocation`` uses this to try the path again from where it was meant.
public enum LinkedWorktree {

    /// The question, as a function, so resolution can be tested without a repository.
    ///
    /// Given a directory, returns the directory at the same place in the main checkout when
    /// the given one is inside a linked worktree, and `nil` otherwise.
    public typealias Lookup = @Sendable (_ directory: URL) -> URL?

    private static let logger = Logger(subsystem: "com.quality-gate.core", category: "LinkedWorktree")

    /// Asks git, in one call, for the three facts that decide it.
    ///
    /// `--git-dir` and `--git-common-dir` are the same directory everywhere except in a linked
    /// worktree, where the first is `<main>/.git/worktrees/<name>` and the second is
    /// `<main>/.git`. A submodule also has a `.git` *file*, and is not a linked worktree; this
    /// comparison tells them apart where reading the file would not. `--show-prefix` is the
    /// directory's place below the top of its checkout, so a project that is not at the top maps
    /// to the same place below the main one.
    ///
    /// `nil` for the main checkout, an ordinary clone, a directory outside any repository, and
    /// whenever git cannot be run — every case in which there is nowhere else to look.
    public static let mainCheckout: Lookup = { directory in
        let output: ProcessRunner.Output
        do {
            output = try ProcessRunner.run(
                "/usr/bin/git",
                arguments: [
                    "-C", directory.path, "rev-parse", "--path-format=absolute",
                    "--git-dir", "--git-common-dir", "--show-prefix",
                ],
                environment: GitProvenance.scrubbedGitEnvironment,
                timeout: 30)
        } catch {
            logger.debug(
                "git rev-parse could not run: \(error.localizedDescription, privacy: .public)")
            return nil
        }
        guard output.exitCode == 0 else { return nil }
        return mainCheckout(fromRevParse: output.stdout)
    }

    /// Reads the three lines `git rev-parse --git-dir --git-common-dir --show-prefix` prints.
    ///
    /// The prefix line is empty at the top of a checkout, so empty lines are kept.
    ///
    /// - Parameter output: git's standard output.
    /// - Returns: The matching directory in the main checkout, or `nil` when the two git
    ///   directories are the same or the output is not the three lines expected.
    static func mainCheckout(fromRevParse output: String) -> URL? {
        let lines = output.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        guard lines.count >= 3 else { return nil }
        let gitDirectory = lines[0]
        let commonDirectory = lines[1]
        guard gitDirectory.hasPrefix("/"), commonDirectory.hasPrefix("/") else { return nil }
        guard URL(fileURLWithPath: gitDirectory).standardizedFileURL.path
                != URL(fileURLWithPath: commonDirectory).standardizedFileURL.path else { return nil }

        let top = URL(fileURLWithPath: commonDirectory, isDirectory: true)
            .standardizedFileURL.deletingLastPathComponent()
        let prefix = lines[2].trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !prefix.isEmpty else { return top }
        return top.appendingPathComponent(prefix, isDirectory: true).standardizedFileURL
    }
}
