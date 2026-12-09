import Foundation
import Testing
import QualityGateCore
@testable import DisclosureAuditor

@Suite("disclosure: a justified address under test")
struct JustifiedAddressTests {

    // The literals are assembled so this file does not itself carry an address the rule would flag.
    private let metadata = ["169", "254", "169", "254"].joined(separator: ".")
    private let lan = ["192", "168", "1", "1"].joined(separator: ".")
    private let reason = "// Justification: the SSRF refusal test must hand the client a link-local address to prove it refuses"

    private let reasonText = "the SSRF refusal test must hand the client a link-local address to prove it refuses"
    private let plain = LineMatcher(derived: .none, terms: nil)

    private func configuration(_ f: Fixture) throws -> Configuration {
        var configuration = Configuration()
        configuration.projectRoot = URL(fileURLWithPath: f.root)
        configuration.disclosure = try DisclosureConfig(enforcement: .enforce)
        return configuration
    }

    private func check(_ f: Fixture) async throws -> CheckResult {
        try await DisclosureChecker(machine: FakeMachine.blind, environment: [:]).check(configuration: configuration(f))
    }

    private func source(_ lines: [String]) -> String { lines.joined(separator: "\n") + "\n" }

    // MARK: the grammar

    @Test("the grammar is the other auditors': a // comment carrying `Justification:` and a reason")
    func grammar() {
        #expect(StructuralRules.justification(above: reason, path: "Tests/T.swift") == reasonText)
        #expect(StructuralRules.justification(above: "    " + reason, path: "Tests/T.swift") == reasonText)
        #expect(StructuralRules.justification(above: "// Justification:", path: "Tests/T.swift") == nil)
        #expect(StructuralRules.justification(above: "// Justification:    ", path: "Tests/T.swift") == nil)
        #expect(StructuralRules.justification(above: "// Justification: - ", path: "Tests/T.swift") == nil)
        #expect(StructuralRules.justification(above: "// no marker here at all", path: "Tests/T.swift") == nil)
        #expect(StructuralRules.justification(above: "let s = 1 // Justification: trailing, not above", path: "Tests/T.swift") == nil)
        #expect(StructuralRules.justification(above: nil, path: "Tests/T.swift") == nil)
        #expect(StructuralRules.justification(above: "// Justification: x", path: "Tests/T.swift") == nil)
        #expect(StructuralRules.justification(above: "// Justification: required", path: "Tests/T.swift") == nil)
        #expect(StructuralRules.justification(above: "// Justification: too few words here", path: "Tests/T.swift") == nil)
    }

    @Test("only a file where a // comment can sit on the preceding line is eligible")
    func eligibleFiles() {
        for path in ["a.swift", "Tests/T.swift", "x.c", "x.h", "x.cpp", "x.m", "x.js", "x.ts", "x.go", "x.rs", "x.java", "x.kt"] {
            #expect(StructuralRules.supportsJustification(path: path), "\(path)")
        }
        for path in ["README.md", "config.yml", "data.json", "notes.txt", "Package.resolved", "Makefile", "x.sh"] {
            #expect(!StructuralRules.supportsJustification(path: path), "\(path)")
        }
    }

    // MARK: the tree scan

    @Test("tree: a justified address passes, and is reported with its reason, not dropped")
    func treeJustified() async throws {
        let f = try Fixture()
        try f.write("Tests/RefuseTests.swift", source([reason, "let target = \"\(metadata)\""]))
        try f.commit("add")
        let result = try await check(f)
        #expect(result.status == .passed)
        #expect(!result.diagnostics.contains { $0.ruleId == "disclosure.private-address" })
        let note = try #require(result.diagnostics.first { $0.ruleId == "disclosure.justified" })
        #expect(note.severity == .note)
        #expect(note.filePath == "Tests/RefuseTests.swift")
        #expect(note.lineNumber == 2)
        #expect(note.message.contains("SSRF refusal test"))
        #expect(!note.message.contains(metadata))
        let coverage = try #require(result.diagnostics.first { $0.ruleId == "disclosure.coverage" }?.message)
        #expect(coverage.contains("1 private-address finding justified"))
    }

