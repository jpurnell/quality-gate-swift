import Foundation
import QualityGateCore
import Testing
@testable import ReleaseReadinessAuditor

/// A release pushed from a linked worktree, with the ref list git itself wrote.
///
/// A linked worktree cannot check out `main` while the main checkout holds it, so a release
/// from one is pushed as `git push --atomic origin HEAD:refs/heads/main refs/tags/<tag>`. Git
/// hands the hook the local side of that refspec *as it was typed* — `HEAD`, not a `refs/`
/// name — and a parser that demanded `refs/` on the local side rejected the whole list. Under
/// `--release-boundary` a rejected list is an empty push, so the tag sitting on the next line
/// was reported as absent from the push it was in.
///
/// These run real git against a real bare remote rather than a hand-written list, because the
/// hand-written lists in the unit tests all spelled the local side `refs/heads/main` — which is
/// how the parser came to agree with its tests and disagree with git.
@Suite("Release push from a linked worktree")
struct WorktreeReleasePushTests {

    private struct Fixture {
        let base: URL
        let main: URL
        let worktree: URL
        let captured: URL
    }

    private enum FixtureError: Error {
        case git(String)
    }

    @discardableResult
    private func git(_ arguments: [String], in directory: URL, home: URL, expectSuccess: Bool = true) throws -> String {
        let output = try ProcessRunner.run(
            "/usr/bin/git",
            arguments: ["-c", "user.name=t", "-c", "user.email=t@example.invalid", "-c", "commit.gpgsign=false",
                        "-c", "tag.gpgsign=false"] + arguments,
            currentDirectory: directory.path,
            environment: ["PATH": "/usr/bin:/bin", "HOME": home.path],
            mergeStderr: true,
            timeout: 120)
        if expectSuccess, output.exitCode != 0 {
            throw FixtureError.git("git \(arguments.joined(separator: " ")): \(output.stdout)")
        }
        return output.stdout
    }

    private func changelog(_ versions: [String]) -> String {
        "# Changelog\n\n" + versions.map { "## [\($0)] - 2026-12-08\n\n- An entry.\n" }.joined(separator: "\n")
    }

    /// A main checkout on `main` with `0.6.0` released to a bare remote, and a linked worktree
    /// under `.claude/worktrees/` on another branch whose HEAD documents `0.7.0`.
    ///
    /// The remote's `pre-push` hook is replaced by one that records its stdin and refuses the
    /// push, so each test reads exactly what git wrote and the remote never changes.
    private func makeFixture() throws -> Fixture {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("worktree-release-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        let main = base.appendingPathComponent("Demo", isDirectory: true)
        let remote = base.appendingPathComponent("remote.git", isDirectory: true)
        let worktree = main.appendingPathComponent(".claude/worktrees/release", isDirectory: true)
        let captured = base.appendingPathComponent("pre-push-stdin.txt")
        try FileManager.default.createDirectory(at: main, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: remote, withIntermediateDirectories: true)

        try git(["init", "-q", "--bare"], in: remote, home: base)
        try git(["init", "-q", "-b", "main"], in: main, home: base)
        try changelog(["0.6.0"]).write(
            to: main.appendingPathComponent("CHANGELOG.md"), atomically: true, encoding: .utf8)
        try "# Demo\n".write(to: main.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try git(["add", "-A"], in: main, home: base)
        try git(["commit", "-q", "-m", "0.6.0"], in: main, home: base)
        try git(["tag", "0.6.0"], in: main, home: base)
        try git(["remote", "add", "origin", remote.path], in: main, home: base)
        try git(["push", "-q", "origin", "main", "0.6.0"], in: main, home: base)

        try git(["worktree", "add", "-q", "-b", "release-work", worktree.path], in: main, home: base)
        try changelog(["0.7.0", "0.6.0"]).write(
            to: worktree.appendingPathComponent("CHANGELOG.md"), atomically: true, encoding: .utf8)
        try git(["commit", "-q", "-am", "0.7.0"], in: worktree, home: base)
        // Lightweight, as in the push that was refused.
        try git(["tag", "0.7.0"], in: worktree, home: base)

        let hook = main.appendingPathComponent(".git/hooks/pre-push")
        try FileManager.default.createDirectory(
            at: hook.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "#!/bin/sh\ncat > '\(captured.path)'\nexit 1\n".write(to: hook, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path)
        return Fixture(base: base, main: main, worktree: worktree, captured: captured)
    }

    /// Runs a push the hook refuses, and returns what git wrote to the hook's stdin.
    private func refListGitWrites(pushing refspecs: [String], in fixture: Fixture) throws -> String {
        try git(["push", "--atomic", "origin"] + refspecs, in: fixture.worktree, home: fixture.base, expectSuccess: false)
        return try String(contentsOf: fixture.captured, encoding: .utf8)
    }

    private func releaseFindings(pushedRefs: [PushedRef]?, in fixture: Fixture) async throws -> [Diagnostic] {
        var configuration = Configuration()
        configuration.projectRoot = fixture.worktree
        return try await ReleaseReadinessAuditor(pushedRefs: pushedRefs)
            .check(configuration: configuration).diagnostics
    }

    @Test("git spells the local side of HEAD:refs/heads/main as HEAD, and that is still a ref list")
    func headRefspecIsARefList() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.base) } // silent: temp fixture cleanup

        let written = try refListGitWrites(pushing: ["HEAD:refs/heads/main", "refs/tags/0.7.0"], in: fixture)

        #expect(written.hasPrefix("HEAD "))
        let refs = try #require(PushedRefs.parse(written))
        #expect(refs.count == 2)
        #expect(refs.compactMap(\.tagName) == ["0.7.0"])
    }

    @Test("a release pushed from a linked worktree as HEAD:refs/heads/main with its tag is not refused")
    func worktreeReleaseWithItsTagPasses() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.base) } // silent: temp fixture cleanup

        let written = try refListGitWrites(pushing: ["HEAD:refs/heads/main", "refs/tags/0.7.0"], in: fixture)
        // What the CLI does under `--release-boundary`: a list it cannot read is an empty push.
        let findings = try await releaseFindings(pushedRefs: PushedRefs.parse(written) ?? [], in: fixture)

        #expect(!findings.contains { $0.ruleId == "release-tag-unpushed" })
        #expect(!findings.contains { $0.ruleId == "release-untagged-version" })
        #expect(!findings.contains { $0.severity == .error })
    }

    @Test("the same push without the tag is still refused: documented, and unresolvable")
    func worktreeReleaseWithoutItsTagIsRefused() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.base) } // silent: temp fixture cleanup

        let written = try refListGitWrites(pushing: ["HEAD:refs/heads/main"], in: fixture)
        let refs = try #require(PushedRefs.parse(written))
        let findings = try await releaseFindings(pushedRefs: refs, in: fixture)

        let finding = try #require(findings.first { $0.ruleId == "release-tag-unpushed" })
        #expect(finding.severity == .error)
        #expect(finding.message.contains("`0.7.0`"))
    }

    @Test("an annotated tag pushed the same way passes too")
    func annotatedTagPasses() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.base) } // silent: temp fixture cleanup
        try git(["tag", "-d", "0.7.0"], in: fixture.worktree, home: fixture.base)
        try git(["tag", "-a", "0.7.0", "-m", "0.7.0"], in: fixture.worktree, home: fixture.base)

        let written = try refListGitWrites(pushing: ["HEAD:refs/heads/main", "0.7.0"], in: fixture)
        let findings = try await releaseFindings(pushedRefs: PushedRefs.parse(written) ?? [], in: fixture)

        #expect(!findings.contains { $0.severity == .error })
    }
}
