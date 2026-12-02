import Foundation

/// What a scrub removes, as paths. Built from findings; never holds a matched value.
public struct ScrubPlan: Sendable, Equatable {
    private let exact: Set<[UInt8]>
    private let directories: [[UInt8]]

    /// A plan that drops the given files and everything below the given top-level directories.
    ///
    /// - Parameters:
    ///   - dropPaths: Exact repository-relative paths.
    ///   - dropDirectories: Top-level directories; everything below each is dropped. A nested directory of the same name is
    ///     not (`Sources/Foo/project/` is a module).
    public init(dropPaths: [String] = [], dropDirectories: [String] = []) {
        exact = Set(dropPaths.map { Array($0.utf8) })
        directories = dropDirectories.map { Array(($0 + "/").utf8) }
    }

    /// The plan that removes companion content: what `disclosure.companion-content` reports.
    public static var companion: ScrubPlan {
        ScrubPlan(dropPaths: StructuralRules.companionFiles.sorted(), dropDirectories: ["project"])
    }

    /// Whether a path is to be dropped.
    func shouldDrop(_ path: [UInt8]) -> Bool {
        exact.contains(path) || directories.contains { path.starts(with: $0) }
    }
}

/// What a scrub did, in counts. Names no path and no value.
public struct ScrubReport: Equatable, Sendable {
    /// File changes removed because their path was dropped.
    public var changesDropped = 0
    /// Commits that became empty and were removed.
    public var commitsPruned = 0
    /// Merge commits that lost a parent because it was pruned into another.
    public var mergesCollapsed = 0
    /// Refs and annotated tags that pointed at nothing once their commit was gone.
    public var refsDropped = 0

    /// Creates a zero report.
    public init() {}
}

/// Why a scrub could not express a commit.
public enum ScrubError: Error, Equatable, Sendable, CustomStringConvertible {
    /// A merge's first parent was pruned away entirely while another parent was not. The merge's changes are recorded
    /// against its first parent, so reparenting it would change its tree.
    case firstParentPruned

    /// A human-readable summary.
    public var description: String {
        switch self {
        case .firstParentPruned: return "a merge whose first parent was removed entirely cannot be rewritten without changing its tree"
        }
    }
}

extension FastExportFileChange {
    /// The path the change lands on (the destination of a copy or rename); empty for `deleteAll`.
    var pathBytes: [UInt8] {
        switch self {
        case .modify(_, _, let path): return path
        case .delete(let path): return path
        case .copy(_, let to): return to
        case .rename(_, let to): return to
        case .deleteAll: return []
        }
    }
}

/// Applies a ``ScrubPlan`` to a stream, one command at a time.
///
/// Stateful: it remembers which commits it removed and what each now stands for, so a later `from` or `merge` resolves to the
/// nearest surviving ancestor.
public final class ScrubTransform {
    private let plan: ScrubPlan
    /// A removed commit's mark, to the surviving mark it stands for.
    private var stands: [String: String] = [:]
    /// Removed commits with no surviving ancestor at all.
    private var vanished: Set<String> = []

    /// What has been done so far.
    public private(set) var report = ScrubReport()

    /// Creates a transform for `plan`.
    public init(plan: ScrubPlan) { self.plan = plan }

    /// `nil` when the mark names a commit that was removed with nothing left before it.
    private func resolve(_ mark: String) -> String? {
        if vanished.contains(mark) { return nil }
        return stands[mark] ?? mark
    }

    /// The commands to write in place of `event`.
    public func apply(_ event: FastExportEvent) throws -> [FastExportEvent] {
        switch event {
        case .blob: return [event]
        case .commit(let commit): return try apply(commit)
        case .tag(var tag):
            guard let from = tag.from else { return [event] }
            guard let target = resolve(from) else {
                report.refsDropped += 1
                return []
            }
            tag.from = target
            return [.tag(tag)]
        case .reset(var reset):
            guard let from = reset.from else { return [event] }
            guard let target = resolve(from) else {
                report.refsDropped += 1
                return []
            }
            reset.from = target
            return [.reset(reset)]
        }
    }

    private func apply(_ original: FastExportCommit) throws -> [FastExportEvent] {
        var commit = original
        commit.changes = original.changes.compactMap(filter)
        report.changesDropped += original.changes.count - commit.changes.count

        // Parents, resolved to what survives.
        var newFrom: String?
        if let from = original.from {
            guard let first = resolve(from) else {
                if original.merges.contains(where: { resolve($0) != nil }) { throw ScrubError.firstParentPruned }
                commit.from = nil
                commit.merges = []
                return finish(commit, original: original, parent: nil)
            }
            newFrom = first
        }
        var merges: [String] = []
        for merge in original.merges {
            guard let target = resolve(merge), target != newFrom, !merges.contains(target) else { continue }
            merges.append(target)
        }
        if merges.count < original.merges.count { report.mergesCollapsed += 1 }
        commit.from = newFrom
        commit.merges = merges
        return finish(commit, original: original, parent: newFrom)
    }

    /// Keeps the commit, or removes it when its changes were all dropped.
    private func finish(_ commit: FastExportCommit, original: FastExportCommit, parent: String?) -> [FastExportEvent] {
        let becameEmpty = !original.changes.isEmpty && commit.changes.isEmpty
        guard becameEmpty, commit.merges.isEmpty, let mark = original.mark else { return [.commit(commit)] }
        report.commitsPruned += 1
        guard let parent else {
            vanished.insert(mark)
            // git exports a commit reachable only from a tag as `commit refs/tags/<name>`: with nothing before it, the tag has
            // nowhere to point. A branch is different: later commits on it still create it.
            if original.ref.hasPrefix("refs/tags/") { report.refsDropped += 1 }
            return []
        }
        stands[mark] = parent
        // The ref may exist only because of this commit (the first on a branch): point it at what survives.
        return [.reset(FastExportReset(ref: original.ref, from: parent))]
    }

    /// The change to write, or `nil` when it is dropped.
    private func filter(_ change: FastExportFileChange) -> FastExportFileChange? {
        switch change {
        case .modify(_, _, let path), .delete(let path):
            return plan.shouldDrop(path) ? nil : change
        case .copy(let from, let to):
            return plan.shouldDrop(from) || plan.shouldDrop(to) ? nil : change
        case .rename(let from, let to):
            if plan.shouldDrop(from) { return nil }
            return plan.shouldDrop(to) ? .delete(from) : change
        case .deleteAll:
            return change
        }
    }
}

/// What a scrub produced.
public struct ScrubResult: Equatable, Sendable {
    /// Commands read and written.
    public var summary: RewriteSummary
    /// What the plan removed.
    public var report: ScrubReport
}

/// Rewrites a repository into a new one with a plan applied.
public enum Scrubber {

    /// Applies `plan` to the branches and tags of `source`, writing a new bare repository at `destination`.
    ///
    /// - Parameters:
    ///   - source: A repository. Never written to.
    ///   - destination: Where the new repository goes; must not exist or be empty.
    ///   - plan: What to remove.
    /// - Returns: The counts, and what the plan removed.
    /// - Throws: ``RewriteError``, ``FastExportError`` or ``ScrubError``.
    public static func scrub(source: String, into destination: String, plan: ScrubPlan) throws -> ScrubResult {
        let transform = ScrubTransform(plan: plan)
        let summary = try RewriteEngine.rewrite(source: source, into: destination, transform: transform.apply)
        return ScrubResult(summary: summary, report: transform.report)
    }
}
