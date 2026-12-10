import Foundation
import Testing
@testable import DiskCleaner
@testable import QualityGateCore

/// A repository with a local bare `origin`; no network.
private struct Repository {
    let fixture: Fixture

    init() throws {
        fixture = try Fixture()
        try fixture.git(["init", "-q", "--bare", "-b", "main", "origin.git"])
        try fixture.git(["clone", "-q", "origin.git", "repo"])
        try fixture.write("repo/.gitignore", ".build/\n.env\n.DS_Store\n")
        try fixture.git(["add", "."], in: "repo")
        try fixture.git(["commit", "-qm", "init"], in: "repo")
        try fixture.git(["push", "-q", "origin", "HEAD:main"], in: "repo")
        try fixture.git(["fetch", "-q"], in: "repo")
    }

    var path: String { fixture.url("repo").path }
    func worktree(_ name: String) throws {
        try fixture.git(["worktree", "add", "-q", "-b", name, fixture.url("wt-\(name)").path, "origin/main"], in: "repo")
        try fixture.write("wt-\(name)/.build/obj")
    }
    func commit(_ name: String) throws {
        try fixture.write("wt-\(name)/\(name).txt", name)
        try fixture.git(["add", "\(name).txt"], in: "wt-\(name)")
        try fixture.git(["commit", "-qm", name], in: "wt-\(name)")
    }
    func push(_ name: String) throws { try fixture.git(["push", "-q", "origin", name], in: "wt-\(name)") }
    func land(_ name: String) throws {
        try fixture.git(["merge", "-q", "--no-ff", "-m", "land \(name)", name], in: "repo")
        try fixture.git(["push", "-q", "origin", "HEAD:main"], in: "repo")
    }
    func hasBranch(_ name: String, in repo: String = "repo") throws -> Bool {
        try !fixture.git(["branch", "--list", name], in: repo).isEmpty
    }
}

private struct NoPullRequests: PullRequestSource {
    func mergedHeads(in repository: String) -> Set<String> { [] }
}

private struct MergedHeads: PullRequestSource {
    let heads: Set<String>
    func mergedHeads(in repository: String) -> Set<String> { heads }
}

@Suite("Landed work")
struct LandedWorkTests {

    private func cleaner(
        _ repository: Repository, remote: Bool = false, build: Bool = false, probe: StubProbe = StubProbe(),
        pullRequests: any PullRequestSource = NoPullRequests()
    ) -> LandedWork {
        LandedWork(
            repository: repository.path, includeRemote: remote, includeBuild: build,
            probe: probe, pullRequests: pullRequests)
    }

    /// Four landed-and-pushed branches, three of them with a reason to stay, plus two unfinished.
    private func standard() throws -> Repository {
        let repository = try Repository()
        for name in ["landed", "dirty", "secret", "locked"] {
            try repository.worktree(name)
            try repository.commit(name)
            try repository.push(name)
            try repository.land(name)
        }
        try repository.fixture.write("wt-dirty/untracked.txt", "more")
        try repository.fixture.write("wt-secret/.env", "KEY=1")
        try repository.fixture.git(["worktree", "lock", repository.fixture.url("wt-locked").path], in: "repo")
        try repository.worktree("unlanded")
        try repository.commit("unlanded")
        try repository.worktree("fresh")
        try repository.fixture.write("repo/.build/obj")
        return repository
    }

    private func decision(_ items: [CleanupItem], _ kind: CleanupItem.Kind, _ branch: String) -> Decision? {
        items.first { $0.kind == kind && $0.branch == branch }?.decision
    }

    @Test("Planning removes nothing and says what would go")
    func planOnly() throws {
        let repository = try standard(); defer { repository.fixture.remove() }

        let items = cleaner(repository, remote: true, build: true).plan()

        #expect(decision(items, .worktree, "landed") == .remove(.landed))
        #expect(repository.fixture.exists("wt-landed"))
        #expect(try repository.hasBranch("landed"))
        #expect(try repository.hasBranch("landed", in: "origin.git"))
        #expect(repository.fixture.exists("repo/.build/obj"))
    }

    @Test("Each reason to keep a worktree is given", arguments: [
        ("dirty", KeepReason.uncommitted),
        ("secret", KeepReason.unknownIgnored),
        ("locked", KeepReason.locked),
        ("unlanded", KeepReason.notLanded),
        ("fresh", KeepReason.notLanded),
    ])
    func keeps(branch: String, reason: KeepReason) throws {
        let repository = try standard(); defer { repository.fixture.remove() }

        let items = cleaner(repository).plan()

        #expect(decision(items, .worktree, branch) == .keep(reason))
    }

