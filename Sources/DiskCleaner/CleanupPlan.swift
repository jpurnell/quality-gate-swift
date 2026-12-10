/// Why a cleanup removes something.
public enum RemovalReason: String, Sendable, Equatable, Codable {
    /// Nothing in the project has changed for the idle period.
    case idle
    /// The output found exceeds the ceiling, and this is among the oldest.
    case overCeiling
    /// The work is on the default branch.
    case landed
    /// A worktree record whose directory is gone.
    case staleRecord
}

/// Why a cleanup keeps something.
public enum KeepReason: String, Sendable, Equatable, Codable {
    /// Some process is working in it or names it.
    case inUse
    /// What is in use could not be determined, so nothing is assumed free.
    case probeFailed
    /// It holds files git tracks.
    case trackedFiles
    /// The project's `clean.preserve` covers it.
    case preserved
    /// The project sets `clean.keepBuild`.
    case configuredKeep
    /// The project's configuration could not be read.
    case unreadableConfig
    /// Changed too recently.
    case recent
    /// A locked worktree.
    case locked
    /// A worktree with no branch.
    case detached
    /// The branch has work that is not on the default branch, or has none of its own yet.
    case notLanded
    /// Uncommitted or untracked files.
    case uncommitted
    /// Ignored files that are not build output.
    case unknownIgnored
    /// The repository could not be fetched, so what has landed is unknown.
    case fetchFailed
}

/// What a cleanup will do with one candidate.
public enum Decision: Sendable, Equatable, Codable {
    /// Remove it.
    case remove(RemovalReason)
    /// Leave it.
    case keep(KeepReason)
}

/// One thing a cleanup looked at.
public struct CleanupItem: Sendable, Equatable, Codable {
    /// What sort of thing it is.
    public enum Kind: String, Sendable, Equatable, Codable {
        case buildOutput, worktree, branch, remoteBranch, staleRecords, repository
    }

    /// The sort of thing.
    public let kind: Kind
    /// Its location; for a branch, the repository that holds it.
    public let path: String
    /// The branch, for a branch or a worktree.
    public let branch: String?
    /// Bytes on disk, where measured.
    public let bytes: Int64
    /// What will be done, and why.
    public let decision: Decision

    /// Creates an item.
    public init(kind: Kind, path: String, branch: String? = nil, bytes: Int64 = 0, decision: Decision) {
        self.kind = kind
        self.path = path
        self.branch = branch
        self.bytes = bytes
        self.decision = decision
    }
}
