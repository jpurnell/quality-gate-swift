import Foundation
import ProcessKernel

/// Counts of the commands in a stream.
public struct RewriteCounts: Equatable, Sendable {
    /// File contents.
    public var blobs = 0
    /// Commits.
    public var commits = 0
    /// Annotated tags.
    public var tags = 0
    /// Bare refs (lightweight tags and branch starts).
    public var resets = 0

    /// Creates zero counts.
    public init() {}

    mutating func add(_ event: FastExportEvent) {
        switch event {
        case .blob: blobs += 1
        case .commit: commits += 1
        case .tag: tags += 1
        case .reset: resets += 1
        }
    }
}

/// What a rewrite read and what it wrote.
public struct RewriteSummary: Equatable, Sendable {
    /// Commands read from the source repository.
    public var read = RewriteCounts()
    /// Commands written to the destination.
    public var written = RewriteCounts()
}

/// Why a rewrite did not happen.
public enum RewriteError: Error, Equatable, Sendable, CustomStringConvertible {
    /// The destination exists and holds something. A rewrite never writes into an existing repository.
    case destinationNotEmpty
    /// A git step exited non-zero. Names the step and the status, never git's output, which can quote a path.
    case git(step: String, status: Int32)

    /// A human-readable summary.
    public var description: String {
        switch self {
        case .destinationNotEmpty: return "the destination already exists and is not empty"
        case .git(let step, let status): return "git \(step) exited \(status)"
        }
    }
}

/// Rewrites a repository by transforming git's own export of it.
///
/// `git fast-export` → ``FastExportReader`` → the transform → ``FastExportWriter`` → `git fast-import`. The source is only ever
/// read. Both ends are git, so objects are produced by git and not by this package; what this package owns is the middle.
///
/// The stream passes through two files in a temporary directory rather than a pipe, so memory stays bounded by one command
/// and the cost is disk: about twice the uncompressed history. A pipe would remove it.
public enum RewriteEngine {

    /// Rewrites the branches and tags of the repository at `source` into a new bare repository at `destination`.
    ///
    /// Only `refs/heads` and `refs/tags` are exported. Pull-request and remote-tracking refs are what a new repository exists
    /// to leave behind.
    ///
    /// - Parameters:
    ///   - source: A repository. Never written to.
    ///   - destination: Where the new repository goes. Must not exist, or be an empty directory.
    ///   - branch: When given, the repository is created with a working tree and this branch is checked out; otherwise it is bare.
    ///   - transform: Maps each command to the commands to write in its place. The default keeps everything.
    /// - Returns: What was read and what was written.
    /// - Throws: ``RewriteError`` when the destination is occupied or a git step fails, ``FastExportError`` when the stream
    ///   cannot be read.
    public static func rewrite(
        source: String, into destination: String, checkingOut branch: String? = nil,
        transform: (FastExportEvent) throws -> [FastExportEvent] = { [$0] }
    ) throws -> RewriteSummary {
        try run(source: source, destination: destination, branch: branch, transform: transform)
    }

    /// Runs the whole pipeline except the last step: the transformed stream is counted and discarded, so nothing is created.
    ///
    /// The counts are the real counts, because it is the same code path; only the sink differs.
    ///
    /// - Parameters:
    ///   - source: A repository. Never written to.
    ///   - transform: Maps each command to the commands to write in its place.
    /// - Returns: What was read and what would have been written.
    public static func dryRun(
        source: String, transform: (FastExportEvent) throws -> [FastExportEvent]
    ) throws -> RewriteSummary {
        try run(source: source, destination: nil, branch: nil, transform: transform)
    }

    private static func run(
        source: String, destination: String?, branch: String?, transform: (FastExportEvent) throws -> [FastExportEvent]
    ) throws -> RewriteSummary {
        let files = FileManager.default
        var isDirectory: ObjCBool = false
        if let destination, files.fileExists(atPath: destination, isDirectory: &isDirectory) {
            guard isDirectory.boolValue, try files.contentsOfDirectory(atPath: destination).isEmpty else {
                throw RewriteError.destinationNotEmpty
            }
        }

        let work = files.temporaryDirectory.appendingPathComponent("rewrite-\(UUID().uuidString)")
        try files.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: work) } // silent: a leftover temp directory is harmless

        let exported = work.appendingPathComponent("export.stream").path
        let rewritten = work.appendingPathComponent("rewrite.stream").path

        if let destination { try git("init", ["init"] + (branch == nil ? ["--bare"] : []) + ["--quiet", destination]) }
        try shell(
            "export",
            #"exec /usr/bin/git -C "$1" fast-export --branches --tags --show-original-ids --reencode=yes "#
                + #"--tag-of-filtered-object=rewrite --signed-tags=strip --signed-commits=strip > "$2""#,
            [source, exported])

        let summary = try transformStream(from: exported, to: destination == nil ? "/dev/null" : rewritten, transform: transform)
        guard let destination else { return summary }

        try shell("import", #"exec /usr/bin/git -C "$1" fast-import --quiet --done < "$2""#, [destination, rewritten])
        // What a transform dropped was still imported, as unreachable objects in the pack. A rewrite that left them there
        // would keep the very content it removed, one `git cat-file` away.
        try git("gc", ["-C", destination, "gc", "--prune=now", "--quiet"])
        // A branch the source had checked out but the result no longer has is not an error: there is just nothing to check out.
        if let branch, GitRepository(root: destination).git(["rev-parse", "--verify", "-q", "refs/heads/" + branch]) != nil {
            try git("checkout", ["-C", destination, "checkout", "--quiet", "--force", branch])
        }
        return summary
    }

    private static func transformStream(
        from input: String, to output: String, transform: (FastExportEvent) throws -> [FastExportEvent]
    ) throws -> RewriteSummary {
        if output != "/dev/null" { FileManager.default.createFile(atPath: output, contents: nil) }
        let reading = try FileHandle(forReadingFrom: URL(fileURLWithPath: input))
        let writing = try FileHandle(forWritingTo: URL(fileURLWithPath: output))
        defer {
            try? reading.close() // silent: closing a handle we only read from
            try? writing.close() // silent: the writer has flushed; a failed close adds nothing
        }
        let reader = FastExportReader(handle: reading)
        let writer = FastExportWriter(handle: writing)
        var summary = RewriteSummary()
        while let event = try reader.next() {
            summary.read.add(event)
            for replacement in try transform(event) {
                try writer.write(replacement)
                summary.written.add(replacement)
            }
        }
        try writer.finish()
        return summary
    }

    private static func git(_ step: String, _ arguments: [String]) throws {
        let result = try ProcessRunner.run("/usr/bin/git", arguments: arguments, environment: Subprocess.scrubbedEnvironment(), timeout: 3600)
        guard result.exitCode == 0 else { throw RewriteError.git(step: step, status: result.exitCode) }
    }

    private static func shell(_ step: String, _ script: String, _ arguments: [String]) throws {
        let result = try ProcessRunner.run(
            "/bin/sh", arguments: ["-c", script, "sh"] + arguments, environment: Subprocess.scrubbedEnvironment(), timeout: 3600)
        guard result.exitCode == 0 else { throw RewriteError.git(step: step, status: result.exitCode) }
    }
}
