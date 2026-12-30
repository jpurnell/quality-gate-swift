import Foundation

/// Why a fast-export stream could not be read.
///
/// Never carries stream content: a path or a message inside an error is the leak this package exists to prevent. A command
/// the reader does not handle is *named* (a fixed vocabulary word), never quoted.
public enum FastExportError: Error, Equatable, Sendable, CustomStringConvertible {
    /// The stream ended inside a command.
    case truncated
    /// A command was not shaped as the format says. The text is a fixed description, not stream content.
    case malformed(String)
    /// A command this reader does not handle. Reported rather than skipped: silently dropping part of a history is how a
    /// rewrite loses something nobody notices.
    case unsupported(String)

    /// A human-readable summary.
    public var description: String {
        switch self {
        case .truncated: return "the stream ended inside a command"
        case .malformed(let what): return "malformed stream: \(what)"
        case .unsupported(let word): return "unsupported stream command: \(word)"
        }
    }
}

// MARK: - events

/// One file's content, as a stream carries it.
public struct FastExportBlob: Equatable, Sendable {
    /// The mark later changes refer to.
    public var mark: String?
    /// The object id in the source repository.
    public var originalID: String?
    /// The bytes.
    public var data: [UInt8]

    init(mark: String?, originalID: String?, data: [UInt8]) {
        self.mark = mark
        self.originalID = originalID
        self.data = data
    }
}

/// One change to the tree a commit makes.
public enum FastExportFileChange: Equatable, Sendable {
    /// Add or change a file. `data` is a mark (`:12`) or, for a submodule, an object id.
    case modify(mode: String, data: String, path: [UInt8])
    /// Remove a path.
    case delete([UInt8])
    /// Copy a path.
    case copy(from: [UInt8], to: [UInt8])
    /// Move a path.
    case rename(from: [UInt8], to: [UInt8])
    /// Empty the tree before the changes that follow.
    case deleteAll
}

/// One commit.
public struct FastExportCommit: Equatable, Sendable {
    /// The ref it advances.
    public var ref: String
    /// The mark later events refer to.
    public var mark: String?
    /// The object id in the source repository.
    public var originalID: String?
    /// `Name <address> time zone`, as git writes it, without the leading word.
    public var author: [UInt8]?
    /// The same, for the committer.
    public var committer: [UInt8]
    /// The message's declared encoding, when it is not UTF-8.
    public var encoding: String?
    /// The message.
    public var message: [UInt8]
    /// The first parent, as a mark or an object id.
    public var from: String?
    /// The other parents.
    public var merges: [String]
    /// The tree changes.
    public var changes: [FastExportFileChange]

    init(
        ref: String, mark: String? = nil, originalID: String? = nil, author: [UInt8]? = nil, committer: [UInt8] = [],
        encoding: String? = nil, message: [UInt8] = [], from: String? = nil, merges: [String] = [],
        changes: [FastExportFileChange] = []
    ) {
        self.ref = ref
        self.mark = mark
        self.originalID = originalID
        self.author = author
        self.committer = committer
        self.encoding = encoding
        self.message = message
        self.from = from
        self.merges = merges
        self.changes = changes
    }
}

/// One annotated tag.
public struct FastExportTag: Equatable, Sendable {
    /// The tag's name, without `refs/tags/`.
    public var name: String
    /// The mark, if it has one.
    public var mark: String?
    /// What it points at.
    public var from: String?
    /// The object id in the source repository.
    public var originalID: String?
    /// `Name <address> time zone`, when the tag records a tagger.
    public var tagger: [UInt8]?
    /// The tag message.
    public var message: [UInt8]

    init(name: String, mark: String? = nil, from: String? = nil, originalID: String? = nil, tagger: [UInt8]? = nil, message: [UInt8] = []) {
        self.name = name
        self.mark = mark
        self.from = from
        self.originalID = originalID
        self.tagger = tagger
        self.message = message
    }
}

/// A ref pointing at a commit without a commit of its own: how a lightweight tag arrives.
public struct FastExportReset: Equatable, Sendable {
    /// The ref.
    public var ref: String
    /// What it points at.
    public var from: String?

    init(ref: String, from: String? = nil) {
        self.ref = ref
        self.from = from
    }
}

/// One command of the stream.
public enum FastExportEvent: Equatable, Sendable {
    /// File content.
    case blob(FastExportBlob)
    /// A commit.
    case commit(FastExportCommit)
    /// An annotated tag.
    case tag(FastExportTag)
    /// A bare ref.
    case reset(FastExportReset)
}

// MARK: - paths

/// git's C-style path quoting, in both directions.
enum PathCoding {

