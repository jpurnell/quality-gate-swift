import Foundation

/// The values this machine says are its own, turned into things a line can be tested against.
///
/// Built at run time and never stored: a stored list of the owner's account and hosts would be the index the checker
/// exists to prevent.
public struct DerivedTerms: Sendable {

    /// One thing to look for.
    public struct Entry: Sendable, Equatable {
        /// How it is matched.
        public enum Kind: Sendable, Equatable {
            /// Case-insensitive substring: `needle` is already lowercased.
            case text
            /// A whole dotted-quad token.
            case ipv4([Int])
        }
        /// The lowercased needle. Never reported.
        let needle: String
        /// The source it came from.
        public let source: DerivedSource
        /// How it matches.
        let kind: Kind
    }

    /// What to look for.
    let entries: [Entry]
    /// Sources that could be consulted.
    public let present: [DerivedSource]
    /// Sources that could not, with why.
    public let absent: [DerivedSource: String]

    /// No derived terms and nothing consulted: what CI sees.
    public static let none = DerivedTerms(entries: [], present: [], absent: [:])

    /// Values too generic to be a disclosure. A machine called `build` or an account called `runner` would otherwise
    /// flag half of every repository.
    static let stoplist: Set<String> = [
        "root", "admin", "user", "users", "name", "localhost", "runner", "ubuntu", "build", "test", "tests", "example",
        "home", "guest", "mac", "macbook", "imac", "mini", "server", "local", "default", "none", "unknown", "git",
        "github", "gitlab", "ssh", "main", "master", "dev", "prod", "staging", "service", "daemon", "nobody", "shared",
        "localdomain", "docker", "vagrant", "builder", "buildkite", "jenkins", "swift", "xcode", "macos",
    ]

    /// Alias suffixes that mark a name as the owner's own network rather than a public service.
    private static let privateSuffixes = [".local", ".lan", ".home", ".internal", ".ts.net", ".localdomain"]

    /// Builds the derived set for a repository from the sources the configuration asks for.
    ///
    /// - Parameters:
    ///   - machine: Where the values come from.
    ///   - repository: The repository's root, for the identities it commits under.
    ///   - sources: The configured source names (`account`, `hostnames`…).
    public static func build(machine: any MachineIdentity, repository: String, sources: [String]) -> DerivedTerms {
        var entries: [Entry] = []
        var present: [DerivedSource] = []
        var absent: [DerivedSource: String] = [:]
        for name in sources {
            guard let source = DerivedSource(rawValue: name) else { continue }
            guard let values = machine.values(for: source, repository: repository) else {
                absent[source] = absenceReason(source)
                continue
            }
            present.append(source)
            entries.append(contentsOf: values.flatMap { raw in
                expand(raw, source: source).compactMap { entry(for: $0, source: source) }
            })
        }
        var seen = Set<String>()
        entries = entries.filter { seen.insert($0.needle).inserted }
        return DerivedTerms(entries: entries, present: present, absent: absent)
    }

    /// Why a configured source contributed nothing on this machine.
    private static func absenceReason(_ source: DerivedSource) -> String {
        source == .siblings
            ? "no derived-names file on this machine: run `quality-gate disclosure --refresh-names` to write it"
            : "could not be consulted on this machine"
    }

