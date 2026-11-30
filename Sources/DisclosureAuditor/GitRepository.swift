import Foundation
import ProcessKernel
import QualityGateLogging

/// A bounded subprocess whose stdout is wanted on success.
enum Subprocess {
    struct Failed: Error { let status: Int32 }

    /// Runs an executable and returns its trimmed stdout.
    ///
    /// - Throws: ``Failed`` on a non-zero exit, or what the runner throws.
    static func output(_ path: String, _ arguments: [String], timeout: TimeInterval = 60) throws -> String {
        let result = try ProcessRunner.run(path, arguments: arguments, environment: scrubbedEnvironment(), timeout: timeout)
        guard result.exitCode == 0 else { throw Failed(status: result.exitCode) }
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The environment minus every `GIT_*` variable, so an ambient repository set by a hook cannot redirect git.
    static func scrubbedEnvironment() -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        for key in environment.keys where key.hasPrefix("GIT_") { environment[key] = nil }
        return environment
    }
}

/// Read-only questions put to one git repository.
///
/// Nothing here writes. In particular it never runs `git status` or `git diff`, which refresh the index, so surveying a
/// repository leaves every ref and the working tree byte-identical.
public struct GitRepository: Sendable {

    private static let logger = Logger(subsystem: "com.quality-gate", category: "DisclosureGit")

    /// The repository's working directory.
    public let root: String

    /// Creates a handle on the repository at `root`.
    public init(root: String) { self.root = root }

    /// The repository's directory name.
    public var name: String { URL(fileURLWithPath: root).lastPathComponent }

    /// Runs git in the repository. `nil` on any failure, which callers treat as *no evidence*, never as *clean*.
    func git(_ arguments: [String], timeout: TimeInterval = 180) -> String? {
        do {
            let result = try ProcessRunner.run(
                "/usr/bin/git", arguments: ["-C", root] + arguments, environment: Subprocess.scrubbedEnvironment(),
                timeout: timeout)
            guard result.exitCode == 0 else {
                Self.logger.debug("git \(arguments.first ?? "", privacy: .public) exited \(result.exitCode, privacy: .public)")
                return nil
            }
            return result.stdout
        } catch {
            Self.logger.debug("git could not run: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Whether `root` is the top of a git working tree.
    public var isRepository: Bool { git(["rev-parse", "--git-dir"]) != nil }

    /// Whether history is incomplete, so a scan of it cannot be called a scan of it.
    public var isShallow: Bool { git(["rev-parse", "--is-shallow-repository"])?.trimmingCharacters(in: .whitespacesAndNewlines) == "true" }

    /// Whether the repository has any commit.
    public var hasCommits: Bool { git(["rev-parse", "--verify", "-q", "HEAD"]) != nil }

    /// Tracked paths (the index), as `git ls-files` lists them.
    public func trackedFiles() -> [String]? {
        guard let out = git(["ls-files", "-z"]) else { return nil }
        return out.split(separator: "\0").map(String.init)
    }

    /// Whether any remote is configured.
    public var hasRemote: Bool { !(git(["remote"])?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) }

    /// Commits reachable from any ref, oldest first.
    public func allCommits() -> [String]? {
        guard let out = git(["rev-list", "--all", "--reverse"]) else { return nil }
        return out.split(whereSeparator: \.isNewline).map(String.init)
    }

    /// Commits no remote-tracking ref contains: those nobody else can have seen. `nil` when there is no remote, because
    /// then "unpushed" is not knowable.
    public func unpushedCommits() -> Set<String>? {
        guard hasRemote, let out = git(["rev-list", "--all", "--not", "--remotes"]) else { return nil }
        return Set(out.split(whereSeparator: \.isNewline).map(String.init))
    }

    /// Commits whose diff touches a line matching `pattern` (a POSIX extended regex), oldest first.
    ///
    /// git does the scan; only hashes come back, so no matched text ever reaches this process. With `among`, only those
    /// commits are examined (`--no-walk`), which is how a large history is split across processes.
    public func commitsTouching(
        pattern: String, ignoreCase: Bool, excluding paths: [String] = [], among: [String]? = nil
    ) -> [String]? {
        var arguments = ["log", "--format=%H"]
        if let among {
            guard !among.isEmpty else { return [] }
            arguments += ["--no-walk=unsorted"]
        } else {
            arguments += ["--all", "--reverse"]
        }
        if ignoreCase { arguments.append("-i") }
        arguments.append("-G" + pattern)
        if let among { arguments += among }
        if !paths.isEmpty { arguments += ["--", "."] + paths.map { ":(exclude)" + $0 } }
        guard let out = git(arguments) else { return nil }
        return out.split(whereSeparator: \.isNewline).map(String.init)
    }

    /// The lines each of `commits` added (without their `+`), zero context, each with the file it was added to.
    ///
    /// One git invocation for the whole batch, so the cost is the diffs and not the process starts. Callers batch to keep
    /// the output bounded by the size of a few commits, never by the size of history.
    public func addedLines(in commits: [String]) -> [(commit: String, path: String, line: String)]? {
        guard !commits.isEmpty else { return [] }
        guard let out = git(["show", "-U0", "--format=%x01%H", "--no-color", "--no-ext-diff"] + commits) else { return nil }
        var lines: [(String, String, String)] = []
        var commit = ""
        var path = ""
        for line in out.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            if line.hasPrefix("\u{01}") {
                commit = String(line.dropFirst())
                path = ""
            } else if line.hasPrefix("+++ ") {
                path = line.hasPrefix("+++ b/") ? String(line.dropFirst(6)) : ""
            } else if line.hasPrefix("+") {
                lines.append((commit, path, String(line.dropFirst())))
            }
        }
        return lines
    }

    /// Commits that first added a path matching one of the pathspecs, oldest first.
    public func commitsAdding(pathspecs: [String]) -> [String]? {
        guard let out = git(["log", "--all", "--reverse", "--diff-filter=A", "--format=%H", "--"] + pathspecs) else { return nil }
        var seen = Set<String>()
        return out.split(whereSeparator: \.isNewline).map(String.init).filter { seen.insert($0).inserted }
    }

    /// Each commit's full message, oldest first.
    public func commitMessages() -> [(hash: String, message: String)]? {
        guard let out = git(["log", "--all", "--reverse", "--format=%x01%H%x02%B"]) else { return nil }
        return out.split(separator: "\u{01}").compactMap { chunk in
            let parts = chunk.split(separator: "\u{02}", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { return nil }
            return (String(parts[0]), String(parts[1]))
        }
    }

    /// Each commit's author and committer address, oldest first.
    public func commitAddresses() -> [(hash: String, author: String, committer: String)]? {
        guard let out = git(["log", "--all", "--reverse", "--format=%H%x09%ae%x09%ce"]) else { return nil }
        return out.split(whereSeparator: \.isNewline).compactMap { line in
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard parts.count == 3 else { return nil }
            return (String(parts[0]), String(parts[1]), String(parts[2]))
        }
    }
}
