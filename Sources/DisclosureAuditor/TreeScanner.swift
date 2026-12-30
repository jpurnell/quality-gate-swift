import Foundation
import QualityGateCore

/// Scans the tracked files of a working tree.
public enum TreeScanner {

    /// What a tree scan saw, so the coverage note can say what it did not.
    public struct Result: Sendable {
        /// The findings.
        public var findings: [DisclosureFinding] = []
        /// Private addresses excused by a `// Justification:` comment on the line above. Reported, never dropped.
        public var justified: [JustifiedAddress] = []
        /// Tracked files whose contents were read.
        public var filesScanned = 0
        /// Tracked files not read: binary, over the size ceiling, or gone from the working tree.
        public var filesSkipped = 0
    }

    /// A private address a justification comment excused: a place and the reason, never the address.
    public struct JustifiedAddress: Sendable, Equatable {
        /// The tracked file.
        public let path: String
        /// The line of the address.
        public let line: Int
        /// The reason the comment gave.
        public let reason: String
    }

    /// The largest file read. A tracked text file past this is data, not prose.
    public static let maximumFileBytes = 5_000_000

    /// Scans the tracked files.
    ///
    /// Companion content is reported once per file and its contents are not read: it is going to be moved, and what it
    /// says is not the point. Paths in `allowed` are not scanned at all; the caller reports each allow entry itself.
    public static func scan(repository: GitRepository, matcher: LineMatcher, allowed: Set<String>) -> Result? {
        guard let files = repository.trackedFiles() else { return nil }
        var result = Result()
        for path in files {
            if StructuralRules.isCompanionContent(path: path) {
                result.findings.append(DisclosureFinding(.companionContent, path: path))
                continue
            }
            if allowed.contains(path) { continue }
            let url = URL(fileURLWithPath: repository.root).appendingPathComponent(path)
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), // silent: a tracked file missing from the tree is counted as skipped, which the coverage note reports
                  data.count <= maximumFileBytes, !data.prefix(8000).contains(0) else {
                result.filesSkipped += 1
                continue
            }
            result.filesScanned += 1
            scanLines(of: String(decoding: data, as: UTF8.self), path: path, matcher: matcher, into: &result)
        }
        return result
    }

    /// Classifies every line of one file's text into `result`.
    private static func scanLines(of text: String, path: String, matcher: LineMatcher, into result: inout Result) {
        var lineNumber = 0
        var previous: String?
        for line in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            lineNumber += 1
            let classified = matcher.classify(String(line), path: path, previous: previous)
            previous = String(line)
            if let reason = classified.justified {
                result.justified.append(JustifiedAddress(path: path, line: lineNumber, reason: reason))
            }
            for hit in classified.hits {
                result.findings.append(DisclosureFinding(
                    hit.disclosureClass, path: path, line: lineNumber, termOrdinal: hit.termOrdinal,
                    derivedSource: hit.derivedSource))
            }
        }
    }
}
