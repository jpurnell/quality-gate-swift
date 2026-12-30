import Foundation
import QualityGateCore
import QualityGateLogging

/// Which branch tips a forge records as merged. A squash merge leaves no other trace.
public protocol PullRequestSource: Sendable {
    /// Commit ids at the head of merged pull requests; empty when unknown.
    func mergedHeads(in repository: String) -> Set<String>
}

/// Asks GitHub through `gh`, when it is there.
public struct GitHubPullRequests: PullRequestSource {
    private static let logger = Logger(subsystem: "com.quality-gate", category: "GitHubPullRequests")

    /// Creates the source.
    public init() {}

    /// The merged heads `gh` reports, or none.
    public func mergedHeads(in repository: String) -> Set<String> {
        do {
            let result = try ProcessRunner.run(
                "/usr/bin/env",
                arguments: ["gh", "pr", "list", "--state", "merged", "--limit", "200", "--json", "headRefOid", "-q", ".[].headRefOid"],
                currentDirectory: repository,
                environment: ChildProcessEnvironment.withoutGitRepositoryScope(ProcessInfo.processInfo.environment),
                timeout: 60)
            guard result.exitCode == 0 else { return [] }
            return Set(result.stdout.split(whereSeparator: \.isNewline).map(String.init))
        } catch {
            Self.logger.info("gh unavailable: \(error.localizedDescription, privacy: .public)")
            return []
        }
    }
}

/// Removes what landed work leaves behind: its worktree, branches and build output.
///
/// A branch has landed when it had commits of its own and every one is on the default branch,
/// or a merged pull request records its tip. Anything else is kept.
///
/// ```swift
/// func preview(_ repository: String) -> [CleanupItem] {
///     LandedWork(repository: repository).plan()
/// }
/// ```
public struct LandedWork: Sendable {
    private static let logger = Logger(subsystem: "com.quality-gate", category: "LandedWork")

    /// One planned item and what happened to it.
    public struct Result: Sendable, Equatable {
        /// The item that was planned for removal.
        public let item: CleanupItem
        /// `nil` when it was removed; otherwise why it was not.
        public let failure: String?
    }

    private struct Worktree {
        var path = ""
        var branch: String?
        var locked = false
    }

    private let repository: String
    private let includeRemote: Bool
    private let includeBuild: Bool
    private let probe: any UsageProbe
    private let pullRequests: any PullRequestSource

    /// Creates a cleanup of the repository containing `repository`.
    public init(
        repository: String, includeRemote: Bool = false, includeBuild: Bool = false,
        probe: any UsageProbe = SystemUsageProbe(), pullRequests: any PullRequestSource = GitHubPullRequests()
    ) {
        self.repository = repository
        self.includeRemote = includeRemote
        self.includeBuild = includeBuild
        self.probe = probe
        self.pullRequests = pullRequests
    }

    /// The repositories directly below `root`, each once by its real path. A linked worktree
    /// is not one: its `.git` is a file.
    public static func repositories(under root: String) -> [String] {
        var found: Set<String> = []
        for entry in FileTreeWalker(root: root) where entry.level == 1 {
            let path = URL(fileURLWithPath: entry.path).resolvingSymlinksInPath().path
            var isDirectory: ObjCBool = false
            // SAFETY: read-only probe for a repository below the root the user named
            if FileManager.default.fileExists(atPath: path + "/.git", isDirectory: &isDirectory), isDirectory.boolValue {
                found.insert(path)
            }
        }
        return found.sorted()
    }

