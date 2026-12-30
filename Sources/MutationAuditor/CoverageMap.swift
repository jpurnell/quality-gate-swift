import Foundation

/// Which lines the baseline's tests executed, read from `llvm-cov export` JSON.
///
/// The export must be made over **every** test bundle in the build (proposal §16b.2): SwiftPM's own coverage JSON
/// covers one bundle, and with per-target bundles that missed the file under test entirely in the spike.
public struct CoverageMap: Sendable {
    private var coveredLines: [String: Set<Int>] = [:]

    /// Reads an export. Paths in it are absolute; they are stored relative to `root`.
    public init(llvmCovExport data: Data, root: String) throws {
        let export = try JSONDecoder().decode(Export.self, from: data)
        let prefix = root.hasSuffix("/") ? root : root + "/"
        for unit in export.data {
            for file in unit.files {
                let relative = file.filename.hasPrefix(prefix) ? String(file.filename.dropFirst(prefix.count)) : file.filename
                coveredLines[relative, default: []].formUnion(Self.executedLines(file.segments))
            }
        }
    }

    /// Whether the export has any record of `file`.
    public func contains(file: String) -> Bool { coveredLines[file] != nil }

    /// Whether some test executed `line` of `file`.
    public func isCovered(file: String, line: Int) -> Bool { coveredLines[file]?.contains(line) ?? false }

    /// Lines with a non-zero execution count, following the rule `llvm-cov` uses for line counts: a line counts if
    /// the region active at its start, or a region that begins on it, is a counted, non-gap region that ran.
    static func executedLines(_ segments: [Segment]) -> Set<Int> {
        guard let lastLine = segments.last?.line, let firstLine = segments.first?.line else { return [] }
        var executed: Set<Int> = []
        var index = 0
        var wrapped: Segment?
        for line in firstLine...lastLine {
            var starting: [Segment] = []
            while index < segments.count, segments[index].line == line {
                starting.append(segments[index])
                index += 1
            }
            if isExecuted(starting: starting, wrapped: wrapped) { executed.insert(line) }
            if let last = starting.last { wrapped = last }
        }
        return executed
    }

    /// Whether a line ran, given the segments that start on it and the region active at its start.
    private static func isExecuted(starting: [Segment], wrapped: Segment?) -> Bool {
        let wrappedRan = wrapped.map { $0.hasCount && !$0.isGap && $0.count > 0 } ?? false
        let entryRan = starting.contains { $0.hasCount && $0.isRegionEntry && !$0.isGap && $0.count > 0 }
        // A region that runs from the start of this line covers it like a wrapped one.
        let startsAtColumnOne = starting.first.map { $0.column == 1 && $0.hasCount && !$0.isGap && $0.count > 0 } ?? false
        let wrappedApplies = starting.first.map { $0.column > 1 } ?? true
        return entryRan || startsAtColumnOne || (wrappedApplies && wrappedRan)
    }

    struct Export: Decodable {
        let data: [Unit]
    }

    struct Unit: Decodable {
        let files: [File]
    }

    struct File: Decodable {
        let filename: String
        let segments: [Segment]
    }

    struct Segment: Decodable {
        let line: Int
        let column: Int
        let count: UInt64
        let hasCount: Bool
        let isRegionEntry: Bool
        let isGap: Bool

        init(from decoder: Decoder) throws {
            var container = try decoder.unkeyedContainer()
            line = try container.decode(Int.self)
            column = try container.decode(Int.self)
            count = try container.decode(UInt64.self)
            hasCount = try container.decode(Bool.self)
            isRegionEntry = try container.decode(Bool.self)
            isGap = container.isAtEnd ? false : try container.decode(Bool.self)
        }
    }
}
