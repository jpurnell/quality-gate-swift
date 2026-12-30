import Foundation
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
