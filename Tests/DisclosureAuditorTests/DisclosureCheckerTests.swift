import Foundation
import Testing
import QualityGateCore
@testable import DisclosureAuditor

@Suite("disclosure: the checker's levels")
struct DisclosureCheckerTests {

    private func run(_ f: Fixture, _ level: DisclosureConfig.Enforcement, allow: [DisclosureConfig.Allow] = []) async throws -> CheckResult {
        var configuration = Configuration()
        configuration.projectRoot = URL(fileURLWithPath: f.root)
        configuration.disclosure = try DisclosureConfig(enforcement: level, allow: allow)
        let checker = DisclosureChecker(machine: FakeMachine.blind, environment: [:])
        return try await checker.check(configuration: configuration)
    }

    private func dirty() throws -> Fixture {
        let f = try Fixture()
        // Justification: this fixture needs a literal private-range address to prove the disclosure rules detect it.
        try f.write("Sources/A.swift", "let host = \"10.0.1.50\"\n")
        try f.commit("add a")
        return f
    }

    @Test("off is the default and the checker does not run, and says so")
    func off() async throws {
        let result = try await run(try dirty(), .off)
        #expect(result.status == .skipped)
        #expect(result.diagnostics.first?.message.contains("off") == true)
        #expect(result.diagnostics.count == 1)
    }

    @Test("advisory reports warnings and never fails the gate")
    func advisory() async throws {
        let result = try await run(try dirty(), .advisory)
        #expect(result.status == .warning)
        #expect(result.diagnostics.contains { $0.ruleId == "disclosure.private-address" && $0.severity == .warning && $0.lineNumber == 1 })
    }

    @Test("enforce makes the same finding an error")
    func enforce() async throws {
        let result = try await run(try dirty(), .enforce)
        #expect(result.status == .failed)
        #expect(result.diagnostics.contains { $0.ruleId == "disclosure.private-address" && $0.severity == .error })
    }

    @Test("the coverage note states the level, the absent sources and the scope on every run, including a green one")
    func coverageNote() async throws {
        let f = try Fixture()
        try f.write("Sources/A.swift", "let a = 1\n")
        try f.commit("add a")
        let result = try await run(f, .enforce)
        #expect(result.status == .passed)
        let note = result.diagnostics.first { $0.ruleId == "disclosure.coverage" }?.message ?? ""
        #expect(note.contains("enforce"))
        #expect(note.contains("terms: skipped"))
        #expect(note.contains("derived: not present"))
        #expect(note.contains("working tree only"))
    }

    @Test("an allow entry is itself reported, at note severity")
    func allowIsVisible() async throws {
        let f = try dirty()
        let result = try await run(f, .enforce, allow: [.init(path: "Sources/A.swift", reason: "synthetic address")])
        #expect(result.status == .passed)
        #expect(result.diagnostics.contains { $0.ruleId == "disclosure.allow" && $0.severity == .note })
    }
}