    @Test("tree: the same line without the justification is still a finding")
    func treeUnjustified() async throws {
        let f = try Fixture()
        try f.write("Tests/RefuseTests.swift", source(["// a plain comment", "let target = \"\(metadata)\""]))
        try f.commit("add")
        let result = try await check(f)
        #expect(result.status == .failed)
        #expect(result.diagnostics.contains { $0.ruleId == "disclosure.private-address" && $0.lineNumber == 2 })
        #expect(!result.diagnostics.contains { $0.ruleId == "disclosure.justified" })
    }

    @Test("tree: a marker with no reason does not excuse")
    func treeEmptyReason() async throws {
        let f = try Fixture()
        try f.write("Tests/RefuseTests.swift", source(["// Justification:", "let target = \"\(metadata)\""]))
        try f.commit("add")
        let result = try await check(f)
        #expect(result.status == .failed)
        #expect(result.diagnostics.contains { $0.ruleId == "disclosure.private-address" })
    }

    @Test("tree: a justification covers the next line only")
    func treeOnlyNextLine() async throws {
        let f = try Fixture()
        try f.write("Tests/RefuseTests.swift", source([
            reason, "let first = \"\(metadata)\"", "let second = \"\(lan)\"",
        ]))
        try f.commit("add")
        let result = try await check(f)
        #expect(result.status == .failed)
        let flagged = result.diagnostics.filter { $0.ruleId == "disclosure.private-address" }.map(\.lineNumber)
        #expect(flagged == [3])
        #expect(result.diagnostics.filter { $0.ruleId == "disclosure.justified" }.count == 1)
    }

    @Test("tree: a blank line between the comment and the address breaks the justification")
    func treeBlankLine() async throws {
        let f = try Fixture()
        try f.write("Tests/RefuseTests.swift", source([reason, "", "let target = \"\(metadata)\""]))
        try f.commit("add")
        #expect(try await check(f).status == .failed)
    }

    @Test("tree: a justification does not excuse another rule class on the same line")
    func treeOtherClass() async throws {
        let f = try Fixture()
        try f.write("Tests/RefuseTests.swift", source([reason, "let target = \"\(metadata) gateway" + ".local\""]))
        try f.commit("add")
        let result = try await check(f)
        #expect(result.status == .failed)
        #expect(!result.diagnostics.contains { $0.ruleId == "disclosure.private-address" })
        #expect(result.diagnostics.contains { $0.ruleId == "disclosure." + "local-hostname" && $0.lineNumber == 2 })
    }

    @Test("tree: a justification does not excuse a term")
    func treeTerm() throws {
        let terms = TermsFile.parse("Zephyrcorp")
        let matcher = LineMatcher(derived: .none, terms: terms)
        let classified = matcher.classify("let a = \"\(metadata) zephyrcorp\"", path: "Tests/T.swift", previous: reason)
        #expect(classified.hits.map(\.disclosureClass) == [.term])
        #expect(classified.justified == reasonText)
    }

    @Test("tree: a markdown file cannot carry a justification")
    func treeMarkdown() async throws {
        let f = try Fixture()
        try f.write("README.md", source([reason, "refuses \(metadata)"]))
        try f.commit("add")
        #expect(try await check(f).status == .failed)
    }

    // MARK: history

    private func analyze(_ f: Fixture) -> FlipReadinessAnalyzer.Analysis {
        FlipReadinessAnalyzer.analyze(
            repository: GitRepository(root: f.root), configuration: .default, machine: FakeMachine.owner,
            environment: ["QG_DISCLOSURE_TERMS": (try? f.termsFile(["Zephyrcorp"])) ?? ""], home: f.home)
    }

