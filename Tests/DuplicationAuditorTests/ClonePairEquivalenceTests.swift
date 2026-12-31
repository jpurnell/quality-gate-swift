import Foundation
import Testing
@testable import DuplicationAuditor

/// Pins `CloneDetector.detectPairs` to the pairwise seed-grouping it replaced.
///
/// The reference below is the original algorithm, kept verbatim in shape: every pair of
/// windows sharing a hash becomes a seed in its (fileA, fileB, offset) group, and each group's
/// contiguous starts merge into one maximal block. It is quadratic in the size of a hash
/// bucket, which is why production no longer uses it — and why it is the right oracle: the
/// replacement must emit exactly the same pairs, in the same order.
@Suite("Duplication: pair detection matches the pairwise reference")
struct ClonePairEquivalenceTests {

    /// A tiny deterministic generator (SplitMix64), so every run sees the same streams.
    private struct SplitMix64 {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    /// A file of `count` tokens drawn from an `alphabet`-letter vocabulary. A small vocabulary
    /// makes windows repeat often, which fills hash buckets — the case the rewrite targets.
    private static func stream(_ name: String, count: Int, alphabet: Int, rng: inout SplitMix64) -> FileTokenStream {
        let tokens = (0..<count).map { index in
            NormalizedToken(text: "t\(rng.next() % UInt64(alphabet))", line: index / 8 + 1)
        }
        return FileTokenStream(absolutePath: "/\(name)", relativePath: name, tokens: tokens)
    }

    /// A file made of one token repeated: every window is identical, so one bucket holds them
    /// all and every same-file pair overlaps its partner.
    private static func uniform(_ name: String, count: Int) -> FileTokenStream {
        let tokens = (0..<count).map { NormalizedToken(text: "0", line: $0 + 1) }
        return FileTokenStream(absolutePath: "/\(name)", relativePath: name, tokens: tokens)
    }

    // MARK: - Reference

    private struct GroupKey: Hashable {
        let fileA: Int
        let fileB: Int
        let delta: Int
    }

    private static func referencePairs(files: [FileTokenStream], minTokens: Int) -> [ClonePair] {
        let window = max(1, minTokens)
        var pairs: [ClonePair] = []
        for (key, startSet) in referenceGroups(files: files, window: window) {
            pairs += referenceRuns(key: key, starts: startSet.sorted(), window: window)
        }
        return pairs.sorted(by: canonicallyOrdered)
    }

    /// Every pair of windows sharing a hash, filed under (fileA, fileB, offset).
    private static func referenceGroups(files: [FileTokenStream], window: Int) -> [GroupKey: Set<Int>] {
        var occurrences: [UInt64: [(file: Int, start: Int)]] = [:]
        for (fileIndex, file) in files.enumerated() {
            for (start, hash) in CloneDetector.windowHashes(for: file, window: window).enumerated() {
                occurrences[hash, default: []].append((fileIndex, start))
            }
        }
        var groups: [GroupKey: Set<Int>] = [:]
        for list in occurrences.values where list.count >= 2 {
            for i in 0..<(list.count - 1) {
                for j in (i + 1)..<list.count {
                    let key = GroupKey(fileA: list[i].file, fileB: list[j].file, delta: list[j].start - list[i].start)
                    groups[key, default: []].insert(list[i].start)
                }
            }
        }
        return groups
    }

    /// One group's contiguous starts merged into maximal blocks, self-overlaps dropped.
    private static func referenceRuns(key: GroupKey, starts: [Int], window: Int) -> [ClonePair] {
        var pairs: [ClonePair] = []
        var index = 0
        while index < starts.count {
            let runBegin = starts[index]
            var runEnd = runBegin
            while index + 1 < starts.count, starts[index + 1] == runEnd + 1 {
                index += 1
                runEnd = starts[index]
            }
            index += 1
            let tokenCount = runEnd - runBegin + window
            let startB = runBegin + key.delta
            if key.fileA == key.fileB, startB < runBegin + tokenCount { continue }
            pairs.append(ClonePair(fileA: key.fileA, startA: runBegin, fileB: key.fileB,
                                   startB: startB, tokenCount: tokenCount))
        }
        return pairs
    }

    private static func canonicallyOrdered(_ lhs: ClonePair, _ rhs: ClonePair) -> Bool {
        if lhs.fileA != rhs.fileA { return lhs.fileA < rhs.fileA }
        if lhs.startA != rhs.startA { return lhs.startA < rhs.startA }
        if lhs.fileB != rhs.fileB { return lhs.fileB < rhs.fileB }
        if lhs.startB != rhs.startB { return lhs.startB < rhs.startB }
        return lhs.tokenCount < rhs.tokenCount
    }

    // MARK: - Tests

    @Test("Random small-vocabulary streams produce the reference's pairs", arguments: [
        (seed: UInt64(1), alphabet: 2, window: 4),
        (seed: UInt64(2), alphabet: 3, window: 5),
        (seed: UInt64(3), alphabet: 4, window: 3),
        (seed: UInt64(4), alphabet: 6, window: 6),
    ])
    func randomStreamsMatchReference(seed: UInt64, alphabet: Int, window: Int) {
        var rng = SplitMix64(state: seed)
        let files = (0..<4).map { Self.stream("F\($0).swift", count: 160, alphabet: alphabet, rng: &rng) }
        let expected = Self.referencePairs(files: files, minTokens: window)
        #expect(!expected.isEmpty)
        #expect(CloneDetector.detectPairs(files: files, minTokens: window) == expected)
    }

    @Test("A run of one repeated token yields the reference's pairs, none self-overlapping")
    func uniformRunMatchesReference() {
        let files = [Self.uniform("A.swift", count: 120), Self.uniform("B.swift", count: 90)]
        let expected = Self.referencePairs(files: files, minTokens: 10)
        let actual = CloneDetector.detectPairs(files: files, minTokens: 10)
        #expect(actual == expected)
        #expect(actual.contains { $0.fileA == 0 && $0.fileB == 1 && $0.startA == 0 && $0.startB == 0 && $0.tokenCount == 90 })
    }

    @Test("A planted clone between two files is one maximal pair")
    func plantedClonePinned() {
        let shared = (0..<12).map { NormalizedToken(text: "s\($0)", line: $0 + 1) }
        let left = (0..<5).map { NormalizedToken(text: "l\($0)", line: $0 + 1) } + shared
        let right = (0..<3).map { NormalizedToken(text: "r\($0)", line: $0 + 1) } + shared
            + [NormalizedToken(text: "end", line: 99)]
        let files = [
            FileTokenStream(absolutePath: "/L.swift", relativePath: "L.swift", tokens: left),
            FileTokenStream(absolutePath: "/R.swift", relativePath: "R.swift", tokens: right),
        ]
        #expect(CloneDetector.detectPairs(files: files, minTokens: 6)
            == [ClonePair(fileA: 0, startA: 5, fileB: 1, startB: 3, tokenCount: 12)])
    }
}
