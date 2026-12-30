import Foundation
import QualityGateCore

/// Acknowledged equivalent mutants (ADR-003): a survivor whose change cannot alter observable behaviour, recorded with
/// a justification and **bound to the digest of the file it was made for**, so it expires the moment that code changes.
///
/// It is the only way to lower the survivor count without a test, so it is narrow: the justification must pass the
/// gate's `JustificationValidator`, every acknowledgement is listed on every run, and there is no comment marker.
/// The ledger is `.quality-gate-mutation-equivalents.json` at the package root, committed with the code.
public struct EquivalenceLedger: Sendable, Codable, Equatable {
    /// One acknowledgement.
    public struct Entry: Sendable, Codable, Equatable {
        /// The mutant's id.
        public let mutant: String
        /// SHA-256 of the file's content when it was acknowledged.
        public let fileDigest: String
        /// Why the change cannot alter behaviour.
        public let justification: String

        /// Creates an entry.
        public init(mutant: String, fileDigest: String, justification: String) {
            self.mutant = mutant
            self.fileDigest = fileDigest
            self.justification = justification
        }
    }

    /// The acknowledgements, sorted by mutant id.
    public private(set) var equivalents: [Entry]

    /// The ledger's file name.
    public static let fileName = ".quality-gate-mutation-equivalents.json"

    /// Creates a ledger.
    public init(equivalents: [Entry] = []) {
        self.equivalents = equivalents.sorted { $0.mutant < $1.mutant }
    }

    /// Reads the ledger at `root`; absent is empty.
    public static func load(root: String) -> EquivalenceLedger {
        guard let path = ContainedPath.join(root, fileName), let data = FileManager.default.contents(atPath: path),
              let ledger = try? JSONDecoder().decode(EquivalenceLedger.self, from: data) // silent: an unreadable ledger acknowledges nothing, so every survivor stays reported
        else { return EquivalenceLedger() }
        return ledger
    }

    /// Writes the ledger at `root`.
    public func save(root: String) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let path = ContainedPath.join(root, Self.fileName) else { throw CocoaError(.fileWriteInvalidFileName) }
        try encoder.encode(self).write(to: URL(fileURLWithPath: path), options: .atomic)
    }

    /// Why an acknowledgement was refused.
    public enum Refusal: Error, Equatable, CustomStringConvertible {
        /// The id does not name `file:line:column:operator:replacement`.
        case malformedId(String)
        /// The file does not exist.
        case missingFile(String)
        /// The justification does not pass the validator.
        case weakJustification(String)

        /// The refusal, worded for the person who asked.
        public var description: String {
            switch self {
            case .malformedId(let id): return "not a mutant id (file:line:column:operator:replacement): \(id)"
            case .missingFile(let file): return "no such file: \(file)"
            case .weakJustification(let why): return "the justification is refused: \(why)"
            }
        }
    }

    /// Records `mutant` as equivalent, bound to its file's current content.
    public mutating func acknowledge(mutant: String, justification: String, root: String) throws(Refusal) {
        let parts = mutant.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count >= 5, Int(parts[1]) != nil, Int(parts[2]) != nil else { throw .malformedId(mutant) }
        let file = String(parts[0])
        guard let path = ContainedPath.join(root, file), let data = FileManager.default.contents(atPath: path) else { throw .missingFile(file) }
        if let why = Self.refusal(justification) { throw .weakJustification(why) }
        let entry = Entry(mutant: mutant, fileDigest: SourceTree.contentDigest(data), justification: justification)
        equivalents = (equivalents.filter { $0.mutant != mutant } + [entry]).sorted { $0.mutant < $1.mutant }
    }

    static func refusal(_ justification: String) -> String? {
        switch JustificationValidator().validate("Justification: " + justification) {
        case .valid: return nil
        case .tooShort(let count): return "\(count) words; at least 8 are needed to say why the change cannot alter behaviour"
        case .generic(let phrase): return "\"\(phrase)\" is a stock phrase, not a reason"
        case .duplicate: return "the same text is used elsewhere"
        }
    }

    /// Marks survivors this ledger validly acknowledges, and reports every entry that applied, expired or was refused.
    public func apply(to report: MutationReport, root: String) -> (MutationReport, [Diagnostic]) {
        var report = report
        var diagnostics: [Diagnostic] = []
        var digests: [String: String] = [:]
        for entry in equivalents {
            guard let index = report.results.firstIndex(where: { $0.mutant.id == entry.mutant }) else { continue }
            let mutant = report.results[index].mutant
            let digest = digests[mutant.file] ?? ContainedPath.join(root, mutant.file).flatMap { FileManager.default.contents(atPath: $0) }.map(SourceTree.contentDigest) ?? ""
            digests[mutant.file] = digest
            if digest != entry.fileDigest {
                diagnostics.append(Diagnostic(severity: .note,
                    message: "an equivalence acknowledgement for `\(mutant.original)` → `\(mutant.replacement)` no longer applies: the file changed since it was made",
                    filePath: mutant.file, lineNumber: mutant.line, columnNumber: mutant.column, ruleId: "mutation.equivalent-stale"))
                continue
            }
            if let why = Self.refusal(entry.justification) {
                diagnostics.append(Diagnostic(severity: .warning,
                    message: "an equivalence acknowledgement is refused: \(why)",
                    filePath: mutant.file, lineNumber: mutant.line, columnNumber: mutant.column, ruleId: "mutation.equivalent-unjustified"))
                continue
            }
            guard report.results[index].outcome == .survived else { continue }
            report.results[index].acknowledgedEquivalent = true
            diagnostics.append(Diagnostic(severity: .note,
                message: "acknowledged equivalent: `\(mutant.original)` → `\(mutant.replacement)` — \(entry.justification)",
                filePath: mutant.file, lineNumber: mutant.line, columnNumber: mutant.column, ruleId: "mutation.equivalent"))
        }
        return (report, diagnostics)
    }
}
