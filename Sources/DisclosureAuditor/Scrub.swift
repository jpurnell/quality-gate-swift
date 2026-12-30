import Foundation

/// The name and address a commit is rewritten to.
public struct ScrubIdentity: Sendable, Equatable {
    /// The display name.
    public let name: String
    /// The address, normally a no-reply one.
    public let email: String

    /// Creates an identity.
    public init(name: String, email: String) {
        self.name = name
        self.email = email
    }
}

/// What a scrub removes, as paths, trailers and identities. Built from findings; never holds a matched value.
public struct ScrubPlan: Sendable, Equatable {
    private let exact: Set<[UInt8]>
    private let directories: [[UInt8]]
    private let trailerKeys: Set<String>
    private let identityMap: [String: ScrubIdentity]
    private let fallbackIdentity: ScrubIdentity?
    private let replacer: TermReplacer
    /// Blobs larger than this are passed through unchanged and counted as unscanned.
    let maximumBlobBytes: Int

    /// A plan that drops the given files and everything below the given top-level directories.
    ///
    /// - Parameters:
    ///   - dropPaths: Exact repository-relative paths.
    ///   - dropDirectories: Top-level directories; everything below each is dropped. A nested directory of the same name is
    ///     not (`Sources/Foo/project/` is a module).
    ///   - stripTrailers: Trailer keys to remove from the last paragraph of every message, matched without regard to case.
    ///   - identityMap: Replacement identities for exact addresses (keys lowercased), applied first.
    ///   - fallbackIdentity: What every other address that is not a no-reply address becomes. `nil` leaves addresses alone.
    ///   - replacements: Private names to replace with their public descriptions, in blobs and messages. Held in memory only and
    ///     never reported; a report names a term by its ordinal.
    ///   - maximumBlobBytes: The largest blob read into memory to be rewritten.
    public init(
        dropPaths: [String] = [], dropDirectories: [String] = [], stripTrailers: [String] = [],
        identityMap: [String: ScrubIdentity] = [:], fallbackIdentity: ScrubIdentity? = nil,
        replacements: [ScrubReplacement] = [], maximumBlobBytes: Int = 64 << 20
    ) {
        replacer = TermReplacer(rules: replacements)
        self.maximumBlobBytes = maximumBlobBytes
        exact = Set(dropPaths.map { Array($0.utf8) })
        directories = dropDirectories.map { Array(($0 + "/").utf8) }
        trailerKeys = Set(stripTrailers.map { $0.lowercased() })
        self.identityMap = Dictionary(uniqueKeysWithValues: identityMap.map { ($0.key.lowercased(), $0.value) })
        self.fallbackIdentity = fallbackIdentity
    }

    /// The plan that removes companion content: what `disclosure.companion-content` reports.
    public static var companion: ScrubPlan {
        ScrubPlan(dropPaths: StructuralRules.companionFiles.sorted(), dropDirectories: ["project"])
    }

    /// What `scrub` does by default: removes companion content, strips the forbidden trailers, and, when given, rewrites
    /// addresses and replaces the mapped names.
    ///
    /// - Parameters:
    ///   - trailers: The forbidden trailer keys.
    ///   - identity: What every non-no-reply address becomes; `nil` leaves addresses alone.
    ///   - replacements: The mapped private names.
    public static func standard(trailers: [String], identity: ScrubIdentity?, replacements: [ScrubReplacement]) -> ScrubPlan {
        ScrubPlan(
            dropPaths: StructuralRules.companionFiles.sorted(), dropDirectories: ["project"], stripTrailers: trailers,
            fallbackIdentity: identity, replacements: replacements)
    }

    /// The message with this plan's trailers removed, or the same bytes when there is nothing to do.
    ///
    /// - Returns: The new bytes and the number of trailer lines removed; `nil` when the message is not valid UTF-8, because
    ///   rewriting text we cannot read would risk changing what we did not mean to.
    func strip(message: [UInt8]) -> (bytes: [UInt8], removed: Int)? {
        guard !trailerKeys.isEmpty else { return (message, 0) }
        guard let text = String(bytes: message, encoding: .utf8) else { return nil }
        let result = StructuralRules.strippingTrailers(from: text, keys: trailerKeys)
        return result.removed == 0 ? (message, 0) : (Array(result.message.utf8), result.removed)
    }