    /// Everything looked at, with what would be done. Fetches `origin`; deletes nothing.
    public func plan() -> [CleanupItem] {
        let worktrees = listWorktrees()
        guard let main = worktrees.first?.path else { return [] }
        guard git(["fetch", "-q", "--prune", "origin"], in: main) != nil else {
            return [CleanupItem(kind: .repository, path: main, decision: .keep(.fetchFailed))]
        }
        let base = line(["symbolic-ref", "-q", "--short", "refs/remotes/origin/HEAD"], in: main) ?? "origin/main"
        let defaultBranch = base.hasPrefix("origin/") ? String(base.dropFirst("origin/".count)) : base
        let merged = pullRequests.mergedHeads(in: main)
        let snapshot = probe.snapshot()

        var items: [CleanupItem] = []
        var held: Set<String> = [defaultBranch]
        if worktrees.dropFirst().contains(where: { !exists($0.path) }) {
            items.append(CleanupItem(kind: .staleRecords, path: main, decision: .remove(.staleRecord)))
        }
        if let branch = worktrees.first?.branch { held.insert(branch) }
        for worktree in worktrees.dropFirst() {
            guard exists(worktree.path) else { continue }
            let decision = judge(worktree, base: base, merged: merged, snapshot: snapshot, main: main)
            if case .keep = decision, let branch = worktree.branch { held.insert(branch) }
            items.append(CleanupItem(
                kind: .worktree, path: worktree.path, branch: worktree.branch, decision: decision))
        }

        items += landedBranchItems(held: held, base: base, merged: merged, main: main)

        if includeBuild, exists(main + "/.build") {
            items.append(CleanupItem(
                kind: .buildOutput, path: main + "/.build", decision: judgeBuild(main, snapshot: snapshot)))
        }
        return items
    }

    /// The local branches, not held by a worktree, whose work has landed on `base` — and,
    /// when remote cleanup is included, their `origin` counterparts.
    private func landedBranchItems(
        held: Set<String>, base: String, merged: Set<String>, main: String
    ) -> [CleanupItem] {
        var items: [CleanupItem] = []
        let branches = (git(["for-each-ref", "--format=%(refname:short)", "refs/heads"], in: main) ?? "")
            .split(whereSeparator: \.isNewline).map(String.init)
        let doomed = branches.filter { !held.contains($0) && hasLanded($0, base: base, merged: merged, in: main) }
        // Remote branches first: deleting a local branch loses the reflog that shows it carried work.
        if includeRemote {
            for branch in doomed where git(["merge-base", "--is-ancestor", "origin/\(branch)", base], in: main) != nil {
                items.append(CleanupItem(kind: .remoteBranch, path: main, branch: branch, decision: .remove(.landed)))
            }
        }
        items += doomed.map { CleanupItem(kind: .branch, path: main, branch: $0, decision: .remove(.landed)) }
        return items
    }

    /// Removes what `items` marked, in order. A refusal from git or a hook is reported, not forced.
    public func apply(_ items: [CleanupItem]) -> [Result] {
        items.compactMap { item in
            guard case .remove = item.decision else { return nil }
            return Result(item: item, failure: remove(item))
        }
    }

    // MARK: - Judging

    private func judge(
        _ worktree: Worktree, base: String, merged: Set<String>, snapshot: UsageSnapshot?, main: String
    ) -> Decision {
        if worktree.locked { return .keep(.locked) }
        guard let branch = worktree.branch else { return .keep(.detached) }
        guard hasLanded(branch, base: base, merged: merged, in: main) else { return .keep(.notLanded) }
        guard let snapshot else { return .keep(.probeFailed) }
        if snapshot.uses(worktree.path) { return .keep(.inUse) }
        guard let changes = git(["status", "--porcelain", "--untracked-files=all"], in: worktree.path),
              changes.isEmpty else { return .keep(.uncommitted) }
        guard let ignored = git(["status", "--porcelain", "--ignored"], in: worktree.path),
              !holdsUnknownIgnored(ignored) else { return .keep(.unknownIgnored) }
        guard let config = cleanConfig(of: worktree.path) else { return .keep(.unreadableConfig) }
        if config.preserve.contains(where: { exists(worktree.path + "/" + $0) }) { return .keep(.preserved) }
        return .remove(.landed)
    }

    private func judgeBuild(_ main: String, snapshot: UsageSnapshot?) -> Decision {
        guard let config = cleanConfig(of: main) else { return .keep(.unreadableConfig) }
        if config.keepBuild { return .keep(.configuredKeep) }
        guard let snapshot else { return .keep(.probeFailed) }
        return snapshot.uses(main) ? .keep(.inUse) : .remove(.landed)
    }

    private func holdsUnknownIgnored(_ status: String) -> Bool {
        let regenerable: Set<String> = [".build", ".swiftpm", "node_modules", "DerivedData"]
        return status.split(whereSeparator: \.isNewline).filter { $0.hasPrefix("!! ") }.contains { entry in
            let path = String(entry.dropFirst(3))
            let name = (path as NSString).lastPathComponent
            if name == ".DS_Store" { return false }
            return !(path.hasSuffix("/") && regenerable.contains(name))
        }
    }

