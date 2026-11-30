import Foundation
import Testing
import QualityGateCore
@testable import DisclosureAuditor

@Suite("disclosure: fleet survey")
struct FleetSurveyTests {

    /// Builds a directory holding one repository per tier, plus a shallow clone.
    private func fleet() throws -> (parent: String, keep: [Fixture]) {
        let a = try Fixture(name: "TierA")
        try a.write("project/plan.md", "plan\n"); try a.commit("plan")        // no remote: history is treated as published
        let c = try Fixture(name: "TierC")
        try c.write("Sources/A.swift", "let a = 1\n"); try c.commit("clean")
        let b = try Fixture(name: "TierB")
        try b.write("Sources/A.swift", "let a = 1\n"); try b.commit("clean")
        // Justification: this fixture needs a literal private-range address to prove the disclosure rules detect it.
        try b.write("Sources/B.swift", "let h = \"10.0.1.50\"\n")               // staged, uncommitted: tree only
        try b.run(["add", "Sources/B.swift"])
        // Everything under one parent so the survey sees them as siblings.
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent("fleet-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        for f in [a, b, c] { try FileManager.default.copyItem(atPath: f.root, toPath: parent + "/" + URL(fileURLWithPath: f.root).lastPathComponent) }
        let origin = try Fixture(name: "origin")
        try origin.write("a", "1\n"); try origin.commit("1"); try origin.write("a", "2\n"); try origin.commit("2")
        _ = try origin.run(["clone", "-q", "--depth", "1", "file://" + origin.root, parent + "/Shallow"])
        return (parent, [a, b, c, origin])
    }

    @Test("each repository lands in its tier; a shallow clone is X and never C")
    func tiers() throws {
        let (parent, keep) = try fleet()
        defer { withExtendedLifetime(keep) {}; try? FileManager.default.removeItem(atPath: parent) }
        let machine = FakeMachine.owner
        let entries = FleetSurvey.survey(
            repositories: FleetSurvey.repositories(under: [parent]), machine: machine,
            environment: ["QG_DISCLOSURE_TERMS": try keep[0].termsFile(["Zephyrcorp"])])
        let tier = Dictionary(uniqueKeysWithValues: entries.map { ($0.repository, $0.tier) })
        #expect(tier["TierA"] == .historyRewrite)
        #expect(tier["TierB"] == .treeEdit)
        #expect(tier["TierC"] == .flippable)
        #expect(tier["Shallow"] == .unassessed)
        #expect(entries.first(where: { $0.repository == "Shallow" })?.reason?.contains("shallow") == true)
        #expect(entries.first?.tier == .historyRewrite)
        #expect(entries.last?.tier == .flippable)
    }

    @Test("a survey writes nothing inside any repository: refs, index and tree are unchanged")
    func readOnly() throws {
        let (parent, keep) = try fleet()
        defer { withExtendedLifetime(keep) {}; try? FileManager.default.removeItem(atPath: parent) }
        let repos = FleetSurvey.repositories(under: [parent])
        func snapshot() -> [String] {
            repos.map { path in
                let g = GitRepository(root: path)
                let refs = g.git(["for-each-ref"]) ?? ""
                let index = (try? FileManager.default.attributesOfItem(atPath: path + "/.git/index")[.modificationDate]) .map { "\($0)" } ?? "-"
                let listing = FileTreeWalker(root: path).map(\.relativePath).filter { !$0.hasPrefix(".git/") && $0 != ".git" }.sorted().joined(separator: ",")
                return refs + index + listing
            }
        }
        let before = snapshot()
        _ = FleetSurvey.survey(repositories: repos, machine: FakeMachine.owner, environment: [:])
        let after = snapshot()
        #expect(after == before)
    }

    @Test("the report names classes, counts and commits and states what could not be assessed")
    func report() throws {
        let (parent, keep) = try fleet()
        defer { withExtendedLifetime(keep) {}; try? FileManager.default.removeItem(atPath: parent) }
        let entries = FleetSurvey.survey(repositories: FleetSurvey.repositories(under: [parent]), machine: FakeMachine.owner, environment: [:])
        let text = FleetSurvey.render(entries, generated: "2026-11-30", seconds: 1)
        #expect(text.contains("TierA"))
        #expect(text.contains("companion-content 1"))
        #expect(text.contains("Not assessed (never counted as clean)"))
        // Justification: this fixture needs a literal private-range address to prove the disclosure rules detect it.
        #expect(!text.contains("10.0.1.50"))
    }

    @Test("dependents are counted from Package.swift")
    func dependents() throws {
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent("fleet-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: parent) }
        let lib = try Fixture(name: "Lib"); try lib.write("a.txt", "1\n"); try lib.commit("1")
        let app = try Fixture(name: "App")
        try app.write("Package.swift", ".package(url: \"https://github.com/x/Lib.git\", from: \"1.0.0\")\n"); try app.commit("1")
        try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        try FileManager.default.copyItem(atPath: lib.root, toPath: parent + "/Lib")
        try FileManager.default.copyItem(atPath: app.root, toPath: parent + "/App")
        let entries = FleetSurvey.survey(repositories: FleetSurvey.repositories(under: [parent]), machine: FakeMachine.owner, environment: [:])
        #expect(entries.first { $0.repository == "Lib" }?.dependents == 1)
        #expect(entries.first { $0.repository == "App" }?.dependents == 0)
    }
}
