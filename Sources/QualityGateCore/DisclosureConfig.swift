import Foundation

/// What the `disclosure` checker is allowed to know, and how hard it pushes back.
///
/// The block carries **paths and levels, never values**. There is no key that can hold a client name, a host or a
/// directory: a `terms:` list in `.quality-gate.yml` would publish a curated index of exactly the names being hidden,
/// in the repository they are hidden from, so it is not a default-off option but an unrepresentable one — it stops the
/// run with ``Invalid/unknownKey(_:)``. See `TheBlocklistIsTheDisclosure.md` §4.1.
///
/// An absent block means ``Enforcement/off``: no existing repository's gate changes until its owner opts in.
///
/// ```yaml
/// disclosure:
///   enforcement: advisory          # off | advisory | enforce
///   termsPath: ../Thing-project/disclosure-terms.txt
///   derive: [account, hostnames]   # default: every source
///   trailers:
///     forbid: [Claude-Session, Co-Authored-By]
///   allow:
///     - path: Tests/FooTests/PathFixtureTests.swift
///       reason: "synthetic /Users/name paths under test"
///   fleet:
///     roots: [..]                  # directories of checkouts for `disclosure --fleet`
/// ```
public struct DisclosureConfig: Sendable, Equatable {

    /// How the checker behaves in the gate and the hooks.
    public enum Enforcement: String, Sendable, Codable, CaseIterable {
        /// The checker does not run in the gate. Questions the owner asks (`--flip-readiness`, `--fleet`) still work.
        case off
        /// Findings are warnings in every gate run and never fail it.
        case advisory
        /// Findings are errors.
        case enforce
    }

    /// The machine-derived sources a run can consult. See `DerivedTerms` in `DisclosureAuditor`.
    public static let deriveSources = ["account", "hostnames", "ssh-hosts", "interfaces", "git-identities"]

    /// Sources that must be asked for by name: they need a file written by `disclosure --refresh-names`, so a repository
    /// that has not asked for one is not reported as missing it.
    public static let optionalDeriveSources = ["siblings"]

    /// The trailer keys forbidden by default: the session link, and the co-author line.
    public static let defaultForbiddenTrailers = ["Claude-Session", "Co-Authored-By"]

    /// A reviewed exception for one tracked file. It is itself reported, at note severity, so it is never invisible.
    public struct Allow: Sendable, Codable, Equatable {
        /// The tracked file, relative to the project root.
        public let path: String
        /// Why this file may hold what the checker looks for.
        public let reason: String

        /// Creates an allow entry.
        public init(path: String, reason: String) {
            self.path = path
            self.reason = reason
        }
    }

    /// A `disclosure:` entry the gate will not act on.
    public enum Invalid: Error, Equatable, LocalizedError {
        /// A key the block does not have. The message never echoes the key's value.
        case unknownKey(String)
        /// A level that is not off, advisory or enforce.
        case unknownEnforcement(String)
        /// A derive source that does not exist.
        case unknownDeriveSource(String)
        /// An allow entry with no reason.
        case allowWithoutReason(path: String)
        /// A key that would hold a value the block exists to keep out of the repository.
        case valueNotPermitted(String)

        /// What is wrong, and what would be accepted.
        public var errorDescription: String? {
            switch self {
            case .unknownKey(let key):
                return "`disclosure.\(key)` is not a key of the disclosure block. Keys: "
                    + DisclosureConfig.keys.joined(separator: ", ") + "."
            case .valueNotPermitted(let key):
                return "`disclosure.\(key)` would put a sensitive value in the repository it protects. The block takes a "
                    + "path (`termsPath`), never a list: move the terms to a file outside the repository."
            case .unknownEnforcement(let name):
                return "`disclosure.enforcement` is `\(name)`; it must be off, advisory or enforce."
            case .unknownDeriveSource(let name):
                return "`disclosure.derive` names `\(name)`, which is not a source. Sources: "
                    + (DisclosureConfig.deriveSources + DisclosureConfig.optionalDeriveSources).joined(separator: ", ") + "."
            case .allowWithoutReason(let path):
                return "`disclosure.allow` entry for `\(path)` has no reason. An exception nobody explained is a suppression."
            }
        }
    }

    static let keys = ["enforcement", "termsPath", "derive", "trailers", "descriptions", "allow", "fleet"]

    /// How hard the checker pushes back. `off` unless a repository opts in.
    public let enforcement: Enforcement
    /// A path to the terms file, outside the repository. Never a list of terms.
    public let termsPath: String?
    /// Which machine-derived sources to consult.
    public let derive: [String]
    /// Trailer keys no commit may carry.
    public let forbiddenTrailers: [String]
    /// A path to the term → public-description file. Read by the replacement commands, not by the checker.
    public let descriptionsPath: String?
    /// Reviewed per-file exceptions.
    public let allow: [Allow]
    /// Directories of checkouts that `disclosure --fleet` surveys. Empty means the project root's parent.
    public let fleetRoots: [String]

