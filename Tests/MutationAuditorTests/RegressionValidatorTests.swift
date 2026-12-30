import Foundation
import QualityGateCore
import Testing
@testable import MutationAuditor

@Suite("RegressionValidator")
struct RegressionValidatorTests {

    @Test("conventional fix subjects are recognised", arguments: [
        ("fix: a thing", true), ("fix(core): a thing", true), ("fix!: breaking", true), ("fix(a)!: b", true),
        ("feat: a thing", false), ("fixup! fix: x", false), ("Fix: capital", false), ("chore(fix): no", false),
    ])
    func fixSubjects(subject: String, expected: Bool) {
        #expect(RegressionValidator.isFix(subject) == expected)
    }

    @Test("suites are the test types a file declares")
    func suites() {
        let source = """
            import Testing
            @Suite("Parsing")
            struct ParserTests {
                @Test func one() {}
            }
            final class LegacyTests: XCTestCase {}
            struct Helper {}
            """
        #expect(RegressionValidator.suites(in: source) == ["LegacyTests", "ParserTests"])
    }

    @Test("attributes on the same line as the type do not hide it")
    func sameLineAttributes() {
        #expect(RegressionValidator.suites(in: "@Suite struct TotalTests {\n}\n") == ["TotalTests"])
        #expect(RegressionValidator.suites(in: "@Suite(\"Totals\", .serialized) @MainActor final class TotalTests {}") == ["TotalTests"])
    }

    @Test("a file of free @Test functions names the functions")
    func freeFunctions() {
        let source = "import Testing\n\n@Test(\"adds\")\nfunc addsTwoNumbers() {}\n\n@Test\nfunc subtracts() {}\n"
        #expect(RegressionValidator.suites(in: source) == ["addsTwoNumbers", "subtracts"])
    }

    @Test("a test that passes on the old source outweighs one that fails")
    func combine() {
        #expect(RegressionValidator.combine([.reproduced, .notReproduced]) == .notReproduced)
        #expect(RegressionValidator.combine([.unbuildable, .reproduced]) == .reproduced)
        #expect(RegressionValidator.combine([.unbuildable, .noSuite]) == .noSuite)
        #expect(RegressionValidator.combine([.unbuildable, .unbuildable]) == .unbuildable)
    }
}

@Suite("MutationAuditor at a push boundary")
struct PushBoundaryTests {

    private func configuration(onPush: Bool) throws -> Configuration {
        try Configuration.from(yaml: "mutation:\n  regression:\n    onPush: \(onPush)\n")
    }

    @Test("with regression.onPush, a push that did not name mutation gets the fix-commit replay and nothing else")
    func addedForFixesOnly() throws {
        let auditor = MutationAuditor.atPushBoundary(
            selected: ["build", "safety"], configuration: try configuration(onPush: true), pushedRanges: ["origin/main..main"])
        #expect(auditor?.target == .pushedFixes)
    }

    @Test("without regression.onPush, outside a push, with nothing pushed, or already named, nothing is added", arguments: [
        (false, ["origin/main..main"] as [String]?, ["build"]),
        (true, nil, ["build"]),
        (true, [], ["build"]),
        (true, ["origin/main..main"], ["build", "mutation"]),
    ])
    func notAdded(onPush: Bool, ranges: [String]?, selected: [String]) throws {
        #expect(MutationAuditor.atPushBoundary(
            selected: selected, configuration: try configuration(onPush: onPush), pushedRanges: ranges) == nil)
    }

    @Test("the fix-commit-only run builds and tests nothing for mutants")
    func runsNoMutants() async throws {
        let fixture = try EngineFixture(source: MutationEngineTests.isAdult)
        defer { fixture.cleanUp() }
        let shell = fixture.shell { _ in false }
        let auditor = MutationAuditor(target: .pushedFixes, pushedRanges: ["origin/main..main"], shell: shell,
                                      root: fixture.root.path)
        let result = try await auditor.check(configuration: try configuration(onPush: true))
        let swiftCalls = shell.calls.withLock { $0.filter { !$0.executable.hasSuffix("git") } }
        #expect(swiftCalls.isEmpty)
        #expect(!result.diagnostics.contains { $0.ruleId == "mutation.summary" })
    }
}