    @Test("Applying removes landed work only, and leaves remotes and the main build")
    func applies() throws {
        let repository = try standard(); defer { repository.fixture.remove() }
        let work = cleaner(repository)

        _ = work.apply(work.plan())

        #expect(!repository.fixture.exists("wt-landed"))
        #expect(try !repository.hasBranch("landed"))
        #expect(try repository.hasBranch("landed", in: "origin.git"))
        #expect(repository.fixture.exists("repo/.build/obj"))
        #expect(repository.fixture.exists("wt-dirty/untracked.txt"))
        #expect(repository.fixture.exists("wt-secret/.env"))
        #expect(repository.fixture.exists("wt-locked"))
        #expect(repository.fixture.exists("wt-unlanded"))
        #expect(repository.fixture.exists("wt-fresh"))
        #expect(try repository.hasBranch("fresh"))
    }

    @Test("With remote and build, landed remote branches and the main build go too")
    func appliesRemoteAndBuild() throws {
        let repository = try standard(); defer { repository.fixture.remove() }
        let work = cleaner(repository, remote: true, build: true)

        _ = work.apply(work.plan())

        #expect(try !repository.hasBranch("landed", in: "origin.git"))
        #expect(try repository.hasBranch("dirty", in: "origin.git"))
        #expect(!repository.fixture.exists("repo/.build"))
        #expect(try repository.hasBranch("main"))
    }

    @Test("A worktree in use is kept")
    func inUse() throws {
        let repository = try standard(); defer { repository.fixture.remove() }
        let probe = StubProbe(snapshotValue: UsageSnapshot(
            workingDirectories: [repository.fixture.url("wt-landed").path], commandLines: []))

        let items = cleaner(repository, probe: probe).plan()

        #expect(decision(items, .worktree, "landed") == .keep(.inUse))
        #expect(decision(items, .branch, "landed") == nil)
    }

    @Test("When usage cannot be determined, no worktree is removed")
    func probeFailure() throws {
        let repository = try standard(); defer { repository.fixture.remove() }

        let items = cleaner(repository, probe: StubProbe(snapshotValue: nil)).plan()

        #expect(decision(items, .worktree, "landed") == .keep(.probeFailed))
    }

    @Test("A squash merge GitHub records counts as landed")
    func squashed() throws {
        let repository = try Repository(); defer { repository.fixture.remove() }
        try repository.worktree("squashed")
        try repository.commit("squashed")
        let tip = try repository.fixture.git(["rev-parse", "squashed"], in: "repo")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let items = cleaner(repository, pullRequests: MergedHeads(heads: [tip])).plan()

        #expect(decision(items, .worktree, "squashed") == .remove(.landed))
    }

    @Test("A branch whose only extra commit is its own merge is not landed")
    func mergeOnly() throws {
        let repository = try Repository(); defer { repository.fixture.remove() }
        try repository.worktree("side")
        try repository.commit("side")
        try repository.land("side")
        try repository.worktree("merging")
        try repository.fixture.git(["reset", "-q", "--hard", "HEAD~1"], in: "wt-merging")
        try repository.fixture.git(["merge", "-q", "--no-ff", "-m", "resolve", "side"], in: "wt-merging")

        let items = cleaner(repository).plan()

        #expect(decision(items, .worktree, "merging") == .keep(.notLanded))
    }

    @Test("A repository that cannot be fetched is left alone")
    func fetchFails() throws {
        let repository = try standard(); defer { repository.fixture.remove() }
        try FileManager.default.removeItem(at: repository.fixture.url("origin.git"))

        let items = cleaner(repository).plan()

        #expect(items.map(\.decision) == [.keep(.fetchFailed)])
        #expect(items.map(\.kind) == [.repository])
    }

    @Test("A stale worktree record is pruned")
    func staleRecord() throws {
        let repository = try Repository(); defer { repository.fixture.remove() }
        try repository.worktree("vanished")
        try repository.commit("vanished")
        try FileManager.default.removeItem(at: repository.fixture.url("wt-vanished"))
        let work = cleaner(repository)

        let items = work.plan()
        _ = work.apply(items)

        #expect(items.contains { $0.kind == .staleRecords })
        #expect(try !repository.fixture.git(["worktree", "list"], in: "repo").contains("wt-vanished"))
        #expect(try repository.hasBranch("vanished"))
    }

    @Test("Repositories under a root are each found once, and linked worktrees are not")
    func discovery() throws {
        let repository = try standard(); defer { repository.fixture.remove() }
        try FileManager.default.createSymbolicLink(
            at: repository.fixture.url("alias"), withDestinationURL: repository.fixture.url("repo"))

        let found = LandedWork.repositories(under: repository.fixture.root.path)

        #expect(found == [repository.path])
    }
}