    private func hasLanded(_ branch: String, base: String, merged: Set<String>, in main: String) -> Bool {
        if let tip = line(["rev-parse", branch], in: main), merged.contains(tip) { return true }
        // A branch nobody has committed to is an ancestor of the base too.
        let history = git(["reflog", "show", "--format=%gs", "refs/heads/\(branch)"], in: main) ?? ""
        let worked = history.split(whereSeparator: \.isNewline).contains {
            $0.hasPrefix("commit") || $0.hasPrefix("cherry-pick") || $0.hasPrefix("rebase")
        }
        guard worked, let picks = git(["cherry", base, branch], in: main) else { return false }
        let lines = picks.split(whereSeparator: \.isNewline)
        if lines.contains(where: { $0.hasPrefix("+") }) { return false }
        // `cherry` lists no merge commits. With nothing listed, only containment proves it.
        return !lines.isEmpty || git(["merge-base", "--is-ancestor", branch, base], in: main) != nil
    }

    // MARK: - Removing

    private func remove(_ item: CleanupItem) -> String? {
        switch item.kind {
        case .repository:
            return nil
        case .staleRecords:
            return run(["worktree", "prune"], in: item.path)
        case .worktree:
            guard let snapshot = probe.snapshot(), !snapshot.uses(item.path) else { return "in use" }
            let build = item.path + "/.build"
            if exists(build), case .kept(let reason) = Remover().remove(build, project: item.path, preserve: []) {
                return reason.rawValue
            }
            return run(["worktree", "remove", item.path], in: listWorktrees().first?.path ?? repository)
        case .remoteBranch:
            return run(["push", "-q", "origin", "--delete", item.branch ?? ""], in: item.path, timeout: 1_800)
        case .branch:
            return run(["branch", "-q", "-D", item.branch ?? ""], in: item.path)
        case .buildOutput:
            let project = (item.path as NSString).deletingLastPathComponent
            guard let config = cleanConfig(of: project) else { return KeepReason.unreadableConfig.rawValue }
            switch Remover().remove(item.path, project: project, preserve: config.preserve) {
            case .removed: return nil
            case .kept(let reason): return reason.rawValue
            case .failed(let why): return why
            }
        }
    }

    // MARK: - Git

    private func listWorktrees() -> [Worktree] {
        guard let text = git(["worktree", "list", "--porcelain"], in: repository) else { return [] }
        var result: [Worktree] = []
        var current = Worktree()
        for line in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            if line.hasPrefix("worktree ") { current.path = String(line.dropFirst("worktree ".count)) }
            if line.hasPrefix("branch refs/heads/") { current.branch = String(line.dropFirst("branch refs/heads/".count)) }
            if line.hasPrefix("locked") { current.locked = true }
            if line.isEmpty, !current.path.isEmpty {
                result.append(current)
                current = Worktree()
            }
        }
        if !current.path.isEmpty { result.append(current) }
        return result
    }

    /// Standard output, or `nil` when git failed.
    private func git(_ arguments: [String], in directory: String) -> String? {
        do {
            let result = try Git().run(arguments, in: directory)
            return result.exitCode == 0 ? result.stdout : nil
        } catch {
            Self.logger.warning("git failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    private func line(_ arguments: [String], in directory: String) -> String? {
        let text = git(arguments, in: directory)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return text?.isEmpty == false ? text : nil
    }

    /// `nil` on success, otherwise what git said.
    private func run(_ arguments: [String], in directory: String, timeout: TimeInterval = 300) -> String? {
        do {
            // The working directory is the repository itself: hooks expect to run inside it.
            let result = try Git().run(arguments, in: directory, timeout: timeout)
            if result.exitCode == 0 { return nil }
            return String(result.stderr.trimmingCharacters(in: .whitespacesAndNewlines).suffix(400))
        } catch {
            Self.logger.warning("git failed: \(error.localizedDescription, privacy: .public)")
            return error.localizedDescription
        }
    }

    private func exists(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: path) // SAFETY: read-only probe inside a repository the user named
    }

    private func cleanConfig(of project: String) -> CleanConfig? {
        do {
            return try Configuration.load(from: project + "/.quality-gate.yml").clean
        } catch {
            Self.logger.warning("Unreadable configuration: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }
}
