import Foundation
import Testing
import ProcessKernel
@testable import DisclosureAuditor

@Suite("disclosure scrub: dropping paths, pruning what becomes empty")
struct ScrubPathTests {

    private let plan = ScrubPlan(dropPaths: ["HANDOFF.md"], dropDirectories: ["project"])

    private func git(_ root: String, _ arguments: [String]) throws -> ProcessRunner.Output {
        try ProcessRunner.run(
            "/usr/bin/git", arguments: ["-C", root] + arguments, environment: Subprocess.scrubbedEnvironment(), timeout: 60)
    }

    private func out(_ root: String, _ arguments: [String]) throws -> String {
        try git(root, arguments).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: the plan

    @Test("a directory rule matches below it, not a sibling that shares its prefix, and not a nested directory of the same name")
    func planMatching() {
        #expect(plan.shouldDrop(Array("project/a.md".utf8)))
        #expect(plan.shouldDrop(Array("project/deep/a.md".utf8)))
        #expect(plan.shouldDrop(Array("HANDOFF.md".utf8)))
        #expect(!plan.shouldDrop(Array("project-notes/a.md".utf8)))
        #expect(!plan.shouldDrop(Array("Sources/Foo/project/a.swift".utf8)))
        #expect(!plan.shouldDrop(Array("docs/HANDOFF.md".utf8)))
        #expect(!plan.shouldDrop(Array("projectile".utf8)))
    }

    // MARK: the transform, on synthetic streams

    private func commit(_ mark: String, from: String? = nil, merges: [String] = [], _ paths: [String]) -> FastExportEvent {
        .commit(FastExportCommit(
            ref: "refs/heads/main", mark: mark, author: Array("A <a@b.c> 1 +0000".utf8), committer: Array("A <a@b.c> 1 +0000".utf8),
            message: Array("m\n".utf8), from: from, merges: merges,
            changes: paths.map { .modify(mode: "100644", data: ":1", path: Array($0.utf8)) }))
    }

    @Test("a commit whose changes are all dropped is pruned, and the commit after it is parented on its parent")
    func pruneAndReparent() throws {
        let t = ScrubTransform(plan: plan)
        _ = try t.apply(commit(":10", ["README.md"]))
        let pruned = try t.apply(commit(":11", from: ":10", ["project/x.md"]))
        #expect(pruned == [.reset(FastExportReset(ref: "refs/heads/main", from: ":10"))])
        let next = try t.apply(commit(":12", from: ":11", ["a.txt"]))
        guard case .commit(let kept) = next.first else { Issue.record("expected a commit"); return }
        #expect(kept.from == ":10")
        #expect(t.report.commitsPruned == 1)
    }

    @Test("a commit that never had a change is kept: only a commit that BECAME empty is pruned")
    func emptyStaysEmpty() throws {
        let t = ScrubTransform(plan: plan)
        let result = try t.apply(commit(":10", []))
        #expect(result.count == 1)
        #expect(t.report.commitsPruned == 0)
    }

    @Test("dropped changes are counted, and a kept commit keeps its other changes")
    func partialDrop() throws {
        let t = ScrubTransform(plan: plan)
        let result = try t.apply(commit(":10", ["README.md", "project/a.md", "HANDOFF.md", "src/b.swift"]))
        guard case .commit(let c) = result.first else { Issue.record("expected a commit"); return }
        #expect(c.changes.map { String(decoding: $0.pathBytes, as: UTF8.self) } == ["README.md", "src/b.swift"])
        #expect(t.report.changesDropped == 2)
    }

    @Test("a root that is pruned leaves its child a root")
    func prunedRoot() throws {
        let t = ScrubTransform(plan: plan)
        #expect(try t.apply(commit(":10", ["project/x.md"])).isEmpty)
        guard case .commit(let c) = try t.apply(commit(":11", from: ":10", ["a.txt"])).first else { Issue.record("expected a commit"); return }
        #expect(c.from == nil)
    }

    @Test("a merge whose parents collapse to one becomes a plain commit")
    func mergeCollapse() throws {
        let t = ScrubTransform(plan: plan)
        _ = try t.apply(commit(":10", ["README.md"]))
        _ = try t.apply(commit(":11", from: ":10", ["project/a.md"]))
        _ = try t.apply(commit(":12", from: ":10", ["project/b.md"]))
        guard case .commit(let c) = try t.apply(commit(":13", from: ":11", merges: [":12"], ["src/c.swift"])).first else {
            Issue.record("expected a commit"); return
        }
        #expect(c.from == ":10")
        #expect(c.merges.isEmpty)
        #expect(t.report.mergesCollapsed == 1)
    }

    @Test("a merge whose first parent vanished but whose other parent did not cannot be expressed, and says so instead of guessing")
    func unsupportedTopology() throws {
        let t = ScrubTransform(plan: plan)
        _ = try t.apply(commit(":10", ["project/a.md"]))
        _ = try t.apply(commit(":11", ["README.md"]))
        #expect(throws: ScrubError.firstParentPruned) { _ = try t.apply(commit(":12", from: ":10", merges: [":11"], ["src/c.swift"])) }
    }

    // MARK: against real git

    private struct Built {
        let f: Fixture
        let planBlob: String
        let c1: String
    }

    private func build() throws -> Built {
        let f = try Fixture(name: "scrubme")
        try f.write("project/x.md", "root-only private\n")
        try f.commit("c0: only a companion file")
        try f.run(["tag", "v0"])
        try f.write("README.md", "hello\n")
        try f.write("HANDOFF.md", "session notes\n")
        try f.write("project/plan.md", "the plan nobody should read\n")
        try f.write("src/a.swift", "let a = 1\n")
        let c1 = try f.commit("c1: real and companion together")
        let planBlob = try f.run(["rev-parse", "\(c1):project/plan.md"]).trimmingCharacters(in: .whitespacesAndNewlines)
        try f.write("project/notes.md", "more private\n")
        try f.commit("c2: only companion")
        try f.run(["tag", "light"])
        try f.run(["tag", "-a", "v1", "-m", "release one"])
        try f.write("src/a.swift", "let a = 2\n")
        try f.commit("c3: real")
        try f.run(["checkout", "-q", "-b", "side"])
        try f.write("project/side.md", "side private\n")
        try f.commit("s1: only companion, first on the branch")
        try f.write("side.txt", "side\n")
        try f.commit("s2: real")
        try f.run(["checkout", "-q", "main"])
        try f.write("README.md", "hello again\n")
        try f.commit("c4: real")
        try f.run(["merge", "-q", "--no-ff", "-m", "merge side", "side"])
        return Built(f: f, planBlob: planBlob, c1: c1)
    }

    @Test("history is rewritten: no dropped path in any commit, the dropped blob is gone from the new repository, tags follow")
    func endToEnd() throws {
        let built = try build()
        let f = built.f
        let into = f.parent + "/scrubbed.git"
        let before = try out(f.root, ["for-each-ref"])
        let scrubbed = try Scrubber.scrub(source: f.root, into: into, plan: plan)

        // The dropped content is not anywhere in the new object database.
        let names = try out(into, ["log", "--all", "--name-only", "--format="])
        #expect(!names.contains("project/"))
        #expect(!names.contains("HANDOFF.md"))
        #expect(try git(into, ["cat-file", "-e", built.planBlob]).exitCode != 0)

        // Kept content is byte-identical: the same blob object.
        let kept = try out(into, ["rev-parse", "main:src/a.swift"])
        #expect(kept == (try out(f.root, ["rev-parse", "main:src/a.swift"])))
        #expect(try out(into, ["ls-tree", "-r", "--name-only", "main"]) == "README.md\nside.txt\nsrc/a.swift")

        // 8 commits, 3 became empty (c0, c2, s1).
        #expect(try out(f.root, ["rev-list", "--all", "--count"]) == "8")
        #expect(try out(into, ["rev-list", "--all", "--count"]) == "5")
        #expect(scrubbed.report.commitsPruned == 3)

        // The merge is still a merge, the side branch still exists, and both tags landed on c1's rewrite.
        #expect(try out(into, ["rev-list", "--parents", "-n", "1", "main"]).split(separator: " ").count == 3)
        #expect(try out(into, ["rev-parse", "--verify", "-q", "side"]).count == 40)
        let c1Rewritten = try out(into, ["log", "--all", "--format=%H %s"]).split(whereSeparator: \.isNewline)
            .first { $0.contains("c1: real and companion together") }.map { String($0.prefix(40)) }
        #expect(try out(into, ["rev-parse", "light"]) == c1Rewritten)
        #expect(try out(into, ["rev-parse", "v1^{commit}"]) == c1Rewritten)
        // The tag on the pruned root pointed at nothing once it was gone, and is dropped, not left dangling.
        #expect(try git(into, ["rev-parse", "--verify", "-q", "v0"]).exitCode != 0)
        #expect(scrubbed.report.refsDropped == 1)

        // The source was not written to.
        #expect(try out(f.root, ["for-each-ref"]) == before)
    }

    @Test("an empty plan through Scrubber is still the identity")
    func emptyPlanIsIdentity() throws {
        let built = try build()
        let into = built.f.parent + "/same.git"
        _ = try Scrubber.scrub(source: built.f.root, into: into, plan: ScrubPlan())
        #expect(try out(into, ["for-each-ref"]) == (try out(built.f.root, ["for-each-ref"])))
    }
}
