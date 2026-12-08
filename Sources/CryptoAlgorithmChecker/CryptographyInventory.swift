import Foundation
import QualityGateCore
import QualityGateLogging

/// Why `cryptography-inventory.json` could not be used.
///
/// Every case names what to correct, because the consequence of any of them is the same and is
/// not small: the whole file is set aside and nothing is covered until it is fixed.
enum InventoryError: Error, Sendable, Equatable {
    /// The file exists and could not be read.
    case unreadable(String)
    /// The file is not JSON.
    case notJSON(String)
    /// The top level is not a JSON object.
    case notAnObject
    /// `version` is absent or is not `1`. Carries what was found.
    case unsupportedVersion(String)
    /// `entries` is absent or is not an array.
    case entriesMissing
    /// An element of `entries` is not an object. Carries its position, from 1.
    case entryNotAnObject(Int)
    /// A required field is absent, of the wrong type, or empty.
    case fieldMissing(entry: String, field: String)
    /// `reviewBy` is not a real `YYYY-MM-DD` date.
    case invalidReviewBy(entry: String, value: String)
    /// Two entries share an id.
    case duplicateID(String)

    /// The reason, as a sentence fragment that completes "could not be used: …".
    var reason: String {
        switch self {
        case .unreadable(let detail):
            return "the file could not be read (\(detail))"
        case .notJSON(let detail):
            return "the file is not valid JSON (\(detail))"
        case .notAnObject:
            return "the top level must be an object with `version` and `entries`"
        case .unsupportedVersion(let found):
            return "`version` must be \(CryptographyInventory.supportedVersion), and \(found) was found"
        case .entriesMissing:
            return "`entries` must be an array of entry objects"
        case .entryNotAnObject(let position):
            return "entry \(position) is not an object"
        case .fieldMissing(let entry, let field):
            if field == "sourcePatterns" {
                return "\(entry) needs `sourcePatterns`, a non-empty array of non-empty strings"
            }
            return "\(entry) needs `\(field)`, a non-empty string"
        case .invalidReviewBy(let entry, let value):
            return "\(entry) has `reviewBy` \"\(value)\", which is not a date written YYYY-MM-DD"
        case .duplicateID(let id):
            return "more than one entry has the id '\(id)'"
        }
    }
}

/// The exceptions a project has recorded: which files may use a flagged algorithm, on whose
/// authority, and until when.
///
/// An exception is data rather than a comment. It has an owner and a date after which it stops
/// applying, and it lives in one file a reviewer can read from top to bottom.
struct CryptographyInventory: Sendable, Equatable {

    /// The file's name, looked for at the root of the project being checked.
    static let fileName = "cryptography-inventory.json"

    /// The only format version understood.
    static let supportedVersion = 1

    /// One recorded exception.
    struct Entry: Sendable, Equatable {
        /// Unique name of the exception, quoted in messages.
        let id: String
        /// What the key or primitive is for.
        let purpose: String
        /// The algorithm, as the owner names it.
        let algorithm: String
        /// Where the key lives.
        let location: String
        /// Who verifies what the key produces.
        let verifier: String
        /// Who dictates the algorithm.
        let dictatedBy: String
        /// How the key is rotated.
        let rotation: String
        /// The project or person answerable for the exception.
        let owner: String
        /// The last day the entry covers anything.
        let reviewBy: InventoryDate
        /// The files the entry covers — see ``SourcePattern``.
        let sourcePatterns: [String]
    }

    /// The recorded exceptions, in file order.
    let entries: [Entry]

    /// What the inventory says about one file on one day.
    enum Coverage: Sendable, Equatable {
        /// No entry's patterns match the file.
        case unmatched
        /// An entry matches and its `reviewBy` has not passed. Carries the entry's id.
        case covered(by: String)
        /// Entries match, and every one of them has a `reviewBy` in the past.
        case expired([Lapsed])
    }

    /// An entry that matched a file after its `reviewBy` date.
    struct Lapsed: Sendable, Equatable {
        /// The entry's id.
        let id: String
        /// The date it stopped covering, as written.
        let reviewBy: String
    }

