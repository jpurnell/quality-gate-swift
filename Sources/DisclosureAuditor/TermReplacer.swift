import Foundation

/// One private name and the public description that replaces it.
public struct ScrubReplacement: Sendable, Equatable {
    /// The term's position in the terms file; what a report names instead of the term.
    public let ordinal: Int
    let term: [UInt8]
    let text: [UInt8]

    /// Creates a replacement.
    ///
    /// - Parameters:
    ///   - ordinal: The term's 1-based position in the terms file.
    ///   - term: The name, in the exact case that is to be replaced.
    ///   - text: What it becomes.
    public init(ordinal: Int, term: String, text: String) {
        self.ordinal = ordinal
        self.term = Array(term.utf8)
        self.text = Array(text.utf8)
    }

    /// The replacements a terms file asks for: only a term that carries a description. A term without one is reported by the
    /// scan and left, which is the "otherwise fine" of the decision that private names get public descriptions where possible.
    public static func mapped(in terms: TermsFile) -> [ScrubReplacement] {
        terms.terms.compactMap { term in
            guard let description = term.description, !description.isEmpty else { return nil }
            return ScrubReplacement(ordinal: term.ordinal, term: term.spelled, text: description)
        }
    }
}

/// Replaces mapped terms in bytes: whole names only, the exact case that was mapped, in one pass.
///
/// This is the lesson of the 2026-09-08 scrub, which renamed three generic components that merely appeared beside a client's
/// name. A term is replaced only when nothing that could continue an identifier touches it on either side; `HostAppKit`,
/// `HostApp_x`, `xHostApp` and `HostApp-based` are neighbours, so they are counted and left. Replacement text is
/// never scanned again, and where two mapped terms start at the same place the longer wins.
struct TermReplacer: Equatable, Sendable {

    /// What a pass did.
    struct Outcome {
        /// The new bytes.
        var bytes: [UInt8]
        /// Replacements made, by term ordinal.
        var replaced: [Int: Int]
        /// Occurrences left because they touch an identifier character, by term ordinal.
        var neighboursLeft: [Int: Int]
    }

    private let rules: [ScrubReplacement]
    private let starts: [Bool]

    init(rules: [ScrubReplacement]) {
        self.rules = rules.filter { !$0.term.isEmpty }.sorted { $0.term.count > $1.term.count }
        var table = [Bool](repeating: false, count: 256)
        for rule in self.rules { table[Int(rule.term[0])] = true }
        starts = table
    }

    var isEmpty: Bool { rules.isEmpty }

    /// Letters, digits, underscore and hyphen continue a name; so does any non-ASCII byte, conservatively.
    private static func continuesName(_ byte: UInt8) -> Bool {
        (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A)
            || byte == 0x5F || byte == 0x2D || byte >= 0x80
    }

    func apply(to bytes: [UInt8]) -> Outcome {
        var outcome = Outcome(bytes: bytes, replaced: [:], neighboursLeft: [:])
        guard !rules.isEmpty else { return outcome }
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var index = 0
        var changed = false
        while index < bytes.count {
            let byte = bytes[index]
            if starts[Int(byte)], let rule = replacement(at: index, in: bytes, outcome: &outcome) {
                out.append(contentsOf: rule.text)
                outcome.replaced[rule.ordinal, default: 0] += 1
                index += rule.term.count
                changed = true
                continue
            }
            out.append(byte)
            index += 1
        }
        if changed { outcome.bytes = out }
        return outcome
    }

    /// The longest rule whose term stands as a whole name at `index`, counting each neighbour passed over on the way.
    private func replacement(at index: Int, in bytes: [UInt8], outcome: inout Outcome) -> ScrubReplacement? {
        for rule in rules where rule.term[0] == bytes[index] {
            let end = index + rule.term.count
            guard end <= bytes.count, bytes[index..<end].elementsEqual(rule.term) else { continue }
            let clearBefore = index == 0 || !Self.continuesName(bytes[index - 1])
            let clearAfter = end == bytes.count || !Self.continuesName(bytes[end])
            if clearBefore, clearAfter { return rule }
            outcome.neighboursLeft[rule.ordinal, default: 0] += 1
        }
        return nil
    }
}
