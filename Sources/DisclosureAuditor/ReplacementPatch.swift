import Foundation

/// A unified diff that replaces mapped names with their public descriptions in the files of a tree.
///
/// For a person to read and apply (`git apply`), never applied by the tool: replacing a name can leave a document describing
/// something that does not exist, and only a reader can tell. The matching is the scrub's (``ScrubReplacement``): an exact
/// mapped term as a whole name, so a neighbour is counted and left.
public struct ReplacementPatch: Equatable, Sendable {
    /// The patch; empty when nothing would change.
    public var text = ""
    /// Files the patch changes.
    public var filesChanged = 0
    /// Files not searched: binary, not valid UTF-8, or over the size cap.
    public var filesSkipped = 0
    /// Replacements in the patch, by the term's ordinal in the terms file.
    public var replaced: [Int: Int] = [:]
    /// Occurrences left because they are part of a longer name, by ordinal.
    public var neighboursLeft: [Int: Int] = [:]

    private static let context = 3

    /// Builds the patch for `files`.
    ///
    /// - Parameters:
    ///   - files: Repository-relative paths and their bytes.
    ///   - replacements: The mapped names.
    ///   - maximumFileBytes: Files larger than this are skipped and counted.
    public static func build(
        files: [(path: String, bytes: [UInt8])], replacements: [ScrubReplacement], maximumFileBytes: Int = 8 << 20
    ) -> ReplacementPatch {
        var result = ReplacementPatch()
        let replacer = TermReplacer(rules: replacements)
        guard !replacer.isEmpty else { return result }
        for (path, bytes) in files {
            if bytes.count > maximumFileBytes || bytes.prefix(8192).contains(0) || String(bytes: bytes, encoding: .utf8) == nil {
                result.filesSkipped += 1
                continue
            }
            result.add(path: path, bytes: bytes, replacer: replacer)
        }
        return result
    }

    private mutating func add(path: String, bytes: [UInt8], replacer: TermReplacer) {
        var lines = bytes.split(separator: 0x0A, omittingEmptySubsequences: false).map { Array($0) }
        let endsWithNewline = bytes.last == 0x0A
        if endsWithNewline { lines.removeLast() }
        var rewritten = lines
        var changed: [Int] = []
        for (index, line) in lines.enumerated() {
            let outcome = replacer.apply(to: line)
            for (ordinal, count) in outcome.replaced { replaced[ordinal, default: 0] += count }
            for (ordinal, count) in outcome.neighboursLeft { neighboursLeft[ordinal, default: 0] += count }
            if outcome.bytes != line {
                rewritten[index] = outcome.bytes
                changed.append(index)
            }
        }
        guard !changed.isEmpty else { return }
        filesChanged += 1
        let name = String(decoding: PathCoding.encode(Array(path.utf8), isSource: true), as: UTF8.self)
        let quoted = name.hasPrefix("\"")
        let old = quoted ? "\"a/" + name.dropFirst() : "a/" + name
        let new = quoted ? "\"b/" + name.dropFirst() : "b/" + name
        text += "diff --git \(old) \(new)\n--- \(old)\n+++ \(new)\n"
        for hunk in hunks(changed: changed, count: lines.count) {
            text += render(hunk, old: lines, new: rewritten, changed: Set(changed), endsWithNewline: endsWithNewline)
        }
    }

    /// Ranges of lines, each holding changed lines with three lines of context either side; ranges that touch are one.
    private func hunks(changed: [Int], count: Int) -> [ClosedRange<Int>] {
        var ranges: [ClosedRange<Int>] = []
        for index in changed {
            let low = max(0, index - Self.context)
            let high = min(count - 1, index + Self.context)
            if let last = ranges.last, low <= last.upperBound + 1 {
                ranges[ranges.count - 1] = last.lowerBound...max(last.upperBound, high)
            } else {
                ranges.append(low...high)
            }
        }
        return ranges
    }

    private func render(_ range: ClosedRange<Int>, old: [[UInt8]], new: [[UInt8]], changed: Set<Int>, endsWithNewline: Bool) -> String {
        let lastLine = old.count - 1
        var body = ""
        var count = 0
        var index = range.lowerBound
        while index <= range.upperBound {
            if changed.contains(index) {
                var end = index
                while end + 1 <= range.upperBound, changed.contains(end + 1) { end += 1 }
                body += Self.lines("-", from: old, index...end, lastLine: lastLine, endsWithNewline: endsWithNewline)
                body += Self.lines("+", from: new, index...end, lastLine: lastLine, endsWithNewline: endsWithNewline)
                count += end - index + 1
                index = end + 1
            } else {
                body += Self.lines(" ", from: old, index...index, lastLine: lastLine, endsWithNewline: endsWithNewline)
                count += 1
                index += 1
            }
        }
        return "@@ -\(range.lowerBound + 1),\(count) +\(range.lowerBound + 1),\(count) @@\n" + body
    }

    /// `lines` of `source`, each under `prefix`, with git's marker after the file's last line when it has no newline.
    private static func lines(
        _ prefix: String, from source: [[UInt8]], _ lines: ClosedRange<Int>, lastLine: Int, endsWithNewline: Bool
    ) -> String {
        var out = ""
        for line in lines {
            out += prefix + String(decoding: source[line], as: UTF8.self) + "\n"
            if line == lastLine, !endsWithNewline { out += "\\ No newline at end of file\n" }
        }
        return out
    }
}
