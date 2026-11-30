import Foundation
import Testing
import QualityGateCore
@testable import DisclosureAuditor

@Suite("disclosure: flip readiness")
struct FlipReadinessTests {

    private func analyze(_ f: Fixture, machine: FakeMachine = .owner, terms: [String]? = ["Zephyrcorp"],
                         configuration: DisclosureConfig = .default) throws -> FlipReadinessAnalyzer.Analysis {
        var environment: [String: String] = [:]
        if let terms { environment["QG_DISCLOSURE_TERMS"] = try f.termsFile(terms) }
        return FlipReadinessAnalyzer.analyze(
            repository: GitRepository(root: f.root), configuration: configuration, machine: machine,
            environment: environment, home: f.home)
    }

    @Test("a clean repository whose every source answered is flippable")
    func clean() throws {
        let f = try Fixture()
        try f.write("Sources/A.swift", "let a = 1\n")
        try f.commit("add a")
        let a = try analyze(f)
        #expect(a.readiness.verdict == .flippable)
        #expect(a.readiness.exitCode == 0)
        #expect(a.readiness.commitsScanned == 1)
    }

    @Test("the same clean repository is UNKNOWN, not flippable, when no terms source resolved")
    func noTermsIsUnknown() throws {
        let f = try Fixture()
        try f.write("Sources/A.swift", "let a = 1\n")
        try f.commit("add a")
        let a = try analyze(f, terms: nil)
        #expect(a.readiness.verdict == .unknown)
        #expect(a.readiness.exitCode == 2)
        #expect(a.readiness.sourcesAbsent["terms"]?.contains("no terms source resolved") == true)
    }

    @Test("and UNKNOWN when the machine could consult nothing, which is what CI sees")
    func blindIsUnknown() throws {
        let f = try Fixture()
        try f.write("Sources/A.swift", "let a = 1\n")
        try f.commit("add a")
        let a = try analyze(f, machine: .blind)
        #expect(a.readiness.verdict == .unknown)
        #expect(a.readiness.sourcesAbsent["derived"] == "no derived source could be consulted")
    }

    @Test("a finding makes it not flippable even when a source is missing: what was found is found")
    func findingBeatsUnknown() throws {
        let f = try Fixture()
        // Justification: this fixture needs a literal private-range address to prove the disclosure rules detect it.
        try f.write("Sources/A.swift", "let host = \"10.0.1.50\"\n")
        try f.commit("add a")
        let a = try analyze(f, machine: .blind, terms: nil)
        #expect(a.readiness.verdict == .notFlippable)
        #expect(a.readiness.exitCode == 1)
    }

    @Test("history: a term, a project/ file and a trailer that exist only in an old commit are found, and the tree scan misses them")
    func historyOnly() throws {
        let f = try Fixture()
        try f.write("Sources/A.swift", "let a = 1\n")
        let first = try f.commit("add a")
        try f.write("Sources/B.swift", "// built for Zephyrcorp\n")
        try f.write("project/plan.md", "the plan\n")
        let introducing = try f.commit("add b\n\nClaude-Session: https://example.org/s/1")
        try f.remove("project")
        try f.write("Sources/B.swift", "// built for a client\n")
        try f.commit("tidy")

        let a = try analyze(f)
        #expect(a.treeFindings.isEmpty)
        #expect(a.readiness.tree.isEmpty)
        #expect(a.readiness.verdict == .notFlippable)
        #expect(a.readiness.history[.term] >= 1)
        #expect(a.readiness.history[.companionContent] == 1)
        #expect(a.readiness.history[.trailer] == 1)
        let expected = String(introducing.prefix(12))
        #expect(a.readiness.firstIntroduced["term"] == expected)
        #expect(a.readiness.firstIntroduced["companion-content"] == expected)
        #expect(a.readiness.firstIntroduced["trailer"] == expected)
        #expect(a.readiness.firstIntroduced["term"] != String(first.prefix(12)))
    }

    @Test("tree findings carry class, path and line, and a term finding carries its ordinal, never the term")
    func treeFindings() throws {
        let f = try Fixture()
        // Justification: this fixture needs a literal private-range address to prove the disclosure rules detect it.
        try f.write("Sources/A.swift", "let ok = 1\nlet who = \"/Users/testowner/x\"\n// for Zephyrcorp\nlet host = \"10.0.1.50\"\nssh nas" + ".local\n")
        try f.commit("add a")
        let a = try analyze(f)
        let byClass = Dictionary(grouping: a.treeFindings, by: \.disclosureClass)
        #expect(byClass[.derived]?.first?.line == 2)
        #expect(byClass[.derived]?.first?.derivedSource == "account")
        #expect(byClass[.term]?.first?.line == 3)
        #expect(byClass[.term]?.first?.termOrdinal == 1)
        #expect(byClass[.privateAddress]?.first?.line == 4)
        #expect(byClass[.localHostname]?.first?.line == 5)
        #expect(byClass.values.allSatisfy { $0.allSatisfy { $0.path == "Sources/A.swift" } })
    }