    /// The default: off, every source, the default trailers.
    public static let `default` = DisclosureConfig(
        unchecked: .off, termsPath: nil, derive: deriveSources, forbiddenTrailers: defaultForbiddenTrailers,
        descriptionsPath: nil, allow: [], fleetRoots: [])

    private init(
        unchecked enforcement: Enforcement, termsPath: String?, derive: [String], forbiddenTrailers: [String],
        descriptionsPath: String?, allow: [Allow], fleetRoots: [String]
    ) {
        self.enforcement = enforcement
        self.termsPath = termsPath
        self.derive = derive
        self.forbiddenTrailers = forbiddenTrailers
        self.descriptionsPath = descriptionsPath
        self.allow = allow
        self.fleetRoots = fleetRoots
    }

    /// Creates a validated block.
    ///
    /// - Throws: ``Invalid``.
    public init(
        enforcement: Enforcement = .off, termsPath: String? = nil, derive: [String] = DisclosureConfig.deriveSources,
        forbiddenTrailers: [String] = DisclosureConfig.defaultForbiddenTrailers, descriptionsPath: String? = nil,
        allow: [Allow] = [], fleetRoots: [String] = []
    ) throws {
        for name in derive where !Self.deriveSources.contains(name) && !Self.optionalDeriveSources.contains(name) { throw Invalid.unknownDeriveSource(name) }
        for entry in allow where entry.reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw Invalid.allowWithoutReason(path: entry.path)
        }
        self.init(
            unchecked: enforcement, termsPath: termsPath, derive: derive, forbiddenTrailers: forbiddenTrailers,
            descriptionsPath: descriptionsPath, allow: allow, fleetRoots: fleetRoots)
    }
}

extension DisclosureConfig: Codable {

    private struct AnyKey: CodingKey {
        let stringValue: String
        let intValue: Int? = nil
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    private enum Key: String, CodingKey { case enforcement, termsPath, derive, trailers, descriptions, allow, fleet }
    private enum TrailerKey: String, CodingKey { case forbid }
    private enum FleetKey: String, CodingKey { case roots }

    /// Keys that name what the block is built to keep out. Reported as such, not as a typo.
    private static let valueKeys: Set<String> = ["terms", "term", "hosts", "paths", "names", "clients"]

    /// Decodes the block, refusing a key it does not have and any value that is not usable.
    public init(from decoder: Decoder) throws {
        let present = try decoder.container(keyedBy: AnyKey.self)
        for key in present.allKeys where !Self.keys.contains(key.stringValue) {
            throw Self.valueKeys.contains(key.stringValue.lowercased())
                ? Invalid.valueNotPermitted(key.stringValue) : Invalid.unknownKey(key.stringValue)
        }
        let c = try decoder.container(keyedBy: Key.self)
        let level = try c.decodeIfPresent(String.self, forKey: .enforcement) ?? Enforcement.off.rawValue
        guard let enforcement = Enforcement(rawValue: level) else { throw Invalid.unknownEnforcement(level) }
        var forbidden = Self.defaultForbiddenTrailers
        if c.contains(.trailers) {
            let t = try c.nestedContainer(keyedBy: TrailerKey.self, forKey: .trailers)
            forbidden = try t.decodeIfPresent([String].self, forKey: .forbid) ?? forbidden
        }
        var roots: [String] = []
        if c.contains(.fleet) {
            let f = try c.nestedContainer(keyedBy: FleetKey.self, forKey: .fleet)
            roots = try f.decodeIfPresent([String].self, forKey: .roots) ?? []
        }
        try self.init(
            enforcement: enforcement, termsPath: try c.decodeIfPresent(String.self, forKey: .termsPath),
            derive: try c.decodeIfPresent([String].self, forKey: .derive) ?? Self.deriveSources,
            forbiddenTrailers: forbidden, descriptionsPath: try c.decodeIfPresent(String.self, forKey: .descriptions),
            allow: try c.decodeIfPresent([Allow].self, forKey: .allow) ?? [], fleetRoots: roots)
    }

    /// Encodes every key, so a written configuration reads back as the same block.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Key.self)
        try c.encode(enforcement.rawValue, forKey: .enforcement)
        try c.encodeIfPresent(termsPath, forKey: .termsPath)
        try c.encode(derive, forKey: .derive)
        var t = c.nestedContainer(keyedBy: TrailerKey.self, forKey: .trailers)
        try t.encode(forbiddenTrailers, forKey: .forbid)
        try c.encodeIfPresent(descriptionsPath, forKey: .descriptions)
        try c.encode(allow, forKey: .allow)
        var f = c.nestedContainer(keyedBy: FleetKey.self, forKey: .fleet)
        try f.encode(fleetRoots, forKey: .roots)
    }
}