    /// A host name ending in `.local` is also known by its first label.
    private static func expand(_ raw: String, source: DerivedSource) -> [String] {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return [] }
        switch source {
        case .hostnames:
            if let dot = value.firstIndex(of: "."), dot != value.startIndex { return [value, String(value[..<dot])] }
            return [value]
        case .account:
            // The account name is also the owner's public login (`github.com/<login>/…`), so a bare name would flag every
            // repository URL. What is private is the *home directory*: match the account only as a path.
            if value.hasPrefix("/") { return ["/", "/root", "/var/root", "/home", "/Users"].contains(value) ? [] : [value] }
            guard !stoplist.contains(value.lowercased()) else { return [] }
            return ["/Users/\(value)", "/home/\(value)"]
        default:
            return [value]
        }
    }

    private static func entry(for value: String, source: DerivedSource) -> Entry? {
        let lowered = value.lowercased()
        if let octets = ipv4(lowered) {
            // A loopback or documentation address names nothing.
            guard octets[0] != 127, !isDocumentation(octets) else { return nil }
            return Entry(needle: lowered, source: source, kind: .ipv4(octets))
        }
        guard lowered.count >= 4, !stoplist.contains(lowered) else { return nil }
        // A no-reply address is published by design.
        if StructuralRules.isNoReply(lowered) { return nil }
        return Entry(needle: lowered, source: source, kind: .text)
    }

    private static func ipv4(_ s: String) -> [Int]? {
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        let values = parts.compactMap { Int($0) }
        return values.count == 4 && values.allSatisfy { (0...255).contains($0) } ? values : nil
    }

    private static func isDocumentation(_ o: [Int]) -> Bool {
        (o[0] == 192 && o[1] == 0 && o[2] == 2) || (o[0] == 198 && o[1] == 51 && o[2] == 100) || (o[0] == 203 && o[1] == 0 && o[2] == 113)
    }

    /// The aliases in an ssh config that name the owner's machines.
    ///
    /// Wildcards are dropped. So are public services (`github.com`): only a name with no dot, or one ending in a
    /// private suffix, is the owner's own.
    public static func sshHostAliases(fromConfig text: String) -> [String] {
        var out: [String] = []
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            let lower = line.lowercased()
            guard lower.hasPrefix("host "), !lower.hasPrefix("hostname") else { continue }
            for alias in line.dropFirst(5).split(whereSeparator: { $0 == " " || $0 == "\t" }) {
                let a = String(alias)
                guard !a.contains("*"), !a.contains("?"), !a.hasPrefix("!") else { continue }
                if !a.contains(".") || privateSuffixes.contains(where: { a.lowercased().hasSuffix($0) }) { out.append(a) }
            }
        }
        return out
    }

    /// A POSIX extended regex matching any of the text needles, for git's pickaxe. `nil` when there are none.
    func pickaxePatterns(maxPerPattern: Int = 150) -> [String] {
        let texts = entries.map(\.needle)
        return Self.alternations(texts, maxPerPattern: maxPerPattern)
    }

    static func alternations(_ needles: [String], maxPerPattern: Int) -> [String] {
        guard !needles.isEmpty else { return [] }
        return stride(from: 0, to: needles.count, by: maxPerPattern).map { start in
            needles[start..<min(start + maxPerPattern, needles.count)].map(escapeERE).joined(separator: "|")
        }
    }

    static func escapeERE(_ s: String) -> String {
        var out = ""
        for ch in s {
            if ".^$*+?()[]{}|\\".contains(ch) { out.append("\\") }
            out.append(ch)
        }
        return out
    }

    /// Whether a lowercased line is a comment that credits an author (`// Created by …`, `// Copyright …`).
    ///
    /// Only the comment forms and a line that begins with `Copyright` count: the same words in code or prose are an ordinary line.
    static func isAttribution(_ lowercasedLine: String) -> Bool {
        let trimmed = lowercasedLine.drop { $0 == " " || $0 == "\t" }
        // A LICENSE file's own first words are the copyright notice; it has no comment marker.
        if trimmed.hasPrefix("copyright") { return true }
        guard ["//", "/*", "*", "#"].contains(where: { trimmed.hasPrefix($0) }) else { return false }
        return trimmed.contains("created by") || trimmed.contains("copyright")
    }

    /// Whether a text entry discloses something on a line.
    private static func textMatches(_ entry: Entry, lowercasedLine line: String) -> Bool {
        guard line.contains(entry.needle) else { return false }
        // The owner's own name on a line that only credits its author is authorship the repository carries when
        // public, not a disclosure. An address in the same entry list still matches on its own.
        return !(entry.source == .gitIdentities && !entry.needle.contains("@") && isAttribution(line))
    }

    /// The sources that matched on a line, one per source.
    func sourcesMatching(lowercasedLine line: String, ipv4InLine: @autoclosure () -> [[Int]]) -> [DerivedSource] {
        guard !entries.isEmpty else { return [] }
        var hit: [DerivedSource] = []
        var tokens: [[Int]]?
        for entry in entries where !hit.contains(entry.source) {
            switch entry.kind {
            case .text:
                if Self.textMatches(entry, lowercasedLine: line) { hit.append(entry.source) }
            case .ipv4(let octets):
                if tokens == nil { tokens = ipv4InLine() }
                if tokens?.contains(octets) == true { hit.append(entry.source) }
            }
        }
        return hit
    }
}

/// The owner's terms file: names that must not appear, kept outside the repository they protect.
public struct TermsFile: Sendable {

    /// One term.
    public struct Term: Sendable, Equatable {
        /// 1-based position in the file; what a finding reports instead of the term.
        public let ordinal: Int
        /// Lowercased. Never reported.
        let needle: String
        /// As written in the file, for a replacement that must match the exact case that was mapped. Never reported.
        let spelled: String
        /// The optional public description (`HostApp = a device-monitoring app`), for the replacement commands.
        public let description: String?
    }

    /// The terms.
    public let terms: [Term]

