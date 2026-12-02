import Foundation
import Testing
import ProcessKernel
@testable import DisclosureAuditor

@Suite("disclosure scrub: extracting what was dropped into the companion, with its history")
struct ScrubExtractTests {

    private let plan = ScrubPlan.companion

    private func out(_ root: String, _ arguments: [String]) throws -> String {
        try ProcessRunner.run("/usr/bin/git", arguments: ["-C", root] + arguments, environment: Subprocess.scrubbedEnvironment(), timeout: 60)
            .stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func commit(_ mark: String, from: String? = nil, _ paths: [String], message: String = "m\n", author: String = "A <a@private.example> 1 +0000") -> FastExportEvent {
        .commit(FastExportCommit(
            ref: "refs/heads/main", mark: mark, author: Array(author.utf8), committer: Array(author.utf8), message: Array(message.utf8), from: from,
            changes: paths.map { .modify(mode: "100644", data: ":1", path: Array($0.utf8)) }))
    }

    // MARK: the transform

    @Test("only companion paths are kept, the project/ prefix is removed, and top-level companion files stay where they are")
    func keepsCompanionStripsPrefix() throws {
        let t = ScrubTransform(plan: plan, extractingWithPrefix: "project/")
        let result = try t.apply(commit(":10", ["README.md", "project/plans/a.md", "HANDOFF.md", "src/b.swift"]))
        guard case .commit(let c) = result.first else { Issue.record("expected a commit"); return }
        #expect(c.changes.map { String(decoding: $0.pathBytes, as: UTF8.self) } == ["plans/a.md", "HANDOFF.md"])
    }

    @Test("a commit that touched nothing of the companion is pruned, and the companion's history stays connected")
    func prunesCodeOnlyCommits() throws {
        let t = ScrubTransform(plan: plan, extractingWithPrefix: "project/")
        _ = try t.apply(commit(":10", ["project/a.md"]))
        #expect(try t.apply(commit(":11", from: ":10", ["src/a.swift"])) == [.reset(FastExportReset(ref: "refs/heads/main", from: ":10"))])
        guard case .commit(let c) = try t.apply(commit(":12", from: ":11", ["project/b.md"])).first else { Issue.record("expected a commit"); return }
        #expect(c.from == ":10")
        #expect(t.report.commitsPruned == 1)
    }

    @Test("the companion is private, so its messages, trailers and identities are kept exactly as they were")
    func keepsMessagesAndIdentities() throws {
        let messageText = "notes\n\nClaude-Session: https://example.org/s\n"
        let t = ScrubTransform(plan: plan, extractingWithPrefix: "project/")
        guard case .commit(let c) = try t.apply(commit(":10", ["project/a.md"], message: messageText)).first else { Issue.record("expected a commit"); return }
        #expect(String(decoding: c.message, as: UTF8.self) == messageText)
        guard let author = c.author else { Issue.record("the author was lost"); return }
        #expect(String(decoding: author, as: UTF8.self) == "A <a@private.example> 1 +0000")
        #expect(t.report.trailersStripped == 0)
        #expect(t.report.identitiesRewritten == 0)
    }

    // MARK: against real git

    private func build() throws -> Fixture {
        let f = try Fixture(name: "both")
        try f.write("project/x.md", "root-only private\n")
        try f.commit("c0: only companion", email: "me@private.example")
        try f.write("README.md", "hello\n")
        try f.write("HANDOFF.md", "session notes\n")
        try f.write("project/plan.md", "the plan\n")
        try f.write("src/a.swift", "let a = 1\n")
        try f.commit("c1: both\n\nClaude-Session: https://example.org/s", email: "me@private.example")
        try f.write("project/notes.md", "more\n")
        try f.commit("c2: only companion")
        try f.write("src/a.swift", "let a = 2\n")
        try f.commit("c3: only code")
        return f
    }

    @Test("the companion gets the dropped files with their history, and none of the code")
    func extractsWithHistory() throws {
        let f = try build()
        let into = f.parent + "/companion"
        let result = try Scrubber.extract(source: f.root, into: into, plan: plan, stripPrefix: "project/", workingTree: true)

        #expect(try out(into, ["rev-list", "--count", "main"]) == "3")   // c0, c1, c2; c3 touched only code
        #expect(result.report.commitsPruned == 1)
        #expect(try out(into, ["ls-tree", "-r", "--name-only", "main"]) == "HANDOFF.md\nnotes.md\nplan.md\nx.md")
        #expect(try out(into, ["log", "--format=%s"]) == "c2: only companion\nc1: both\nc0: only companion")
        // History is real: the first version of the plan is readable at the commit that added it.
        let c1 = try out(into, ["log", "--format=%H", "--grep=c1: both"])
        #expect(try out(into, ["show", "\(c1):plan.md"]) == "the plan")
        // The companion keeps the original messages and addresses: it is private.
        #expect(try out(into, ["log", "--format=%B"]).contains("Claude-Session"))
        // None of the code reached it, not even as an unreachable object.
        let code = try out(f.root, ["rev-parse", "main:src/a.swift"])
        #expect(try ProcessRunner.run("/usr/bin/git", arguments: ["-C", into, "cat-file", "-e", code], environment: Subprocess.scrubbedEnvironment(), timeout: 60).exitCode == 1)
    }

    @Test("what stays and what moves partition the repository: every path is in exactly one of the two results")
    func partition() throws {
        let f = try build()
        let kept = f.parent + "/public"
        let moved = f.parent + "/companion"
        _ = try Scrubber.scrub(source: f.root, into: kept, plan: plan)
        _ = try Scrubber.extract(source: f.root, into: moved, plan: plan, stripPrefix: "project/")
        let original = try out(f.root, ["ls-tree", "-r", "--name-only", "main"]).split(whereSeparator: \.isNewline).map(String.init)
        let keptPaths = try out(kept, ["ls-tree", "-r", "--name-only", "main"]).split(whereSeparator: \.isNewline).map(String.init)
        let movedPaths = try out(moved, ["ls-tree", "-r", "--name-only", "main"]).split(whereSeparator: \.isNewline).map(String.init)
        let restored = movedPaths.map { $0 == "HANDOFF.md" ? $0 : "project/" + $0 }
        #expect(Set(keptPaths).isDisjoint(with: Set(restored)))
        #expect(Set(keptPaths).union(restored) == Set(original))
    }

    @Test("the extraction is verified by recomputation, and the verifier can fail")
    func verifies() throws {
        let f = try build()
        let into = f.parent + "/companion"
        let result = try Scrubber.extract(source: f.root, into: into, plan: plan, stripPrefix: "project/")
        let good = ScrubVerifier.verifyExtraction(source: f.root, destination: into, plan: plan, stripPrefix: "project/", report: result.report)
        #expect(good.passed, "\(good.checks)")
        #expect(good.checks.map(\.name) == ["refs", "commits", "trees", "only companion paths"])
        let wrong = ScrubVerifier.verifyExtraction(source: f.root, destination: into, plan: plan, stripPrefix: "other/", report: result.report)
        #expect(!wrong.passed)
    }

    @Test("a dry run of the extraction writes nothing and reports the real counts")
    func dryRun() throws {
        let f = try build()
        let dry = try Scrubber.extractDryRun(source: f.root, plan: plan, stripPrefix: "project/")
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.parent).sorted() == ["both", "home"])
        let real = try Scrubber.extract(source: f.root, into: f.parent + "/companion", plan: plan, stripPrefix: "project/")
        #expect(dry.report == real.report)
        #expect(dry.summary == real.summary)
    }
}
