import Foundation
import Testing
@testable import QualityGateCore

/// ``GitProvenance`` against a real repository built for the test: the subject cap, the
/// since-SHA range, the text cap, and each way the session summary can be absent.
@Suite("GitProvenance capture")
struct GitProvenanceMutationTests {

    /// A fresh directory, not a repository until ``git(_:in:)`` makes it one.
    private static func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("provenance-mutation-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Runs git in `directory` with a fixed identity and clock, returning trimmed stdout.
    @discardableResult
    private static func git(_ arguments: [String], in directory: URL) throws -> String {
        var environment = GitProvenance.scrubbedGitEnvironment
        environment["GIT_AUTHOR_DATE"] = "2026-01-01T00:00:00Z"
        environment["GIT_COMMITTER_DATE"] = "2026-01-01T00:00:00Z"
        let output = try ProcessRunner.run(
            "/usr/bin/git",
            arguments: ["-C", directory.path, "-c", "user.name=Test", "-c", "user.email=test@example.invalid",
                        "-c", "commit.gpgsign=false"] + arguments,
            environment: environment)
        #expect(output.exitCode == 0)
        return output.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A repository with commits `c1` … `c<count>`.
    private static func repository(commits count: Int) throws -> URL {
        let url = try directory()
        try git(["init", "-q"], in: url)
        for index in 1...count {
            try git(["commit", "-q", "--allow-empty", "-m", "c\(index)"], in: url)
        }
        return url
    }

    @Test("HEAD is read, and without a since-SHA the newest twenty subjects are taken")
    func recentCap() throws {
        let repo = try Self.repository(commits: 21)
        defer { try? FileManager.default.removeItem(at: repo) } // silent: temporary fixture cleanup
        let head = try Self.git(["rev-parse", "HEAD"], in: repo)
        let result = GitProvenance.capture(repoPath: repo.path, sinceSHA: nil)
        #expect(result.headSHA == head)
        #expect(result.subjects == (2...21).reversed().map { "c\($0)" })
    }

    @Test("a since-SHA limits the subjects to the commits after it; an empty one does not")
    func sinceRange() throws {
        let repo = try Self.repository(commits: 3)
        defer { try? FileManager.default.removeItem(at: repo) } // silent: temporary fixture cleanup
        let first = try Self.git(["rev-parse", "HEAD~2"], in: repo)
        #expect(GitProvenance.capture(repoPath: repo.path, sinceSHA: first).subjects == ["c3", "c2"])
        #expect(GitProvenance.capture(repoPath: repo.path, sinceSHA: "").subjects == ["c3", "c2", "c1"])
    }

    @Test("a directory outside any repository has no HEAD")
    func notARepository() throws {
        let plain = try Self.directory()
        defer { try? FileManager.default.removeItem(at: plain) } // silent: temporary fixture cleanup
        let result = GitProvenance.capture(repoPath: plain.path, sinceSHA: nil)
        #expect(result == GitProvenance.Result(headSHA: nil, subjects: [], changelogDelta: nil, sessionSummary: nil))
    }

    @Test("the changelog delta is capped at 2000 characters")
    func changelogCap() throws {
        let plain = try Self.directory()
        defer { try? FileManager.default.removeItem(at: plain) } // silent: temporary fixture cleanup
        let body = String(repeating: "x", count: 3_000)
        try Data("## [Unreleased]\n\(body)\n".utf8).write(to: plain.appendingPathComponent("CHANGELOG.md"))
        let delta = GitProvenance.capture(repoPath: plain.path, sinceSHA: nil).changelogDelta
        #expect(delta == String("## [Unreleased]\n\(body)".prefix(2_000)))
        #expect(delta?.count == 2_000)
    }

    private static func summaries(in root: URL) -> URL {
        root.appendingPathComponent("development-guidelines/05_SUMMARIES", isDirectory: true)
    }

    @Test("the newest summary is read and trimmed")
    func summaryRead() throws {
        let plain = try Self.directory()
        defer { try? FileManager.default.removeItem(at: plain) } // silent: temporary fixture cleanup
        let dir = Self.summaries(in: plain)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("  the session  \n".utf8).write(to: dir.appendingPathComponent("2026-01-01_Work.md"))
        #expect(GitProvenance.capture(repoPath: plain.path, sinceSHA: nil).sessionSummary == "the session")
    }

    @Test("a summary of only whitespace is no summary")
    func summaryBlank() throws {
        let plain = try Self.directory()
        defer { try? FileManager.default.removeItem(at: plain) } // silent: temporary fixture cleanup
        let dir = Self.summaries(in: plain)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(" \n\t\n".utf8).write(to: dir.appendingPathComponent("2026-01-01_Work.md"))
        #expect(GitProvenance.capture(repoPath: plain.path, sinceSHA: nil).sessionSummary == nil)
    }

    @Test("a summaries directory holding only hidden files has no summary")
    func summaryHiddenOnly() throws {
        let plain = try Self.directory()
        defer { try? FileManager.default.removeItem(at: plain) } // silent: temporary fixture cleanup
        let dir = Self.summaries(in: plain)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("hidden".utf8).write(to: dir.appendingPathComponent(".DS_Store"))
        #expect(GitProvenance.capture(repoPath: plain.path, sinceSHA: nil).sessionSummary == nil)
    }

    @Test("a file where the summaries directory should be is not read as one")
    func summaryPathIsAFile() throws {
        let plain = try Self.directory()
        defer { try? FileManager.default.removeItem(at: plain) } // silent: temporary fixture cleanup
        let dir = Self.summaries(in: plain)
        try FileManager.default.createDirectory(at: dir.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not a directory".utf8).write(to: dir)
        #expect(GitProvenance.capture(repoPath: plain.path, sinceSHA: nil).sessionSummary == nil)
    }
}