    /// Parses an inventory, refusing anything it does not fully understand.
    ///
    /// - Parameter data: The file's bytes.
    /// - Returns: The inventory.
    /// - Throws: ``InventoryError`` naming the first thing wrong.
    static func parse(_ data: Data) throws(InventoryError) -> CryptographyInventory {
        let document: JSONValue
        do {
            document = try JSONDecoder().decode(JSONValue.self, from: data)
        } catch {
            throw .notJSON(error.localizedDescription)
        }
        guard case .object(let top) = document else { throw .notAnObject }
        guard case .number(let version)? = top["version"], Int(exactly: version) == supportedVersion else {
            throw .unsupportedVersion(top["version"]?.written ?? "nothing")
        }
        guard case .array(let rawEntries)? = top["entries"] else { throw .entriesMissing }

        var entries: [Entry] = []
        var seen: Set<String> = []
        for (offset, raw) in rawEntries.enumerated() {
            let entry = try parseEntry(raw, position: offset + 1)
            guard seen.insert(entry.id).inserted else { throw .duplicateID(entry.id) }
            entries.append(entry)
        }
        return CryptographyInventory(entries: entries)
    }

    /// Parses one element of `entries`.
    ///
    /// - Parameters:
    ///   - raw: The element.
    ///   - position: Its position in the array, from 1, used to name an entry that has no id.
    private static func parseEntry(_ raw: JSONValue, position: Int) throws(InventoryError) -> Entry {
        guard case .object(let fields) = raw else { throw .entryNotAnObject(position) }
        let id = try string("id", in: fields, entry: "entry \(position)")
        let label = "'\(id)'"
        let purpose = try string("purpose", in: fields, entry: label)
        let algorithm = try string("algorithm", in: fields, entry: label)
        let location = try string("location", in: fields, entry: label)
        let verifier = try string("verifier", in: fields, entry: label)
        let dictatedBy = try string("dictatedBy", in: fields, entry: label)
        let rotation = try string("rotation", in: fields, entry: label)
        let owner = try string("owner", in: fields, entry: label)
        let written = try string("reviewBy", in: fields, entry: label)
        guard let reviewBy = InventoryDate(written) else {
            throw .invalidReviewBy(entry: label, value: written)
        }
        guard case .array(let rawPatterns)? = fields["sourcePatterns"], !rawPatterns.isEmpty else {
            throw .fieldMissing(entry: label, field: "sourcePatterns")
        }
        var patterns: [String] = []
        for rawPattern in rawPatterns {
            guard case .string(let pattern) = rawPattern, !pattern.isEmpty else {
                throw .fieldMissing(entry: label, field: "sourcePatterns")
            }
            patterns.append(pattern)
        }
        return Entry(
            id: id, purpose: purpose, algorithm: algorithm, location: location, verifier: verifier,
            dictatedBy: dictatedBy, rotation: rotation, owner: owner, reviewBy: reviewBy,
            sourcePatterns: patterns)
    }

    /// A required, non-empty string field.
    private static func string(
        _ field: String, in fields: [String: JSONValue], entry: String
    ) throws(InventoryError) -> String {
        guard case .string(let value)? = fields[field], !value.isEmpty else {
            throw .fieldMissing(entry: entry, field: field)
        }
        return value
    }

    /// Whether, on `today`, any entry covers `relativePath`.
    ///
    /// An entry covers through its `reviewBy` date, inclusive, in UTC. A file matched by several
    /// entries is covered while any one of them is still in date.
    ///
    /// - Parameters:
    ///   - relativePath: The file, relative to the project root, with `/` separators.
    ///   - today: The UTC date of the run.
    /// - Returns: The coverage.
    func coverage(of relativePath: String, on today: InventoryDate) -> Coverage {
        var lapsed: [Lapsed] = []
        for entry in entries
        where entry.sourcePatterns.contains(where: { SourcePattern.matches($0, path: relativePath) }) {
            guard today > entry.reviewBy else { return .covered(by: entry.id) }
            lapsed.append(Lapsed(id: entry.id, reviewBy: entry.reviewBy.text))
        }
        return lapsed.isEmpty ? .unmatched : .expired(lapsed)
    }
}

/// What was found where the inventory should be.
enum InventoryState: Sendable, Equatable {
    /// No file. Every site is unmatched.
    case missing
    /// A file that could not be used. Every site is unmatched, and the reason is reported.
    case malformed(InventoryError)
    /// A usable inventory.
    case loaded(CryptographyInventory)