    /// The identity (`Name <address> time zone`) rewritten, or `nil` when it stays as it is.
    func rewrite(identity: [UInt8]) -> [UInt8]? {
        guard let close = identity.lastIndex(of: 0x3E), let open = identity[..<close].lastIndex(of: 0x3C) else { return nil }
        let address = String(decoding: identity[(open + 1)..<close], as: UTF8.self)
        let replacement: ScrubIdentity
        if let mapped = identityMap[address.lowercased()] {
            replacement = mapped
        } else if let fallback = fallbackIdentity, !StructuralRules.isNoReply(address) {
            replacement = fallback
        } else {
            return nil
        }
        return Array("\(replacement.name) <\(replacement.email)>".utf8) + Array(identity[(close + 1)...])
    }

    /// Replaces mapped terms in `bytes`.
    func replace(in bytes: [UInt8]) -> TermReplacer.Outcome { replacer.apply(to: bytes) }

    /// Whether the plan replaces any term.
    var replacesTerms: Bool { !replacer.isEmpty }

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
    /// Trailer lines removed from commit and tag messages.
    public var trailersStripped = 0
    /// Author, committer and tagger identities rewritten.
    public var identitiesRewritten = 0
    /// Messages left unchanged because they are not valid UTF-8.
    public var messagesSkipped = 0
    /// Mapped terms replaced, by the term's position in the terms file.
    public var replacements: [Int: Int] = [:]
    /// Occurrences of a mapped term left because they are part of a longer name, by ordinal. A surprising number here is a
    /// reason to read before adopting.
    public var neighboursLeft: [Int: Int] = [:]
    /// Binary blobs not searched for names.
    public var blobsSkippedBinary = 0
    /// Blobs over the size cap, passed through unsearched. A scrub with any is not complete.
    public var blobsSkippedLarge = 0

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
    fileprivate let plan: ScrubPlan
    /// When extracting: the prefix to remove from kept paths. `nil` when scrubbing.
    fileprivate let extractPrefix: [UInt8]?
    /// A removed commit's mark, to the surviving mark it stands for.
    private var stands: [String: String] = [:]
    /// Removed commits with no surviving ancestor at all.
    private var vanished: Set<String> = []
    /// Tag refs that pointed at nothing once their commit was gone, unless a later command creates them again.
    private var lostRefs: Set<String> = []

    /// What has been done so far.
    public private(set) var report = ScrubReport()

    /// Creates a transform that removes what `plan` names.
    public init(plan: ScrubPlan) {
        self.plan = plan
        extractPrefix = nil
    }

    /// Creates the opposite transform: it keeps *only* what `plan` names, so the history of the dropped paths can be carried to
    /// a private companion repository. Messages, trailers and identities are kept as written, since the destination is private.
    ///
    /// - Parameters:
    ///   - plan: Names what to keep.
    ///   - prefix: A directory prefix to remove from kept paths (`project/` becomes the root). Paths outside it
    ///     (`HANDOFF.md`) stay where they are.
    public init(plan: ScrubPlan, extractingWithPrefix prefix: String) {
        self.plan = plan
        extractPrefix = Array(prefix.utf8)
    }

    /// `nil` when the mark names a commit that was removed with nothing left before it.
    private func resolve(_ mark: String) -> String? {
        if vanished.contains(mark) { return nil }
        return stands[mark] ?? mark
    }

    /// The commands to write in place of `event`.
    public func apply(_ event: FastExportEvent) throws -> [FastExportEvent] {
        switch event {
        case .blob(let blob): return applyBlob(blob)
        case .commit(let commit): return try apply(commit)
        case .tag(let tag): return applyTag(tag)
        case .reset(let reset): return applyReset(reset)
        }
    }

    private func applyBlob(_ original: FastExportBlob) -> [FastExportEvent] {
        guard extractPrefix == nil, plan.replacesTerms else { return [.blob(original)] }
        var blob = original
        if blob.data.prefix(8192).contains(0) {
            report.blobsSkippedBinary += 1
        } else if blob.data.count > plan.maximumBlobBytes {
            report.blobsSkippedLarge += 1
        } else {
            blob.data = replace(blob.data)
        }
        return [.blob(blob)]
    }