    @Test("companion content is reported per file and its contents are not scanned")
    func companionNotScanned() throws {
        let f = try Fixture()
        // Justification: this fixture needs a literal private-range address to prove the disclosure rules detect it.
        try f.write("project/plan.md", "host 10.0.1.50 and Zephyrcorp and testowner\n")
        try f.write("HANDOFF.md", "more\n")
        try f.commit("plan")
        let a = try analyze(f)
        #expect(a.readiness.tree[.companionContent] == 2)
        #expect(a.readiness.tree.total == 2)
    }

    @Test("an allow entry removes a fixture from the scan, in the tree and in history")
    func allowed() throws {
        let f = try Fixture()
        // Justification: this fixture needs a literal private-range address to prove the disclosure rules detect it.
        try f.write("Tests/PathFixture.swift", "let p = \"10.0.1.50\"\n")
        try f.commit("fixture")
        let config = try DisclosureConfig(allow: [.init(path: "Tests/PathFixture.swift", reason: "synthetic address under test")])
        let a = try analyze(f, configuration: config)
        #expect(a.readiness.verdict == .flippable)
    }

    @Test("a committer address that is not a no-reply address is a finding in history")
    func committer() throws {
        let f = try Fixture()
        try f.write("a.txt", "x\n")
        try f.commit("one", email: "someone@example.org")
        let a = try analyze(f)
        #expect(a.readiness.history[.committer] == 1)
        #expect(a.readiness.verdict == .notFlippable)
    }

    @Test("a shallow clone is never counted clean")
    func shallow() throws {
        let origin = try Fixture(name: "origin")
        try origin.write("a.txt", "1\n")
        try origin.commit("one")
        try origin.write("a.txt", "2\n")
        try origin.commit("two")
        let clonePath = origin.parent + "/clone"
        _ = try origin.run(["clone", "-q", "--depth", "1", "file://" + origin.root, clonePath])
        let a = FlipReadinessAnalyzer.analyze(
            repository: GitRepository(root: clonePath), configuration: .default, machine: FakeMachine.owner,
            environment: [:], home: origin.home)
        #expect(a.readiness.verdict == .unknown)
        #expect(a.unassessable?.contains("shallow") == true)
        #expect(FleetSurvey.tier(for: a) == .unassessed)
    }

    @Test("nothing in any output contains a planted value: text, JSON, diagnostics")
    func nothingLeaks() async throws {
        let f = try Fixture()
        // Justification: this fixture needs a literal private-range address to prove the disclosure rules detect it.
        try f.write("Sources/A.swift", "// built for Zephyrcorp by testowner on build-box at 10.0.1.50 nas" + ".local\n")
        try f.commit("add a\n\nClaude-Session: https://example.org/PLANTEDSESSION")
        let a = try analyze(f)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let json = String(decoding: try encoder.encode(a.readiness), as: UTF8.self)
        let findingsJSON = String(decoding: try encoder.encode(a.treeFindings), as: UTF8.self)
        let text = FlipReadinessAnalyzer.render(a, repository: "fixture", seconds: 0.1)

        let config = try DisclosureConfig(enforcement: .enforce)
        let checker = DisclosureChecker(machine: FakeMachine.owner, environment: ["QG_DISCLOSURE_TERMS": f.parent + "/terms.txt"])
        var configuration = Configuration()
        configuration.projectRoot = URL(fileURLWithPath: f.root)
        configuration.disclosure = config
        let result = try await checker.check(configuration: configuration)
        let diagnostics = result.diagnostics.map { "\($0.message) \($0.suggestedFix ?? "") \($0.filePath ?? "")" }.joined(separator: "\n")
        let sarifish = String(decoding: try encoder.encode(result), as: UTF8.self)

        for output in [json, findingsJSON, text, diagnostics, sarifish] {
            // Justification: this fixture needs a literal private-range address to prove the disclosure rules detect it.
            for planted in ["Zephyrcorp", "zephyrcorp", "testowner", "build-box", "10.0.1.50", "nas" + ".local", "PLANTEDSESSION"] {
                #expect(!output.contains(planted), "output leaked \(planted)")
            }
        }
        #expect(result.status == .failed)
        #expect(result.diagnostics.contains { $0.ruleId == "disclosure.term" })
    }

    @Test("the JSON for counts is an object keyed by class, not an array of pairs")
    func countsEncoding() throws {
        var counts = ClassCounts()
        counts.add(.trailer, 3)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        #expect(String(decoding: try encoder.encode(counts), as: UTF8.self) == "{\"trailer\":3}")
        #expect(try JSONDecoder().decode(ClassCounts.self, from: Data("{\"trailer\":3}".utf8)) == counts)
    }
}
