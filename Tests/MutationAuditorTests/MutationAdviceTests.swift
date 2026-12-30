import Foundation
import QualityGateCore
import Testing
@testable import MutationAuditor

/// Each expected recommendation is worked out by hand from the fixture: which input tells the original from the
/// mutant, and what each gives there.
@Suite("MutationAdvice")
struct MutationAdviceTests {

    private func advice(_ source: String, op: MutationOperator, original: String? = nil) throws -> String {
        let all = MutantEnumerator.enumerate(source: source, file: "Sources/M/F.swift").mutants
        let mutant = try #require(all.first { $0.op == op && (original == nil || $0.original == original) })
        return MutationAdvice.recommend(for: mutant)
    }

    @Test("a boundary against a literal names the parameter, the value, and what each side gives there")
    func boundaryLiteral() throws {
        let text = try advice("func isAdult(_ age: Int) -> Bool { age >= 18 }", op: .boundary)
        #expect(text.contains("Test `isAdult(_:)` with `age` = 18"))
        #expect(text.contains("`>=` gives true and `>` gives false"))
    }

    @Test("a literal on the left is read the right way round")
    func boundaryLiteralLeft() throws {
        let text = try advice("func f(n: Int) -> Bool { 10 < n }", op: .boundary)
        #expect(text.contains("with `n` = 10"))
        #expect(text.contains("`<` gives false and `<=` gives true"))
    }

    @Test("a boundary between two names asks for them equal, without inventing a value")
    func boundaryNames() throws {
        let text = try advice("func f(a: Int, b: Int) -> Bool { a > b }", op: .boundary)
        #expect(text.contains("a test of `f(a:b:)` where `a` equals `b`"))
        #expect(!text.contains(" = "))
    }

    @Test("a constant in a comparison names the one input where the two thresholds disagree", arguments: [
        ("age >= 18", "18"), ("age > 18", "19"), ("age <= 18", "19"), ("age < 18", "18"), ("age == 18", "18"),
        ("18 <= age", "18"), ("18 < age", "19"),
    ])
    func constantInComparison(expression: String, separating: String) throws {
        let text = try advice("func f(age: Int) -> Bool { \(expression) }", op: .constant)
        #expect(text.contains("with `age` = \(separating)"), "\(expression): \(text)")
    }

    @Test("a constant outside a comparison asks for an exact expectation")
    func constantElsewhere() throws {
        let text = try advice("func fee(units: Int) -> Int { units * 25 }", op: .constant)
        #expect(text.contains("no test's expected value depends on `25`"))
        #expect(text.contains("`fee(units:)`"))
    }

    @Test("a value that is not a parameter is never offered as an input to set")
    func notAParameter() throws {
        let text = try advice("let limit = 5\nfunc f() -> Bool { limit >= 3 }", op: .boundary)
        #expect(!text.contains("with `limit` ="))
        #expect(text.contains("where `limit` equals `3`"))
    }

    @Test("equality asks for an equal case and an unequal one")
    func equality() throws {
        let text = try advice("func same(a: Int, b: Int) -> Bool { a == b }", op: .equality)
        #expect(text.contains("once with `a` equal to `b` and once with them different"))
    }

    @Test("a logical swap asks for exactly one side true")
    func logical() throws {
        let text = try advice("func both(a: Bool, b: Bool) -> Bool { a && b }", op: .logical)
        #expect(text.contains("exactly one of `a` and `b` true"))
    }

    @Test("arithmetic asks for a non-identity operand and warns that algebra is not floating point", arguments: [
        ("x + y", "+", "`y` not 0"), ("x * y", "*", "`y` not 1"),
    ])
    func arithmetic(expression: String, original: String, operand: String) throws {
        let text = try advice("func g(x: Double, y: Double) -> Double { \(expression) }", op: .arithmetic, original: original)
        #expect(text.contains("Assert the exact result of `g(x:y:)` with \(operand)"))
        #expect(text.contains("equal in algebra is not equal in floating point"))
    }

    @Test("a negated condition asks for both branches")
    func negate() throws {
        let text = try advice("func f(ok: Bool) -> Int { if ok { return 1 }\n return 0 }", op: .negate)
        #expect(text.contains("once with `ok` true and once with it false"))
    }

    @Test("in a longer expression no single input is claimed; the advice stays with the operator")
    func longerExpression() throws {
        let text = try advice("func f(a: Int, b: Int, c: Int) -> Bool { a + b >= c }", op: .boundary)
        #expect(!text.contains(" = "))
        #expect(text.contains("where both sides of `>=` are equal"))
    }

    @Test("every recommendation ends with how to acknowledge a true equivalent")
    func acknowledgeTail() throws {
        let text = try advice("func isAdult(_ age: Int) -> Bool { age >= 18 }", op: .boundary)
        #expect(text.hasSuffix("quality-gate mutation acknowledge 'Sources/M/F.swift:1:40:boundary:>' --reason \"…\""))
    }

    @Test("text output puts the recommendation on a note at the survivor's place, where Xcode attaches it")
    func renderedNote() {
        let diagnostic = Diagnostic(severity: .warning, message: "`>=` → `>` in isAdult(_:): no test failed (T)",
                                    filePath: "Sources/A/A.swift", lineNumber: 2, columnNumber: 9,
                                    ruleId: "mutation.survived", suggestedFix: "Test `isAdult(_:)` with `age` = 18.")
        let lines = ContainedPath.lines(MutationDiagnostics.render([diagnostic]))
        #expect(lines == [
            "Sources/A/A.swift:2:9: warning: [mutation.survived] `>=` → `>` in isAdult(_:): no test failed (T)",
            "Sources/A/A.swift:2:9: note: [mutation.fix] Test `isAdult(_:)` with `age` = 18.",
        ])
    }

    @Test("the JSON report carries each survivor's recommendation, and nothing for a killed mutant")
    func reportAdvice() throws {
        let mutants = MutantEnumerator.enumerate(source: "func isAdult(_ age: Int) -> Bool { age >= 18 }", file: "F.swift").mutants
        let survived = MutantResult(mutant: mutants[0], outcome: .survived, seconds: 1, tests: ["T"], reused: false)
        let killed = MutantResult(mutant: mutants[0], outcome: .killed, seconds: 1, tests: ["T"], reused: false)
        #expect(survived.advice == MutationAdvice.recommend(for: mutants[0]))
        #expect(killed.advice == nil)
        let encoded = String(decoding: try JSONEncoder().encode(survived), as: UTF8.self)
        #expect(encoded.contains("\"advice\""))
    }
}

