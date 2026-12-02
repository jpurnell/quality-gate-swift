import Foundation
import Testing
import QualityGateCore
import ProcessKernel
@testable import DisclosureAuditor

@Suite("disclosure scrub: replacing mapped terms, and only those")
struct ScrubReplaceTests {

    private let fleet = ScrubReplacement(ordinal: 1, term: "FleetWatch", text: "a device-monitoring app")

    private func replace(_ input: String, _ rules: [ScrubReplacement]) -> (text: String, replaced: [Int: Int], left: [Int: Int]) {
        let outcome = TermReplacer(rules: rules).apply(to: Array(input.utf8))
        return (String(decoding: outcome.bytes, as: UTF8.self), outcome.replaced, outcome.neighboursLeft)
    }

    // MARK: exactness (TheBlocklist §4.5)

    @Test("the mapped term is replaced where it stands alone, including before punctuation")
    func replacesAlone() {
        let r = replace("FleetWatch is a thing. See FleetWatch, and (FleetWatch).", [fleet])
        #expect(r.text == "a device-monitoring app is a thing. See a device-monitoring app, and (a device-monitoring app).")
        #expect(r.replaced == [1: 3])
        #expect(r.left.isEmpty)
    }

    @Test("a neighbour that merely contains the term is reported and left: FleetWatchKit, FleetWatch_x, xFleetWatch, FleetWatch-based")
    func leavesNeighbours() {
        let input = "FleetWatchKit FleetWatch_x xFleetWatch FleetWatch-based FleetWatch2 éFleetWatch"
        let r = replace(input, [fleet])
        #expect(r.text == input)
        #expect(r.replaced.isEmpty)
        #expect(r.left == [1: 6])
    }

    @Test("only the exact case that was mapped: fleetwatch and FLEETWATCH are left for the scan to keep reporting")
    func exactCase() {
        let r = replace("fleetwatch FLEETWATCH FleetWatch", [fleet])
        #expect(r.text == "fleetwatch FLEETWATCH a device-monitoring app")
    }

    @Test("the longer of two mapped terms wins, in one pass: Acme and AcmeCloud")
    func longestWins() {
        let rules = [ScrubReplacement(ordinal: 1, term: "Acme", text: "a vendor"), ScrubReplacement(ordinal: 2, term: "AcmeCloud", text: "a cloud")]
        let r = replace("AcmeCloud and Acme", rules)
        #expect(r.text == "a cloud and a vendor")
        #expect(r.replaced == [1: 1, 2: 1])
    }

    @Test("replacement text is never scanned again: a description that contains another mapped term stays as written")
    func noChaining() {
        let rules = [ScrubReplacement(ordinal: 1, term: "Alpha", text: "the Beta service"), ScrubReplacement(ordinal: 2, term: "Beta", text: "REPLACED")]
        #expect(replace("Alpha", rules).text == "the Beta service")
    }

    @Test("bytes that are not text are not disturbed: a non-ASCII neighbour and arbitrary bytes round-trip")
    func bytesSurvive() {
        let outcome = TermReplacer(rules: [fleet]).apply(to: [0xFF, 0x00, 0x46, 0x6C, 0x80])
        #expect(outcome.bytes == [0xFF, 0x00, 0x46, 0x6C, 0x80])
    }

    // MARK: the transform

    @Test("blobs, commit messages and tag messages are rewritten, and counted by ordinal, never by term")
    func transform() throws {
        let t = ScrubTransform(plan: ScrubPlan(replacements: [fleet]))
        guard case .blob(let blob) = try t.apply(.blob(FastExportBlob(mark: ":1", originalID: nil, data: Array("# FleetWatch\n".utf8)))).first else {
            Issue.record("expected a blob"); return
        }
        #expect(String(decoding: blob.data, as: UTF8.self) == "# a device-monitoring app\n")
        let commit = FastExportCommit(ref: "refs/heads/main", mark: ":2", committer: Array("A <a@b.c> 1 +0000".utf8), message: Array("add FleetWatch\n".utf8))
        guard case .commit(let c) = try t.apply(.commit(commit)).first else { Issue.record("expected a commit"); return }
        #expect(String(decoding: c.message, as: UTF8.self) == "add a device-monitoring app\n")
        #expect(t.report.replacements == [1: 2])
    }