    /// Reads a path starting at `start`: quoted (with escapes) or bare (to the end of the line, or to a space when it is the
    /// first of two paths).
    static func decode(_ bytes: [UInt8], from start: Int, stopAtSpace: Bool) throws -> (path: [UInt8], next: Int) {
        guard start < bytes.count else { throw FastExportError.malformed("a path is missing") }
        guard bytes[start] == 0x22 else {
            let end = stopAtSpace ? (bytes[start...].firstIndex(of: 0x20) ?? bytes.count) : bytes.count
            return (Array(bytes[start..<end]), end)
        }
        var out: [UInt8] = []
        var i = start + 1
        while i < bytes.count {
            let c = bytes[i]
            if c == 0x22 { return (out, i + 1) }
            guard c == 0x5C else { out.append(c); i += 1; continue }
            i += 1
            guard i < bytes.count else { break }
            i = try decodeEscape(bytes, at: i, into: &out)
        }
        throw FastExportError.malformed("an unterminated quoted path")
    }

    /// The byte each single-character escape stands for.
    private static let simpleEscapes: [UInt8: UInt8] = [
        0x6E: 0x0A, 0x74: 0x09, 0x61: 0x07, 0x62: 0x08, 0x66: 0x0C, 0x72: 0x0D, 0x76: 0x0B, 0x5C: 0x5C, 0x22: 0x22,
    ]

    /// Decodes the escape whose first byte (after the backslash) is at `i`, appending it to `out`.
    /// - Returns: The index after the escape.
    private static func decodeEscape(_ bytes: [UInt8], at start: Int, into out: inout [UInt8]) throws -> Int {
        let e = bytes[start]
        if let decoded = simpleEscapes[e] {
            out.append(decoded)
            return start + 1
        }
        guard (0x30...0x37).contains(e) else {
            throw FastExportError.malformed("an unknown escape in a quoted path")
        }
        var i = start
        var value = 0
        var digits = 0
        while i < bytes.count, digits < 3, bytes[i] >= 0x30, bytes[i] <= 0x37 {
            value = value * 8 + Int(bytes[i] - 0x30)
            i += 1
            digits += 1
        }
        out.append(UInt8(truncatingIfNeeded: value))
        return i
    }

    /// A path as the stream spells it: quoted when it has to be.
    static func encode(_ path: [UInt8], isSource: Bool) -> [UInt8] {
        let needsQuote = path.first == 0x22
            || path.contains(where: { $0 < 0x20 || $0 == 0x7F || $0 == 0x22 || $0 == 0x5C })
            || (isSource && path.contains(0x20))
        guard needsQuote else { return path }
        var out: [UInt8] = [0x22]
        for c in path {
            switch c {
            case 0x22: out += [0x5C, 0x22]
            case 0x5C: out += [0x5C, 0x5C]
            case 0x0A: out += [0x5C, 0x6E]
            case 0x09: out += [0x5C, 0x74]
            case 0..<0x20, 0x7F: out += [0x5C, 0x30 + (c >> 6), 0x30 + ((c >> 3) & 7), 0x30 + (c & 7)]
            default: out.append(c)
            }
        }
        out.append(0x22)
        return out
    }
}

// MARK: - reading

/// Buffered reads from a file handle: lines, and exact byte counts.
final class ByteSource {
    private let handle: FileHandle
    private var buffer: [UInt8] = []
    private var position = 0
    private var exhausted = false
    private static let chunk = 1 << 20

    init(handle: FileHandle) { self.handle = handle }

    private func fill() throws -> Bool {
        guard !exhausted else { return false }
        if position > Self.chunk {
            buffer.removeFirst(position)
            position = 0
        }
        guard let data = try handle.read(upToCount: Self.chunk), !data.isEmpty else {
            exhausted = true
            return false
        }
        buffer.append(contentsOf: data)
        return true
    }

    /// The next line without its newline, or `nil` at the end.
    func line() throws -> [UInt8]? {
        var scanned = 0
        var more = true
        while more {
            if let newline = buffer[(position + scanned)...].firstIndex(of: 0x0A) {
                let out = Array(buffer[position..<newline])
                position = newline + 1
                return out
            }
            scanned = buffer.count - position
            more = try fill()
        }
        guard position < buffer.count else { return nil }
        let out = Array(buffer[position...])
        position = buffer.count
        return out
    }

    /// Exactly `count` bytes.
    func bytes(_ count: Int) throws -> [UInt8] {
        while buffer.count - position < count {
            if try !fill() { throw FastExportError.truncated }
        }
        let out = Array(buffer[position..<(position + count)])
        position += count
        return out
    }
}

/// Reads the commands of a `git fast-export` stream, one at a time.
///
/// Memory is bounded by the largest single command (one blob), never by the stream.
public final class FastExportReader {
    private let source: ByteSource
    private var pushedBack: [UInt8]?

