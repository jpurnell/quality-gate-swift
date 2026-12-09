import Foundation
import QualityGateCore

/// The rules that need no list, no machine and no network: they look at a path or at a line and nothing else.
///
/// Everything here is a pure function, so the tree scan and the history refinement apply *exactly* the same test.
public enum StructuralRules {

    // MARK: companion-content

    /// Top-level files that belong in the companion repository.
    static let companionFiles: Set<String> = [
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

    // MARK: justified address

    /// The keyword every auditor in this package accepts on a justification comment.
    public static let justificationKeyword = "Justification:"

    /// Extensions of files in which `//` starts a comment, so a justification can sit on the line above.
    static let lineCommentExtensions: Set<String> = [
        "swift", "c", "h", "cc", "cpp", "cxx", "hpp", "m", "mm", "java", "kt", "kts", "js", "mjs", "ts", "tsx", "go", "rs", "cs",
    ]

    /// Whether a file is source in which a `//` comment can sit on the line above a finding.
    public static func supportsJustification(path: String) -> Bool {
        guard let dot = path.lastIndex(of: "."), path[path.index(after: dot)...].allSatisfy({ $0 != "/" }) else { return false }
        return lineCommentExtensions.contains(path[path.index(after: dot)...].lowercased())
    }

    /// The reason a private address is justified, from the line directly above it, or `nil` when it is not.
    ///
    /// The grammar is the one the concurrency auditor reads: the whole line is a `//` comment that contains
    /// `Justification:`, and what follows (with the joining colon or dash removed) is the reason. An empty reason, one under eight words or
    /// a stock phrase (`JustificationValidator`, as in every other auditor) does not justify. The comment covers the one line below it and nothing further, and only in a file where `//` is a comment.
    public static func justification(above previous: String?, path: String) -> String? {
        guard let previous, supportsJustification(path: path) else { return nil }
        let trimmed = previous.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("//"), trimmed.contains(justificationKeyword) else { return nil }
        let reason = InlineMarker.reason(in: trimmed, after: justificationKeyword)
        // The bar every other auditor holds a justification to: a non-empty reason of at least eight words that is not
        // a stock phrase.
        return InlineMarker.rejection(of: reason) == nil ? reason : nil
    }

    // MARK: local-hostname

    /// Whether a line names a `.local` host.
    ///
    /// A name ending in `.local` counts when it is not followed by something that makes it code: a letter (`.localhost`,
    /// `.localized`), `(`, `=` or a further `.member`. And a `local` property is not a host.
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

    /// `message` without the forbidden trailers in its last paragraph, and how many lines that removed.
    ///
    /// The last paragraph is the trailer block, found the way the commit-message hook finds it (trailing blank lines ignored,
    /// back to the previous blank line); a one-paragraph message is a subject and is never touched. A folded trailer's
    /// continuation lines go with it. If that empties the block, the blank line before it goes too. A message that changes
    /// nowhere comes back byte-for-byte.
    ///
    /// - Parameters:
    ///   - message: The commit message.
    ///   - keys: Forbidden trailer keys, lowercased.
    public static func strippingTrailers(from message: String, keys: Set<String>) -> (message: String, removed: Int) {
        guard !keys.isEmpty else { return (message, 0) }
        // Bytes, split on LF only: a CRLF line keeps its CR, so the message is rejoined exactly as it was read.
        var lines = message.utf8.split(separator: 0x0A, omittingEmptySubsequences: false).map { Array($0) }
        func isBlank(_ line: [UInt8]) -> Bool { line.allSatisfy { $0 == 0x20 || $0 == 0x09 || $0 == 0x0D } }
        var end = lines.count
        while end > 0, isBlank(lines[end - 1]) { end -= 1 }
        var start = end
        while start > 0, !isBlank(lines[start - 1]) { start -= 1 }
        guard start > 0, start < end else { return (message, 0) }
        var kept: [[UInt8]] = []
        var removed = 0
        var dropping = false
        for line in lines[start..<end] {
            if dropping, line.first == 0x20 || line.first == 0x09 { continue }
            dropping = false
            if let colon = line.firstIndex(of: 0x3A) {
                let key = line[line.startIndex..<colon]
                let valid = !key.isEmpty && key.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A) || $0 == 0x2D }
                if valid, keys.contains(String(decoding: key, as: UTF8.self).lowercased()) {
                    removed += 1
                    dropping = true
                    continue
                }
            }
            kept.append(line)
        }
        guard removed > 0 else { return (message, 0) }
        let tail = Array(lines[end...])
        var head = Array(lines[..<start])
        if kept.isEmpty {
            while let last = head.last, isBlank(last) { head.removeLast() }
        }
        lines = head + kept + tail
        var joined: [UInt8] = []
        for (index, line) in lines.enumerated() {
            if index > 0 { joined.append(0x0A) }
            joined.append(contentsOf: line)
        }
        return (String(decoding: joined, as: UTF8.self), removed)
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