    @Test("a binary blob is never rewritten, a blob over the cap is passed through, and both are counted so nothing is called clean")
    func skipsBinaryAndLarge() throws {
        let t = ScrubTransform(plan: ScrubPlan(replacements: [fleet], maximumBlobBytes: 16))
        let binary: [UInt8] = [0x00] + Array("FleetWatch".utf8)
        let large = Array("FleetWatch FleetWatch FleetWatch".utf8)
        for data in [binary, large] {
            guard case .blob(let out) = try t.apply(.blob(FastExportBlob(mark: ":1", originalID: nil, data: data))).first else {
                Issue.record("expected a blob"); return
            }
            #expect(out.data == data)
        }
        #expect(t.report.blobsSkippedBinary == 1)
        #expect(t.report.blobsSkippedLarge == 1)
        #expect(t.report.replacements.isEmpty)
    }

    @Test("only terms that have a description are mapped; the rest are reported by the scan and left")
    func onlyDescribedTerms() {
        let terms = TermsFile.parse("# owner terms\nFleetWatch = a device-monitoring app\nSecretClient\nAcme = a vendor\n")
        let rules = ScrubReplacement.mapped(in: terms)
        #expect(rules.map(\.ordinal) == [1, 3])
        #expect(rules.map { String(decoding: $0.term, as: UTF8.self) } == ["FleetWatch", "Acme"])
    }

    // MARK: against real git

    @Test("a mapped name is replaced in history; its neighbour and an unmapped name stay, and the scan still reports them")
    func endToEnd() throws {
        let f = try Fixture(name: "names")
        try f.write("README.md", "FleetWatch watches fleets.\n")
        try f.write("docs/guide.md", "Install FleetWatch first. FleetWatch again.\n")
        try f.write("Sources/Kit.swift", "// FleetWatchKit is a different thing\nlet client = \"SecretClient\"\n")
        try f.commit("add FleetWatch and SecretClient")
        try f.write("README.md", "FleetWatch watches fleets, better.\n")
        try f.commit("improve FleetWatch docs")

        let terms = TermsFile.parse("FleetWatch = a device-monitoring app\nSecretClient\n")
        let plan = ScrubPlan(replacements: ScrubReplacement.mapped(in: terms))
        let into = f.parent + "/named.git"
        let result = try Scrubber.scrub(source: f.root, into: into, plan: plan)

        func show(_ path: String) throws -> String {
            try ProcessRunner.run("/usr/bin/git", arguments: ["-C", into, "show", path], environment: Subprocess.scrubbedEnvironment(), timeout: 60).stdout
        }
        #expect(try show("main:README.md") == "a device-monitoring app watches fleets, better.\n")
        #expect(try show("main:docs/guide.md") == "Install a device-monitoring app first. a device-monitoring app again.\n")
        #expect(try show("main:Sources/Kit.swift") == "// FleetWatchKit is a different thing\nlet client = \"SecretClient\"\n")
        let messages = try ProcessRunner.run(
            "/usr/bin/git", arguments: ["-C", into, "log", "--format=%s"], environment: Subprocess.scrubbedEnvironment(), timeout: 60).stdout
        #expect(messages == "improve a device-monitoring app docs\nadd a device-monitoring app and SecretClient\n")
        // README twice (one blob each version), guide twice, two messages: 6.
        #expect(result.report.replacements == [1: 6])
        #expect(result.report.neighboursLeft == [1: 1])

        // The scan on the result still reports what was not mapped. (A bare repository has no working tree, so the history
        // scan is the one that speaks; it counts commits.)
        var environment: [String: String] = [:]
        environment["QG_DISCLOSURE_TERMS"] = try f.termsFile(["FleetWatch", "SecretClient"])
        func scan(_ root: String) -> FlipReadinessAnalyzer.Analysis {
            FlipReadinessAnalyzer.analyze(
                repository: GitRepository(root: root), configuration: .default, machine: FakeMachine.owner, environment: environment, home: f.home)
        }
        #expect(scan(f.root).readiness.history[.term] == 2)   // before: both commits carry a name
        let after = scan(into)
        #expect(after.readiness.history[.term] == 1)          // after: only the commit holding FleetWatchKit and SecretClient
        #expect(after.readiness.verdict == .notFlippable)
    }
}