    private func applyTag(_ original: FastExportTag) -> [FastExportEvent] {
        var tag = original
        if let from = tag.from {
            guard let target = resolve(from) else {
                lose("refs/tags/" + tag.name)
                return []
            }
            tag.from = target
        }
        restore("refs/tags/" + tag.name)
        if extractPrefix == nil {
            tag.message = message(tag.message)
            tag.tagger = identity(tag.tagger)
        }
        return [.tag(tag)]
    }

    private func applyReset(_ original: FastExportReset) -> [FastExportEvent] {
        guard let from = original.from else { return [.reset(original)] }
        guard let target = resolve(from) else {
            lose(original.ref)
            return []
        }
        restore(original.ref)
        var reset = original
        reset.from = target
        return [.reset(reset)]
    }

    /// A tag ref has nothing to point at. Counted only if nothing creates it again: git exports a commit reachable from a tag
    /// as `commit refs/tags/<name>` even when the annotated tag follows.
    private func lose(_ ref: String) {
        guard lostRefs.insert(ref).inserted else { return }
        report.refsDropped += 1
    }

    private func restore(_ ref: String) {
        if lostRefs.remove(ref) != nil { report.refsDropped -= 1 }
    }

    private func replace(_ bytes: [UInt8]) -> [UInt8] {
        let outcome = plan.replace(in: bytes)
        for (ordinal, count) in outcome.replaced { report.replacements[ordinal, default: 0] += count }
        for (ordinal, count) in outcome.neighboursLeft { report.neighboursLeft[ordinal, default: 0] += count }
        return outcome.bytes
    }

    private func message(_ bytes: [UInt8]) -> [UInt8] {
        guard let result = plan.strip(message: bytes) else {
            report.messagesSkipped += 1
            return replace(bytes)
        }
        report.trailersStripped += result.removed
        return replace(result.bytes)
    }

    private func identity(_ bytes: [UInt8]?) -> [UInt8]? {
        guard let bytes, let changed = plan.rewrite(identity: bytes) else { return bytes }
        report.identitiesRewritten += 1
        return changed
    }

    private func apply(_ original: FastExportCommit) throws -> [FastExportEvent] {
        var commit = original
        if extractPrefix == nil {
            commit.message = message(original.message)
            commit.author = identity(original.author)
            commit.committer = identity(original.committer) ?? original.committer
        }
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
        guard becameEmpty, commit.merges.isEmpty, let mark = original.mark else {
            restore(commit.ref)
            return [.commit(commit)]
        }
        report.commitsPruned += 1
        guard let parent else {
            vanished.insert(mark)
            // git exports a commit reachable only from a tag as `commit refs/tags/<name>`: with nothing before it, the tag has
            // nowhere to point. A branch is different: later commits on it still create it.
            if original.ref.hasPrefix("refs/tags/") { lose(original.ref) }
            return []
        }
        stands[mark] = parent
        restore(original.ref)
        // The ref may exist only because of this commit (the first on a branch): point it at what survives.
        return [.reset(FastExportReset(ref: original.ref, from: parent))]
    }

