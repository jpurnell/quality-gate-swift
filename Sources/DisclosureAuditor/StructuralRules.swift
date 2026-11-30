import Foundation

/// The rules that need no list, no machine and no network: they look at a path or at a line and nothing else.
///
/// Everything here is a pure function, so the tree scan and the history refinement apply *exactly* the same test.
public enum StructuralRules {

    // MARK: companion-content

    /// Top-level files that belong in the companion repository.
    private static let companionFiles: Set<String> = [
        "HANDOFF.md", "MIGRATION_REPORT.md", "CLAUDE.local.md", ".claude/settings.local.json",
    ]

    /// Whether a tracked path is companion content: a top-level `project/`, or one of the files that record a session.
    ///
    /// Only the **top level** counts. `Sources/Foo/project/` is a module directory that happens to be called project.
    public static func isCompanionContent(path: String) -> Bool {
        if companionFiles.contains(path) { return true }
        return path.hasPrefix("project/")
    }

    // MARK: private-address

    /// Whether a line holds an address that is private, tailnet or link-local.
    ///
    /// The reserved documentation ranges (192.0.2.0/24, 198.51.100.0/24, 203.0.113.0/24) and loopback are fine: the
    /// example works the same and discloses nothing.
    public static func containsPrivateAddress(_ line: String) -> Bool {
        for octets in ipv4Tokens(in: line) where isPrivate(octets) { return true }
        return false
    }

    /// Every dotted-quad in the line that is a whole token: not a fragment of a longer dotted number such as a version.
    static func ipv4Tokens(in line: String) -> [[Int]] {
        let bytes = Array(line.utf8)
        var found: [[Int]] = []
        var i = 0
        func isDigit(_ b: UInt8) -> Bool { b >= 48 && b <= 57 }
        while i < bytes.count {
            guard isDigit(bytes[i]) else { i += 1; continue }
            // A run of digits and dots: the candidate token.
            var j = i
            while j < bytes.count, isDigit(bytes[j]) || (bytes[j] == 46 && j + 1 < bytes.count && isDigit(bytes[j + 1])) { j += 1 }
            let token = bytes[i..<j]
            // A token glued to a letter on its left is part of an identifier (`v10.0.0.1`, `abc10.1.2.3`).
            let glued = i > 0 && (bytes[i - 1] >= 65 && bytes[i - 1] <= 90 || bytes[i - 1] >= 97 && bytes[i - 1] <= 122 || bytes[i - 1] == 95)
            let parts = token.split(separator: 46, omittingEmptySubsequences: false)
            if !glued, parts.count == 4 {
                let values = parts.compactMap { part -> Int? in
                    guard part.count <= 3 else { return nil }
                    return Int(String(decoding: part, as: UTF8.self))
                }
                if values.count == 4, values.allSatisfy({ $0 <= 255 }) { found.append(values) }
            }
            i = j
        }
        return found
    }

    static func isPrivate(_ o: [Int]) -> Bool {
        switch (o[0], o[1]) {
        case (10, _): return true
        case (172, 16...31): return true
        case (192, 168): return true
        case (100, 64...127): return true      // tailnet / CGNAT
        case (169, 254): return true           // link-local
        default: return false
        }
    }

    // MARK: local-hostname

    /// Whether a line names a `*.local` host.
    ///
    /// `label.local` counts when it is not followed by something that makes it code: a letter (`.localhost`,
    /// `.localized`), `(`, `=` or a further `.member`. And `self.local` is a Swift property, not a host.
    public static func containsLocalHostname(_ line: String) -> Bool {
        let bytes = Array(line.utf8)
        let needle = Array(".local".utf8)
        guard bytes.count >= needle.count + 1 else { return false }
        func isLabel(_ b: UInt8) -> Bool {
            (b >= 48 && b <= 57) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || b == 45 || b == 95
        }
        var i = 1
        while i + needle.count <= bytes.count {
            defer { i += 1 }
            guard Array(bytes[i..<(i + needle.count)]) == needle else { continue }
            // Label on the left.
            var s = i
            while s > 0, isLabel(bytes[s - 1]) { s -= 1 }
            guard s < i else { continue }
            let label = String(decoding: bytes[s..<i], as: UTF8.self)
            if ["self", "Self", "$0", "it", "this"].contains(label) { continue }
            // What follows.
            let after = i + needle.count
            if after < bytes.count {
                let next = bytes[after]
                let isLetterOrDigit = (next >= 48 && next <= 57) || (next >= 65 && next <= 90) || (next >= 97 && next <= 122) || next == 95
                if isLetterOrDigit || next == 40 /* ( */ || next == 61 /* = */ { continue }
                if next == 46, after + 1 < bytes.count, isLabel(bytes[after + 1]) { continue }
            }
            return true
        }
        return false
    }

    // MARK: committer / trailer

    /// Whether an address is one that discloses nothing: a no-reply address.
    public static func isNoReply(_ email: String) -> Bool {
        let e = email.lowercased()
        return e.contains("noreply") || e.contains("no-reply")
    }

    /// The keys of the trailers a commit message carries (its last paragraph's `Key: value` lines), lowercased.
    public static func trailerKeys(in message: String) -> [String] {
        let paragraphs = message.replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n\n", omittingEmptySubsequences: true)
        guard paragraphs.count > 0, let last = paragraphs.last else { return [] }
        // A one-paragraph message is a subject, not a block of trailers.
        guard paragraphs.count > 1 else { return [] }
        var keys: [String] = []
        for line in last.split(whereSeparator: \.isNewline) {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[line.startIndex..<colon]
            guard !key.isEmpty, key.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) else { continue }
            keys.append(key.lowercased())
        }
        return keys
    }
}
