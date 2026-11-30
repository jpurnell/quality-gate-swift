import Foundation

/// What kind of thing a finding is. The class is the whole of what a report may say about a match.
public enum DisclosureClass: String, Codable, Sendable, CaseIterable, Hashable {
    /// A tracked `project/`, `HANDOFF.md` and the like: reasoning that belongs in the companion repository.
    case companionContent = "companion-content"
    /// An RFC 1918, tailnet or link-local address.
    case privateAddress = "private-address"
    /// A `*.local` host name.
    case localHostname = "local-hostname"
    /// A value derived from this machine: its account, its hosts, the owner's e-mail address.
    case derived
    /// A term from the owner's terms file, outside the repository.
    case term
    /// A commit author or committer address that is not a no-reply address.
    case committer
    /// A forbidden trailer on a commit message.
    case trailer

    /// The rule id a diagnostic carries.
    public var ruleId: String { "disclosure.\(rawValue)" }

    /// Whether the class can be found in a working tree (as opposed to commit metadata only).
    public var livesInTree: Bool {
        switch self {
        case .companionContent, .privateAddress, .localHostname, .derived, .term: true
        case .committer, .trailer: false
        }
    }
}

/// One finding. **The type has no field that can hold what it found**: no match, no value, no term. A finding names a
/// class and a place; whoever can read the place can see the thing, and whoever reads only the report cannot.
public struct DisclosureFinding: Codable, Sendable, Equatable {
    /// What kind of finding.
    public let disclosureClass: DisclosureClass
    /// The tracked file, or `nil` for a commit-level finding.
    public let path: String?
    /// The line in that file.
    public let line: Int?
    /// The commit, in history mode: the first that introduced the class.
    public let commit: String?
    /// For a `term` finding, the term's 1-based position in the terms file. Never the term.
    public let termOrdinal: Int?
    /// For a `derived` finding, which source it came from (`account`, `hostnames`…). Never the value.
    public let derivedSource: String?

    /// Creates a finding.
    public init(
        _ disclosureClass: DisclosureClass, path: String? = nil, line: Int? = nil, commit: String? = nil,
        termOrdinal: Int? = nil, derivedSource: String? = nil
    ) {
        self.disclosureClass = disclosureClass
        self.path = path
        self.line = line
        self.commit = commit
        self.termOrdinal = termOrdinal
        self.derivedSource = derivedSource
    }
}

/// Counts per class. Encodes as a JSON object keyed by the class's name (a plain `[DisclosureClass: Int]` would
/// encode as an array of alternating keys and values).
public struct ClassCounts: Codable, Sendable, Equatable {
    /// Count per class; classes with none are absent.
    public private(set) var counts: [DisclosureClass: Int]

    /// Creates counts.
    public init(_ counts: [DisclosureClass: Int] = [:]) { self.counts = counts.filter { $0.value > 0 } }

    /// The count for a class.
    public subscript(_ c: DisclosureClass) -> Int { counts[c] ?? 0 }

    /// Adds `n` to a class.
    public mutating func add(_ c: DisclosureClass, _ n: Int = 1) {
        guard n > 0 else { return }
        counts[c, default: 0] += n
    }

    /// The sum over every class.
    public var total: Int { counts.values.reduce(0, +) }

    /// Whether nothing was found.
    public var isEmpty: Bool { counts.isEmpty }

    /// Decodes from an object keyed by class name.
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode([String: Int].self)
        var out: [DisclosureClass: Int] = [:]
        for (key, value) in raw {
            guard let c = DisclosureClass(rawValue: key) else {
                throw DecodingError.dataCorruptedError(
                    in: try decoder.singleValueContainer(), debugDescription: "unknown disclosure class")
            }
            out[c] = value
        }
        self.init(out)
    }

    /// Encodes as an object keyed by class name.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(Dictionary(uniqueKeysWithValues: counts.map { ($0.key.rawValue, $0.value) }))
    }
}

/// How a repository stands, from the owner's point of view.
public enum FixTier: String, Codable, Sendable {
    /// Flippable today.
    case flippable = "C"
    /// The tree has findings, and everything in history is in commits no remote has seen: an ordinary commit fixes it.
    case treeEdit = "B"
    /// Published history carries findings: a scrub into a new repository.
    case historyRewrite = "A"
    /// Cannot be assessed (no checkout, shallow, a source that could not be consulted). Never counted as clean.
    case unassessed = "X"
}

/// A flip-readiness verdict for one repository.
public struct FlipReadiness: Codable, Sendable, Equatable {
    /// The verdict. `unknown` whenever a source could not be consulted and nothing was found: a run that could not
    /// look is not a run that looked and found nothing.
    public enum Verdict: String, Codable, Sendable { case flippable, notFlippable, unknown }

    /// The verdict.
    public let verdict: Verdict
    /// Commits scanned by the history pass.
    public let commitsScanned: Int
    /// Sources that could be consulted: `derived:account`, `terms`, …
    public let sourcesPresent: [String]
    /// Sources that could not, each with why: never silent.
    public let sourcesAbsent: [String: String]
    /// Findings in the working tree, by class.
    public let tree: ClassCounts
    /// Commits carrying each class, in history.
    public let history: ClassCounts
    /// For each class found in history, the first commit that introduced it.
    public let firstIntroduced: [String: String]
    /// Process exit code: 0 flippable, 1 not, 2 could not tell.
    public var exitCode: Int32 {
        switch verdict {
        case .flippable: 0
        case .notFlippable: 1
        case .unknown: 2
        }
    }

    /// Creates a verdict.
    public init(
        verdict: Verdict, commitsScanned: Int, sourcesPresent: [String], sourcesAbsent: [String: String],
        tree: ClassCounts, history: ClassCounts, firstIntroduced: [String: String]
    ) {
        self.verdict = verdict
        self.commitsScanned = commitsScanned
        self.sourcesPresent = sourcesPresent
        self.sourcesAbsent = sourcesAbsent
        self.tree = tree
        self.history = history
        self.firstIntroduced = firstIntroduced
    }
}

/// One repository in a fleet survey.
public struct FleetEntry: Codable, Sendable, Equatable {
    /// The repository's directory name.
    public let repository: String
    /// `off`, `advisory` or `enforce`, as that repository configures it.
    public let enforcement: String
    /// The fix tier.
    public let tier: FixTier
    /// Why it is `X`, when it is.
    public let reason: String?
    /// Findings in the tree.
    public let tree: ClassCounts
    /// Commits carrying each class.
    public let history: ClassCounts
    /// For each class found in history, the first commit that introduced it.
    public let firstIntroduced: [String: String]
    /// How many other surveyed repositories name this one in their `Package.swift`.
    public let dependents: Int

    /// Creates an entry.
    public init(
        repository: String, enforcement: String, tier: FixTier, reason: String?, tree: ClassCounts,
        history: ClassCounts, firstIntroduced: [String: String], dependents: Int
    ) {
        self.firstIntroduced = firstIntroduced
        self.repository = repository
        self.enforcement = enforcement
        self.tier = tier
        self.reason = reason
        self.tree = tree
        self.history = history
        self.dependents = dependents
    }
}