    /// The change to write, or `nil` when it is dropped.
    private func filter(_ change: FastExportFileChange) -> FastExportFileChange? {
        if extractPrefix != nil { return extract(change) }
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

extension ScrubTransform {

    /// `path` without the extraction prefix, when it has it.
    fileprivate func stripped(_ path: [UInt8]) -> [UInt8] {
        guard let prefix = extractPrefix, path.starts(with: prefix) else { return path }
        return Array(path.dropFirst(prefix.count))
    }

    /// The change as it applies to the companion, or `nil` when it does not concern it.
    fileprivate func extract(_ change: FastExportFileChange) -> FastExportFileChange? {
        switch change {
        case .modify(let mode, let data, let path):
            return plan.shouldDrop(path) ? .modify(mode: mode, data: data, path: stripped(path)) : nil
        case .delete(let path):
            return plan.shouldDrop(path) ? .delete(stripped(path)) : nil
        case .copy(let from, let to):
            return plan.shouldDrop(from) && plan.shouldDrop(to) ? .copy(from: stripped(from), to: stripped(to)) : nil
        case .rename(let from, let to):
            guard plan.shouldDrop(from) else { return nil }
            return plan.shouldDrop(to) ? .rename(from: stripped(from), to: stripped(to)) : .delete(stripped(from))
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

    /// Carries the history of what a plan drops into a new repository: the companion.
    ///
    /// The destination holds only the plan's paths (with `stripPrefix` removed), only the commits that touched them, and the
    /// original messages and addresses. None of the code reaches it, not even as an unreachable object.
    ///
    /// - Parameters:
    ///   - source: A repository. Never written to.
    ///   - destination: Where the companion goes; must not exist or be empty.
    ///   - plan: Names the paths to keep.
    ///   - stripPrefix: A directory prefix removed from kept paths, such as `project/`.
    ///   - workingTree: Check the source's branch out in the result, as `scrub` does.
    /// - Returns: The counts, and what was pruned.
    /// - Throws: ``RewriteError``, ``FastExportError`` or ``ScrubError``.
    public static func extract(
        source: String, into destination: String, plan: ScrubPlan, stripPrefix: String, workingTree: Bool = false
    ) throws -> ScrubResult {
        let transform = ScrubTransform(plan: plan, extractingWithPrefix: stripPrefix)
        let branch = workingTree ? GitRepository(root: source).git(["symbolic-ref", "--short", "-q", "HEAD"])?
            .trimmingCharacters(in: .whitespacesAndNewlines) : nil
        let summary = try RewriteEngine.rewrite(
            source: source, into: destination, checkingOut: branch, transform: transform.apply)
        return ScrubResult(summary: summary, report: transform.report)
    }

    /// What ``extract(source:into:plan:stripPrefix:workingTree:)`` would do, without creating anything.
    ///
    /// - Parameters:
    ///   - source: A repository. Never written to.
    ///   - plan: Names the paths to keep.
    ///   - stripPrefix: A directory prefix removed from kept paths.
    /// - Returns: The counts, and what would be pruned.
    public static func extractDryRun(source: String, plan: ScrubPlan, stripPrefix: String) throws -> ScrubResult {
        let transform = ScrubTransform(plan: plan, extractingWithPrefix: stripPrefix)
        let summary = try RewriteEngine.dryRun(source: source, transform: transform.apply)
        return ScrubResult(summary: summary, report: transform.report)
    }

    /// What `scrub` would do, without creating anything: the same pipeline with the output discarded.
    ///
    /// - Parameters:
    ///   - source: A repository. Never written to.
    ///   - plan: What to remove.
    /// - Returns: The counts, and what the plan would remove.
    /// - Throws: ``RewriteError``, ``FastExportError`` or ``ScrubError``.
    public static func dryRun(source: String, plan: ScrubPlan) throws -> ScrubResult {
        let transform = ScrubTransform(plan: plan)
        let summary = try RewriteEngine.dryRun(source: source, transform: transform.apply)
        return ScrubResult(summary: summary, report: transform.report)
    }

    /// Applies `plan` to the branches and tags of `source`, writing a new bare repository at `destination`.
    ///
    /// - Parameters:
    ///   - source: A repository. Never written to.
    ///   - destination: Where the new repository goes; must not exist or be empty.
    ///   - plan: What to remove.
    ///   - workingTree: Make the result an ordinary repository with the source's current branch checked out, so the tree can
    ///     be scanned. Otherwise it is bare.
    /// - Returns: The counts, and what the plan removed.
    /// - Throws: ``RewriteError``, ``FastExportError`` or ``ScrubError``.
    public static func scrub(source: String, into destination: String, plan: ScrubPlan, workingTree: Bool = false) throws -> ScrubResult {
        let transform = ScrubTransform(plan: plan)
        let branch = workingTree ? GitRepository(root: source).git(["symbolic-ref", "--short", "-q", "HEAD"])?
            .trimmingCharacters(in: .whitespacesAndNewlines) : nil
        let summary = try RewriteEngine.rewrite(
            source: source, into: destination, checkingOut: branch, transform: transform.apply)
        return ScrubResult(summary: summary, report: transform.report)
    }
}
