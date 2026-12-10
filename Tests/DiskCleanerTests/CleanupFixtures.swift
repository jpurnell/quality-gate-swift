import Foundation
import Testing
@testable import DiskCleaner
@testable import QualityGateCore

/// A temporary tree for cleanup tests. Everything is addressed by absolute path, so no test
/// moves the process working directory.
struct Fixture {
    let root: URL

    init() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        root = base.resolvingSymlinksInPath()
    }

    func remove() {
        // silent: best-effort cleanup of a temporary directory
        try? FileManager.default.removeItem(at: root)
    }

    func url(_ path: String) -> URL { root.appendingPathComponent(path) }

    @discardableResult
    func write(_ path: String, _ text: String = "x") throws -> URL {
        let file = url(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
        return file
    }

    func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: url(path).path) }

    /// Runs git in `path`, with an identity and no global configuration.
    @discardableResult
    func git(_ arguments: [String], in path: String = "") throws -> String {
        let result = try ProcessRunner.run(
            "/usr/bin/env",
            arguments: ["git", "-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "core.hooksPath=/dev/null"] + arguments,
            currentDirectory: url(path).path,
            environment: ChildProcessEnvironment.withoutGitRepositoryScope(ProcessInfo.processInfo.environment),
            timeout: 60)
        try #require(result.exitCode == 0, "git \(arguments.joined(separator: " ")): \(result.stderr)")
        return result.stdout
    }
}

/// A probe that reports what a test tells it to.
struct StubProbe: UsageProbe {
    var snapshotValue: UsageSnapshot? = UsageSnapshot(workingDirectories: [], commandLines: [])
    func snapshot() -> UsageSnapshot? { snapshotValue }
}
