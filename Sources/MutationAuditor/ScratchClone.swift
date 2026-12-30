import Crypto
import Foundation
import QualityGateCore

/// The files of a source tree, and a digest of their content.
public enum SourceTree {
    /// Package-relative paths of the tree's files: what git tracks plus untracked files it does not ignore, or, outside
    /// a git repository, every file except build products.
    public static func files(root: String, shell: any MutationShell) -> [String] {
        let listed = shell.run("/usr/bin/git", ["ls-files", "-co", "--exclude-standard", "-z"], in: root, timeout: 120)
        if listed.exitCode == 0 {
            return listed.log.split(separator: "\0").map(String.init)
                .filter { !isBuildProduct($0) && (ContainedPath.join(root, $0).map(isRegularFile) ?? false) }.sorted()
        }
        return walk(root: root)
    }

    /// Directories that hold build products or repository metadata, never source: left out even when no ignore file
    /// says so, because the mutation work directory itself lives in `.build`.
    static let excludedDirectories: Set<String> = [".build", ".git", ".swiftpm"]

    static func isBuildProduct(_ relative: String) -> Bool {
        relative.split(separator: "/").contains { excludedDirectories.contains(String($0)) }
    }

    /// Every regular file under `root` except `.build`, `.git` and `.swiftpm`.
    public static func walk(root: String) -> [String] {
        let walker = FileTreeWalker(root: root)
        var files: [String] = []
        while let entry = walker.next() {
            switch entry.kind {
            case .directory where excludedDirectories.contains(entry.name):
                walker.skipDescendants()
            case .regularFile:
                files.append(entry.relativePath)
            default:
                break
            }
        }
        return files.sorted()
    }

    /// One SHA-256 over every file's path and content, in path order.
    public static func digest(root: String, files: [String]) -> String {
        var hasher = SHA256()
        for file in files.sorted() {
            hasher.update(data: Data(file.utf8))
            hasher.update(data: Data([0]))
            hasher.update(data: Data(contentDigest(ContainedPath.join(root, file).flatMap { FileManager.default.contents(atPath: $0) } ?? Data()).utf8))
            hasher.update(data: Data([10]))
        }
        return ContainedPath.hex(hasher.finalize())
    }

    /// SHA-256 of `data`, as hex.
    public static func contentDigest(_ data: Data) -> String {
        ContainedPath.hex(SHA256.hash(data: data))
    }

    static func isRegularFile(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), !isDirectory.boolValue else { return false }
        let attributes = try? FileManager.default.attributesOfItem(atPath: path) // silent: an unreadable entry is not a file we can copy
        return (attributes?[.type] as? FileAttributeType) == .typeRegular
    }
}

/// A persistent copy of the package under `.build/gate-mutation/<name>/`, re-synced before each run rather than
/// re-made, because a fresh copy's cold build cost 106–429 s in the spike (proposal §16b.5).
///
/// The working tree is never written. Mutants are applied here and only here.
public struct ScratchClone: Sendable {
    /// The package root.
    public let root: String
    /// The clone's directory.
    public let path: String

    /// The directory every mutation artifact lives under.
    public static func workDirectory(root: String) -> String {
        root + "/.build/" + GateArtifacts.mutation
    }

    /// The clone `name` of the package at `root`.
    public init(root: String, name: String = "clone") {
        self.root = root
        self.path = Self.workDirectory(root: root) + "/" + name
    }

    /// What one sync did.
    public struct SyncSummary: Sendable, Equatable {
        /// Files written because they were new or differed.
        public let copied: Int
        /// Files removed because the tree no longer has them.
        public let removed: Int
    }

    /// Makes the clone's files equal `files` of `source` (default: the package root). Unchanged files are left alone,
    /// so their timestamps, and the build's incremental state, survive. The clone's own `.build` is never touched.
    @discardableResult
    public func sync(files: [String], from source: String? = nil) throws -> SyncSummary {
        let source = source ?? root
        let manager = FileManager.default
        try manager.createDirectory(atPath: path, withIntermediateDirectories: true)
        var copied = 0
        for file in files {
            guard let from = ContainedPath.join(source, file), let to = ContainedPath.join(path, file) else { continue }
            guard let content = manager.contents(atPath: from) else { continue }
            if manager.contents(atPath: to) == content { continue }
            try manager.createDirectory(atPath: (to as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try content.write(to: URL(fileURLWithPath: to))
            copied += 1
        }
        let wanted = Set(files)
        var removed = 0
        for file in SourceTree.walk(root: path) where !wanted.contains(file) {
            guard let target = ContainedPath.join(path, file) else { continue }
            try manager.removeItem(atPath: target)
            removed += 1
        }
        return SyncSummary(copied: copied, removed: removed)
    }

    /// Writes `content` to `file` in the clone.
    public func write(_ file: String, _ content: String) throws {
        guard let target = ContainedPath.join(path, file) else { throw CocoaError(.fileWriteInvalidFileName) }
        try Data(content.utf8).write(to: URL(fileURLWithPath: target))
    }

    /// The clone's copy of `file`.
    public func read(_ file: String) -> String? {
        ContainedPath.join(path, file).flatMap { FileManager.default.contents(atPath: $0) }.map { String(decoding: $0, as: UTF8.self) }
    }
}

/// Who is using the mutation work directory. A second run while one is live is refused; a record left by a killed
/// run is reported and taken over (the clone is re-synced, so nothing it left behind is trusted).
public struct OwnerRecord: Sendable, Codable, Equatable {
    /// The owning process.
    public let pid: Int32
    /// When it started.
    public let started: Date

    /// The outcome of trying to take the directory.
    public enum Claim: Sendable, Equatable {
        /// It was free.
        case acquired
        /// A run that no longer exists had it; this run took it over.
        case tookOverStale(pid: Int32, started: Date)
        /// A live run has it.
        case held(pid: Int32)
    }

    static func file(root: String) -> String { ScratchClone.workDirectory(root: root) + "/owner.json" }

    static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    /// Whether a process exists. `EPERM` means it exists but belongs to someone else, which is still alive.
    public static func isAlive(_ pid: Int32) -> Bool {
        kill(pid, 0) == 0 || errno == EPERM
    }

    /// Claims the work directory for this process.
    public static func claim(root: String, now: Date = Date(), isAlive: (Int32) -> Bool = OwnerRecord.isAlive) throws -> Claim {
        let path = file(root: root)
        try FileManager.default.createDirectory(atPath: ScratchClone.workDirectory(root: root), withIntermediateDirectories: true)
        var claim = Claim.acquired
        if let data = FileManager.default.contents(atPath: path),
           let existing = try? decoder.decode(OwnerRecord.self, from: data) { // silent: an unreadable record is treated as absent and overwritten
            if existing.pid != getpid(), isAlive(existing.pid) { return .held(pid: existing.pid) }
            if existing.pid != getpid() { claim = .tookOverStale(pid: existing.pid, started: existing.started) }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(OwnerRecord(pid: getpid(), started: now)).write(to: URL(fileURLWithPath: path), options: .atomic)
        return claim
    }

    /// Releases the claim, if this process holds it.
    public static func release(root: String) {
        let path = file(root: root)
        guard let data = FileManager.default.contents(atPath: path),
              let existing = try? decoder.decode(OwnerRecord.self, from: data), // silent: nothing readable to release
              existing.pid == getpid() else { return }
        try? FileManager.default.removeItem(atPath: path) // silent: a record left behind is reported as stale by the next run
    }
}