    /// Parses a terms file: one term per line, `#` comments, an optional ` = description`.
    public static func parse(_ text: String) -> TermsFile {
        var terms: [Term] = []
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            var term = line
            var description: String?
            if let range = line.range(of: " = ") {
                term = String(line[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
                description = String(line[range.upperBound...]).trimmingCharacters(in: .whitespaces)
            }
            guard !term.isEmpty else { continue }
            terms.append(Term(ordinal: terms.count + 1, needle: term.lowercased(), spelled: term, description: description))
        }
        return TermsFile(terms: terms)
    }

    /// Where a terms file was resolved from. Reported by kind, never by path.
    public enum Origin: String, Sendable { case environment, configuration, userGlobal = "user-global" }

    /// Resolves the terms file: `QG_DISCLOSURE_TERMS`, then `disclosure.termsPath`, then
    /// `~/.config/quality-gate/disclosure-terms`. First that exists wins.
    ///
    /// - Returns: The terms and where they came from, or the reason none could be used.
    public static func resolve(
        configuration: String?, projectRoot: String, environment: [String: String], home: String
    ) -> Result<(TermsFile, Origin), Unavailable> {
        var candidates: [(String, Origin)] = []
        if let env = environment["QG_DISCLOSURE_TERMS"], !env.isEmpty { candidates.append((env, .environment)) }
        if let configured = configuration, !configured.isEmpty {
            let path = configured.hasPrefix("/") ? configured : projectRoot + "/" + configured
            candidates.append((path, .configuration))
        }
        candidates.append((home + "/.config/quality-gate/disclosure-terms", .userGlobal))
        for (path, origin) in candidates where FileManager.default.fileExists(atPath: path) {
            guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { // silent: reported below as unreadable, never as clean
                return .failure(Unavailable(reason: "a terms source resolved from \(origin.rawValue) but could not be read"))
            }
            return .success((parse(text), origin))
        }
        return .failure(Unavailable(reason: "no terms source resolved (set disclosure.termsPath, QG_DISCLOSURE_TERMS, or ~/.config/quality-gate/disclosure-terms)"))
    }

    /// Why no terms were available.
    public struct Unavailable: Error, Sendable, Equatable {
        /// What was missing, and how to supply it.
        public let reason: String
    }
}

/// Everything a line is tested against: the structural rules, the derived values and the terms.
public struct LineMatcher: Sendable {

    /// What a line matched. Carries no text.
    public struct Hit: Sendable, Equatable {
        /// The class the line falls in.
        public let disclosureClass: DisclosureClass
        /// For a term, its 1-based position in the terms file.
        public let termOrdinal: Int?
        /// For a derived value, the source it came from.
        public let derivedSource: String?
    }

    let derived: DerivedTerms
    let terms: TermsFile?

    /// Creates a matcher.
    public init(derived: DerivedTerms, terms: TermsFile?) {
        self.derived = derived
        self.terms = terms
    }

    /// What a line falls in once a justification on the line above is taken into account.
    public struct Classified: Sendable, Equatable {
        /// The classes the line falls in, without a justified `private-address`.
        public let hits: [Hit]
        /// The reason, when a `private-address` hit was justified and left out of `hits`.
        public let justified: String?
    }

    /// The classes a line falls in, where a `// Justification: <reason>` on the line above excuses a private address.
    ///
    /// The justification is for `private-address` and nothing else: every other hit on the line is kept.
    public func classify(_ line: String, path: String, previous: String?) -> Classified {
        var hits = classify(line)
        guard hits.contains(where: { $0.disclosureClass == .privateAddress }),
              let reason = StructuralRules.justification(above: previous, path: path) else { return Classified(hits: hits, justified: nil) }
        hits.removeAll { $0.disclosureClass == .privateAddress }
        return Classified(hits: hits, justified: reason)
    }

    /// The classes a line falls in.
    public func classify(_ line: String) -> [Hit] {
        var hits: [Hit] = []
        if StructuralRules.containsPrivateAddress(line) { hits.append(Hit(disclosureClass: .privateAddress, termOrdinal: nil, derivedSource: nil)) }
        if StructuralRules.containsLocalHostname(line) { hits.append(Hit(disclosureClass: .localHostname, termOrdinal: nil, derivedSource: nil)) }
        let lowered = line.lowercased()
        for source in derived.sourcesMatching(lowercasedLine: lowered, ipv4InLine: StructuralRules.ipv4Tokens(in: line)) {
            hits.append(Hit(disclosureClass: .derived, termOrdinal: nil, derivedSource: source.rawValue))
        }
        if let terms {
            for term in terms.terms where lowered.contains(term.needle) {
                hits.append(Hit(disclosureClass: .term, termOrdinal: term.ordinal, derivedSource: nil))
            }
        }
        return hits
    }
}