    @Test("history: a blob that carries the justification above the literal is justified, and counted")
    func historyJustified() throws {
        let f = try Fixture()
        try f.write("Tests/RefuseTests.swift", source([reason, "let target = \"\(metadata)\""]))
        try f.commit("add")
        let a = analyze(f)
        #expect(a.readiness.verdict == .flippable)
        #expect(a.readiness.history[.privateAddress] == 0)
        #expect(a.readiness.tree[.privateAddress] == 0)
        #expect(a.history?.justifiedAddresses == 1)
        #expect(a.justifiedInTree.count == 1)
        let report = FlipReadinessAnalyzer.render(a, repository: "r", seconds: 0)
        #expect(report.contains("justified"))
        #expect(!report.contains(metadata))
    }

    @Test("history: the justification is judged per commit, so a literal committed bare stays a finding after it is fixed")
    func historyBareThenJustified() throws {
        let f = try Fixture()
        try f.write("Tests/RefuseTests.swift", source(["let target = \"\(metadata)\""]))
        try f.commit("bare")
        try f.write("Tests/RefuseTests.swift", source([reason, "let target = \"\(metadata)\""]))
        try f.commit("justify")
        let a = analyze(f)
        #expect(a.readiness.verdict == .notFlippable)
        #expect(a.readiness.tree[.privateAddress] == 0)
        #expect(a.readiness.history[.privateAddress] == 1)
        #expect(a.history?.justifiedAddresses == 0)   // the literal line was not re-added; only the comment was
    }

    @Test("history: a literal added under a justification that an earlier commit wrote is justified")
    func historyContextJustification() throws {
        let f = try Fixture()
        try f.write("Tests/RefuseTests.swift", source([reason, "let target = 1", "let other = 2"]))
        try f.commit("justification first")
        try f.write("Tests/RefuseTests.swift", source([reason, "let target = \"\(metadata)\"", "let other = 2"]))
        try f.commit("literal later")
        let a = analyze(f)
        #expect(a.readiness.history[.privateAddress] == 0)
        #expect(a.history?.justifiedAddresses == 1)
    }

    @Test("history: an empty reason, a distant comment and a non-source file remain findings")
    func historyUnjustified() throws {
        let f = try Fixture()
        try f.write("Tests/A.swift", source(["// Justification:", "let t = \"\(metadata)\""]))
        try f.commit("empty")
        let a = analyze(f)
        #expect(a.readiness.history[.privateAddress] == 1)
        #expect(a.history?.justifiedAddresses == 0)

        let g = try Fixture()
        try g.write("Tests/B.swift", source([reason, "let x = 1", "let t = \"\(metadata)\""]))
        try g.commit("distant")
        #expect(analyze(g).readiness.history[.privateAddress] == 1)

        let h = try Fixture()
        try h.write("notes.txt", source([reason, "\(metadata)"]))
        try h.commit("text")
        #expect(analyze(h).readiness.history[.privateAddress] == 1)
    }

    // MARK: the hook

    @Test("staged: a justified address in the commit passes, an unjustified one does not")
    func staged() throws {
        let f = try Fixture()
        try f.write("Tests/A.swift", "let a = 1\n")
        try f.commit("a")
        try f.write("Tests/A.swift", source(["let a = 1", reason, "let t = \"\(metadata)\"", "let u = \"\(lan)\""]))
        try f.run(["add", "Tests/A.swift"])
        let scan = try #require(HookScan.staged(repository: GitRepository(root: f.root), matcher: plain, allowed: []))
        #expect(scan.findings.map(\.line) == [4])
        #expect(scan.justified.count == 1)
    }

    @Test("staged: a justification already committed above a newly staged address counts")
    func stagedContext() throws {
        let f = try Fixture()
        try f.write("Tests/A.swift", source([reason, "let t = 1"]))
        try f.commit("a")
        try f.write("Tests/A.swift", source([reason, "let t = \"\(metadata)\""]))
        try f.run(["add", "Tests/A.swift"])
        let scan = try #require(HookScan.staged(repository: GitRepository(root: f.root), matcher: plain, allowed: []))
        #expect(scan.findings.isEmpty)
        #expect(scan.justified.count == 1)
    }
}