    /// Reads the inventory at the root of a project.
    ///
    /// - Parameter projectRoot: The project being checked.
    /// - Returns: What was found. Never throws: a file that cannot be used is a finding.
    static func load(projectRoot: URL) -> InventoryState {
        let url = projectRoot.appendingPathComponent(CryptographyInventory.fileName)
        guard FileManager.default.fileExists(atPath: url.path) else { return .missing }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            logger.warning(
                "crypto-algorithm could not read \(url.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return .malformed(.unreadable(error.localizedDescription))
        }
        do {
            return .loaded(try CryptographyInventory.parse(data))
        } catch {
            logger.warning(
                "crypto-algorithm set aside \(url.path, privacy: .public): \(error.reason, privacy: .public)")
            return .malformed(error)
        }
    }

    private static let logger = Logger(subsystem: "com.quality-gate", category: "CryptoAlgorithmChecker")
}

/// How an entry's `sourcePatterns` are matched against a file.
///
/// A pattern is a path relative to the project root, with `/` separators, compared
/// case-sensitively, component by component:
///
/// - `*` matches any run of characters within one component, and `?` exactly one.
/// - A component that is exactly `**` matches any number of components, including none.
/// - A pattern with no wildcard matches that file, or — read as a directory — everything
///   beneath it. A trailing `/` and a leading `./` are ignored.
///
/// A leading `/` never matches: the inventory is committed, and an absolute path would describe
/// one machine.
enum SourcePattern {

    /// Whether `pattern` matches `path`.
    ///
    /// - Parameters:
    ///   - pattern: One element of an entry's `sourcePatterns`.
    ///   - path: A file path relative to the project root.
    /// - Returns: `true` when the pattern covers the file.
    static func matches(_ pattern: String, path: String) -> Bool {
        var trimmed = Substring(pattern)
        while trimmed.hasPrefix("./") { trimmed = trimmed.dropFirst(2) }
        while trimmed.hasSuffix("/") { trimmed = trimmed.dropLast() }
        guard !trimmed.isEmpty, !trimmed.hasPrefix("/") else { return false }

        let patternParts = trimmed.split(separator: "/", omittingEmptySubsequences: false).map(Array.init)
        let pathParts = path.split(separator: "/", omittingEmptySubsequences: false).map(Array.init)
        let isLiteral = !trimmed.contains(where: { $0 == "*" || $0 == "?" })
        // A literal pattern also names a directory: everything beneath it is covered.
        let parts = isLiteral ? patternParts + [doubleStar] : patternParts
        if isLiteral && patternParts == pathParts { return true }
        return matches(parts[...], pathParts[...])
    }

    /// The component that spans directories.
    private static let doubleStar: [Character] = ["*", "*"]

    /// Matches pattern components against path components.
    ///
    /// Recursion-safe: every call drops at least one component from `pattern` or from `path`,
    /// and both are finite.
    private static func matches(_ pattern: ArraySlice<[Character]>, _ path: ArraySlice<[Character]>) -> Bool {
        guard let head = pattern.first else { return path.isEmpty }
        let rest = pattern.dropFirst()
        if head == doubleStar {
            // `**` takes no component, or takes one and stays in play.
            if matches(rest, path) { return true }
            guard !path.isEmpty else { return false }
            return matches(pattern, path.dropFirst())
        }
        guard let component = path.first, componentMatches(head, component) else { return false }
        return matches(rest, path.dropFirst())
    }

    /// Matches one path component against one pattern component, where `*` is any run of
    /// characters and `?` is exactly one.
    private static func componentMatches(_ pattern: [Character], _ text: [Character]) -> Bool {
        var patternIndex = 0
        var textIndex = 0
        var starIndex: Int?
        var resumeIndex = 0
        while textIndex < text.count {
            if patternIndex < pattern.count,
               pattern[patternIndex] == "?" || pattern[patternIndex] == text[textIndex] {
                patternIndex += 1
                textIndex += 1
            } else if patternIndex < pattern.count, pattern[patternIndex] == "*" {
                starIndex = patternIndex
                resumeIndex = textIndex
                patternIndex += 1
            } else if let star = starIndex {
                patternIndex = star + 1
                resumeIndex += 1
                textIndex = resumeIndex
            } else {
                return false
            }
        }
        while patternIndex < pattern.count, pattern[patternIndex] == "*" { patternIndex += 1 }
        return patternIndex == pattern.count
    }
}

extension JSONValue {

    /// The value as it would be quoted back to whoever wrote it.
    var written: String {
        switch self {
        case .null: return "null"
        case .bool(let value): return value ? "true" : "false"
        case .number(let value):
            if let whole = Int(exactly: value) { return String(whole) }
            return String(value)
        case .string(let value): return "\"\(value)\""
        case .array: return "an array"
        case .object: return "an object"
        }
    }
}
