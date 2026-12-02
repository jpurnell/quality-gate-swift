import Foundation
import Testing
import ProcessKernel
@testable import DisclosureAuditor

@Suite("disclosure scrub: the verifier and the dry run")
struct ScrubVerifierTests {

    private func fixture() throws -> Fixture {
        let f = try Fixture(name: "verify")
        try f.write("project/x.md", "private\n")
        try f.commit("c0: only companion")
        try f.write("README.md", "FleetWatch is here\n")
        try f.write("HANDOFF.md", "notes\n")
        try f.write("src/a.swift", "let a = 1\n")
        try f.write("blob.bin", "")
        try Data([0x00, 0x01, 0x46, 0x6C]).write(to: URL(fileURLWithPath: f.root + "/blob.bin"))
        try f.commit("c1: add FleetWatch\n\nClaude-Session: https://example.org/s", email: "me@private.example")
        try f.run(["tag", "-a", "v1", "-m", "one"])
        try f.write("src/a.swift", "let a = 2\n")
        try f.commit("c2: real")
        return f
    }

    private let plan = ScrubPlan(
        dropPaths: ["HANDOFF.md"], dropDirectories: ["project"], stripTrailers: ["Claude-Session"],
        fallbackIdentity: ScrubIdentity(name: "Owner", email: "owner@users.noreply.github.com"),
        replacements: [ScrubReplacement(ordinal: 1, term: "FleetWatch", text: "a device-monitoring app")])

    @Test("a correct scrub verifies on every check")
    func correctScrubVerifies() throws {
        let f = try fixture()
        let into = f.parent + "/ok.git"
        let result = try Scrubber.scrub(source: f.root, into: into, plan: plan)
        let verification = ScrubVerifier.verify(source: f.root, destination: into, plan: plan, report: result.report)
        #expect(verification.checks.map(\.name) == ["refs", "commits", "trees", "dropped paths"])
        #expect(verification.passed, "\(verification.checks)")
    }

    @Test("the verifier can fail: a result checked against a stricter plan than the one applied is rejected")
    func detectsAMissedDrop() throws {
        let f = try fixture()
        let into = f.parent + "/loose.git"
        let applied = ScrubPlan(dropDirectories: ["project"])   // forgot HANDOFF.md
        let result = try Scrubber.scrub(source: f.root, into: into, plan: applied)
        let verification = ScrubVerifier.verify(source: f.root, destination: into, plan: plan, report: result.report)
        #expect(!verification.passed)
        #expect(verification.checks.first { $0.name == "trees" }?.passed == false)
        #expect(verification.checks.first { $0.name == "dropped paths" }?.passed == false)
    }

    @Test("the verifier can fail: a replacement that was not applied is a tree mismatch, and an untrue report is caught")
    func detectsAMissedReplacementAndALyingReport() throws {
        let f = try fixture()
        let into = f.parent + "/noreplace.git"
        let applied = ScrubPlan(dropPaths: ["HANDOFF.md"], dropDirectories: ["project"])
        let result = try Scrubber.scrub(source: f.root, into: into, plan: applied)
        let verification = ScrubVerifier.verify(source: f.root, destination: into, plan: plan, report: result.report)
        #expect(verification.checks.first { $0.name == "trees" }?.passed == false)

        var lying = result.report
        lying.commitsPruned += 1
        let again = ScrubVerifier.verify(source: f.root, destination: into, plan: applied, report: lying)
        #expect(again.checks.first { $0.name == "commits" }?.passed == false)
    }

    @Test("details are counts: no path and no term appears in any check")
    func detailsAreCounts() throws {
        let f = try fixture()
        let into = f.parent + "/counts.git"
        let result = try Scrubber.scrub(source: f.root, into: into, plan: plan)
        let text = ScrubVerifier.verify(source: f.root, destination: into, plan: plan, report: result.report).checks.map(\.detail).joined(separator: "\n")
        for planted in ["FleetWatch", "HANDOFF", "project", "README", "a.swift"] { #expect(!text.contains(planted)) }
    }

    @Test("a dry run creates nothing, leaves the source alone, and reports the same counts as the real run")
    func dryRunMatchesRealRun() throws {
        let f = try fixture()
        let refsBefore = try f.run(["for-each-ref"])
        let dry = try Scrubber.dryRun(source: f.root, plan: plan)
        #expect(try f.run(["for-each-ref"]) == refsBefore)
        let listing = try FileManager.default.contentsOfDirectory(atPath: f.parent).sorted()
        #expect(listing == ["home", "verify"])

        let real = try Scrubber.scrub(source: f.root, into: f.parent + "/real.git", plan: plan)
        #expect(dry.report == real.report)
        #expect(dry.summary == real.summary)
        #expect(real.report.commitsPruned == 1)
        #expect(real.report.replacements == [1: 2])
        #expect(real.report.trailersStripped == 1)
    }
}

@Suite("disclosure scrub: a result with a working tree")
struct ScrubWorkingTreeTests {

    @Test("the result is an ordinary repository with the source's branch checked out, minus what was dropped")
    func workingTree() throws {
        let f = try Fixture(name: "wt")
        try f.write("README.md", "hello\n")
        try f.write("HANDOFF.md", "notes\n")
        try f.write("project/x.md", "private\n")
        try f.commit("add things")
        let into = f.parent + "/wt-result"
        let plan = ScrubPlan.companion
        let result = try Scrubber.scrub(source: f.root, into: into, plan: plan, workingTree: true)
        let files = try FileManager.default.contentsOfDirectory(atPath: into).filter { $0 != ".git" }.sorted()
        #expect(files == ["README.md"])
        #expect(ScrubVerifier.verify(source: f.root, destination: into + "/.git", plan: plan, report: result.report).passed)
        // and the tree scan now has something to read
        #expect(GitRepository(root: into).trackedFiles() == ["README.md"])
    }
}