    /// Reads from `handle` until it ends.
    public init(handle: FileHandle) { source = ByteSource(handle: handle) }

    private func readLine() throws -> [UInt8]? {
        if let line = pushedBack {
            pushedBack = nil
            return line
        }
        return try source.line()
    }

    private func unread(_ line: [UInt8]) { pushedBack = line }

    private static func text(_ bytes: [UInt8]) -> String { String(decoding: bytes, as: UTF8.self) }

    /// The command word and the rest of the line.
    private static func split(_ line: [UInt8]) -> (word: String, rest: [UInt8]) {
        guard let space = line.firstIndex(of: 0x20) else { return (text(line), []) }
        return (text(Array(line[..<space])), Array(line[(space + 1)...]))
    }

    /// A word safe to put in an error: letters and hyphens only, short.
    private static func vocabulary(_ word: String) -> String {
        let safe = word.prefix(24).allSatisfy { $0.isASCII && ($0.isLetter || $0 == "-") }
        return safe ? String(word.prefix(24)) : "?"
    }

    /// The next command, or `nil` at the end of the stream (or at `done`).
    public func next() throws -> FastExportEvent? {
        while let line = try readLine() {
            if line.isEmpty { continue }
            let (word, rest) = Self.split(line)
            switch word {
            case "blob": return .blob(try readBlob())
            case "commit": return .commit(try readCommit(ref: Self.text(rest)))
            case "tag": return .tag(try readTag(name: Self.text(rest)))
            case "reset": return .reset(try readReset(ref: Self.text(rest)))
            case "done": return nil
            case "progress", "checkpoint", "feature", "option": continue
            default: throw FastExportError.unsupported(Self.vocabulary(word))
            }
        }
        return nil
    }

    /// `data <n>`: the byte count is on the line already read; the bytes follow, and git writes one newline after them.
    private func readPayload(_ countText: [UInt8]) throws -> [UInt8] {
        guard let count = Int(Self.text(countText)), count >= 0 else { throw FastExportError.malformed("a data block has no byte count") }
        let payload = try source.bytes(count)
        if let next = try readLine(), !next.isEmpty { unread(next) }
        return payload
    }

    private func readBlob() throws -> FastExportBlob {
        var blob = FastExportBlob(mark: nil, originalID: nil, data: [])
        while let line = try readLine() {
            let (word, rest) = Self.split(line)
            switch word {
            case "mark": blob.mark = Self.text(rest)
            case "original-oid": blob.originalID = Self.text(rest)
            case "data":
                blob.data = try readPayload(rest)
                return blob
            default: throw FastExportError.unsupported(Self.vocabulary(word))
            }
        }
        throw FastExportError.truncated
    }

    private func readCommit(ref: String) throws -> FastExportCommit {
        var commit = FastExportCommit(ref: ref)
        var sawData = false
        headers: while let line = try readLine() {
            let (word, rest) = Self.split(line)
            switch word {
            case "mark": commit.mark = Self.text(rest)
            case "original-oid": commit.originalID = Self.text(rest)
            case "author": commit.author = rest
            case "committer": commit.committer = rest
            case "encoding": commit.encoding = Self.text(rest)
            case "data":
                commit.message = try readPayload(rest)
                sawData = true
                break headers
            default: throw FastExportError.unsupported(Self.vocabulary(word))
            }
        }
        guard sawData else { throw FastExportError.truncated }
        body: while let line = try readLine() {
            if line.isEmpty { break }
            let (word, rest) = Self.split(line)
            switch word {
            case "from": commit.from = Self.text(rest)
            case "merge": commit.merges.append(Self.text(rest))
            case "M": commit.changes.append(try Self.modify(rest))
            case "D": commit.changes.append(.delete(try PathCoding.decode(rest, from: 0, stopAtSpace: false).path))
            case "C", "R":
                let source = try PathCoding.decode(rest, from: 0, stopAtSpace: true)
                guard source.next < rest.count, rest[source.next] == 0x20 else { throw FastExportError.malformed("a copy or rename has one path") }
                let target = try PathCoding.decode(rest, from: source.next + 1, stopAtSpace: false).path
                commit.changes.append(word == "C" ? .copy(from: source.path, to: target) : .rename(from: source.path, to: target))
            case "deleteall": commit.changes.append(.deleteAll)
            default:
                unread(line)
                break body
            }
        }
        return commit
    }

    /// `M <mode> <dataref> <path>`.
    private static func modify(_ rest: [UInt8]) throws -> FastExportFileChange {
        guard let first = rest.firstIndex(of: 0x20),
              let second = rest[(first + 1)...].firstIndex(of: 0x20)
        else { throw FastExportError.malformed("a file change is missing a field") }
        let mode = text(Array(rest[..<first]))
        let data = text(Array(rest[(first + 1)..<second]))
        guard data != "inline" else { throw FastExportError.unsupported("inline") }
        let path = try PathCoding.decode(rest, from: second + 1, stopAtSpace: false).path
        return .modify(mode: mode, data: data, path: path)
    }

    private func readTag(name: String) throws -> FastExportTag {
        var tag = FastExportTag(name: name)
        while let line = try readLine() {
            let (word, rest) = Self.split(line)
            switch word {
            case "mark": tag.mark = Self.text(rest)
            case "from": tag.from = Self.text(rest)
            case "original-oid": tag.originalID = Self.text(rest)
            case "tagger": tag.tagger = rest
            case "data":
                tag.message = try readPayload(rest)
                return tag
            default: throw FastExportError.unsupported(Self.vocabulary(word))
            }
        }
        throw FastExportError.truncated
    }

    private func readReset(ref: String) throws -> FastExportReset {
        var reset = FastExportReset(ref: ref)
        guard let line = try readLine() else { return reset }
        guard !line.isEmpty else { return reset }
        let (word, rest) = Self.split(line)
        guard word == "from" else {
            unread(line)
            return reset
        }
        reset.from = Self.text(rest)
        if let next = try readLine(), !next.isEmpty { unread(next) }
        return reset
    }
}

// MARK: - writing

/// Writes commands in the form `git fast-import` reads.
public final class FastExportWriter {
    private let handle: FileHandle
    private var pending: [UInt8] = []
    private static let flushThreshold = 1 << 20

    /// Writes to `handle`.
    public init(handle: FileHandle) { self.handle = handle }

    private func line(_ text: String) { pending.append(contentsOf: Array(text.utf8)); pending.append(0x0A) }

    private func line(_ prefix: String, bytes: [UInt8]) {
        pending.append(contentsOf: Array(prefix.utf8))
        pending.append(contentsOf: bytes)
        pending.append(0x0A)
    }

    private func data(_ payload: [UInt8]) {
        line("data \(payload.count)")
        pending.append(contentsOf: payload)
        pending.append(0x0A)
    }

    private func flush() throws {
        guard !pending.isEmpty else { return }
        try handle.write(contentsOf: Data(pending))
        pending.removeAll(keepingCapacity: true)
    }

    /// Writes one command.
    public func write(_ event: FastExportEvent) throws {
        switch event {
        case .blob(let blob): writeBlob(blob)
        case .commit(let commit): writeCommit(commit)
        case .tag(let tag): writeTag(tag)
        case .reset(let reset):
            line("reset \(reset.ref)")
            if let from = reset.from { line("from \(from)") }
            line("")
        }
        if pending.count >= Self.flushThreshold { try flush() }
    }

    private func writeBlob(_ blob: FastExportBlob) {
        line("blob")
        if let mark = blob.mark { line("mark \(mark)") }
        if let id = blob.originalID { line("original-oid \(id)") }
        data(blob.data)
    }

    private func writeCommit(_ commit: FastExportCommit) {
        line("commit \(commit.ref)")
        if let mark = commit.mark { line("mark \(mark)") }
        if let id = commit.originalID { line("original-oid \(id)") }
        if let author = commit.author { line("author ", bytes: author) }
        line("committer ", bytes: commit.committer)
        if let encoding = commit.encoding { line("encoding \(encoding)") }
        data(commit.message)
        if let from = commit.from { line("from \(from)") }
        for merge in commit.merges { line("merge \(merge)") }
        for change in commit.changes { write(change) }
        line("")
    }

    private func writeTag(_ tag: FastExportTag) {
        line("tag \(tag.name)")
        if let mark = tag.mark { line("mark \(mark)") }
        if let from = tag.from { line("from \(from)") }
        if let id = tag.originalID { line("original-oid \(id)") }
        if let tagger = tag.tagger { line("tagger ", bytes: tagger) }
        data(tag.message)
    }

    private func write(_ change: FastExportFileChange) {
        switch change {
        case .modify(let mode, let data, let path):
            line("M \(mode) \(data) ", bytes: PathCoding.encode(path, isSource: false))
        case .delete(let path):
            line("D ", bytes: PathCoding.encode(path, isSource: false))
        case .copy(let from, let to):
            line("C ", bytes: PathCoding.encode(from, isSource: true) + [0x20] + PathCoding.encode(to, isSource: false))
        case .rename(let from, let to):
            line("R ", bytes: PathCoding.encode(from, isSource: true) + [0x20] + PathCoding.encode(to, isSource: false))
        case .deleteAll:
            line("deleteall")
        }
    }

    /// Ends the stream with `done` (which `git fast-import --done` requires, so a cut stream is an error, not a partial
    /// repository) and flushes.
    public func finish() throws {
        line("done")
        try flush()
    }
}
