import Testing
@testable import MutationAuditor

/// Expected mutants are derived by hand from each fixture, never from what the enumerator printed.
@Suite("MutantEnumerator")
struct MutantEnumeratorTests {

    private func mutants(_ source: String) -> MutantEnumeration {
        MutantEnumerator.enumerate(source: source, file: "Sources/M/F.swift")
    }

    private func edits(_ source: String) -> [String] {
        mutants(source).mutants.map { "\($0.op.rawValue) \($0.original) -> \($0.replacement)" }
    }

    @Test("a boundary comparison against a constant gives one boundary and one constant mutant")
    func boundaryAndConstant() {
        #expect(edits("func isAdult(_ age: Int) -> Bool { age >= 18 }") == [
            "boundary >= -> >",
            "constant 18 -> 19",
        ])
    }

    @Test("each binary operator maps to its single partner", arguments: [
        ("<", "<="), ("<=", "<"), (">", ">="), (">=", ">"),
        ("==", "!="), ("!=", "=="),
        ("+", "-"), ("-", "+"), ("*", "/"), ("/", "*"),
        ("&&", "||"), ("||", "&&"),
    ])
    func operatorPairs(from: String, to: String) {
        let found = mutants("func f(a: Int, b: Int) -> Any { a \(from) b }").mutants
        #expect(found.count == 1)
        #expect(found.first?.original == from)
        #expect(found.first?.replacement == to)
    }

    @Test("an if or guard condition is negated as a whole")
    func negation() {
        #expect(edits("func f(x: Bool) { if x { return } }") == ["negate x -> !(x)"])
        #expect(edits("func f(x: Bool) { guard x else { return } }") == ["negate x -> !(x)"])
    }

    @Test("an optional binding is not an expression and is not negated")
    func optionalBindingNotNegated() {
        #expect(edits("func f(x: Int?) { if let x { _ = x } }").isEmpty)
    }

    @Test("code that cannot carry a behavioural fault is not mutated", arguments: [
        "func f(a: Int) {\n#if DEBUG\nlet y = a + 1\n#endif\n}",
        "func f(a: Int) -> String { \"\\(a + 2)\" }",
        "@available(macOS 14, *) func f() {}",
        "func f(a: Int, b: Int) { precondition(a < b) }",
        "func f(a: Int, b: Int) { assert(a < b) }",
        "func f(a: Int) { print(a + 1) }",
        "func f(a: Int) { logger.info(\"x\") ; Self.logger.debug(\"\\(a + 1)\") }",
        "enum E: Int { case a = 3 }",
    ])
    func exclusions(source: String) {
        #expect(edits(source).isEmpty, "\(source)")
    }

    @Test("an #if condition is not mutated, but code in a non-DEBUG branch is")
    func ifConfig() {
        #expect(edits("func f(a: Int) -> Int {\n#if os(macOS) && arch(arm64)\nreturn a + 1\n#else\nreturn a\n#endif\n}") == [
            "arithmetic + -> -",
            "constant 1 -> 2",
        ])
    }

    @Test("a strict/non-strict swap against zero in a guard or if is skipped and counted", arguments: [
        "func f(d: Duration) -> Int { guard d > .zero else { return 0 }; return 1 }",
        "func f(x: Int) -> Int { if x >= 0 { return x }; return 0 }",
        "func f(x: Double) -> Double { if 0.0 < x { return x }; return 0 }",
    ])
    func zeroGuardSkipped(source: String) {
        let result = mutants(source)
        #expect(!result.mutants.contains { $0.op == .boundary }, "\(source)")
        #expect(result.skipped["zero-guard"] == 1)
        #expect(result.mutants.contains { $0.op == .negate })
    }

    @Test("a comparison in a condition whose operands are not zero is mutated, not skipped")
    func nonZeroConditionMutated() {
        let result = mutants("func f(a: Int, b: Int) { if a > b {} }")
        #expect(result.mutants.filter { $0.op == .boundary }.count == 1)
        #expect(result.skipped["zero-guard"] == nil)
    }

    @Test("a comparison against zero inside a closure in a condition is not a guard of that condition")
    func closureInConditionMutated() {
        let result = mutants("func f(xs: [Int]) { if xs.contains(where: { $0 > 0 }) {} }")
        #expect(result.mutants.filter { $0.op == .boundary }.count == 1)
        #expect(result.skipped["zero-guard"] == nil)
    }

    @Test("swapping an operation whose right operand is its identity is skipped and counted", arguments: [
        "func f(a: Int, b: Int) -> Int { a + b + 0 }",
        "func f(a: Int) -> Int { a - 0 }",
        "func f(a: Int) -> Int { a * 1 }",
        "func f(a: Double) -> Double { a / 1.0 }",
    ])
    func identityOperandSkipped(source: String) {
        let result = mutants(source)
        #expect(result.skipped["identity-operand"] == 1, "\(source)")
        #expect(result.mutants.filter { $0.op == .arithmetic }.count == (source.contains("a + b") ? 1 : 0))
    }

    @Test("an identity on the left is not an identity for the swap, and is mutated", arguments: [
        "func f(a: Int) -> Int { 0 - a }",
        "func f(a: Int) -> Int { 1 / a }",
    ])
    func identityOnLeftKept(source: String) {
        #expect(mutants(source).mutants.filter { $0.op == .arithmetic }.count == 1)
        #expect(mutants(source).skipped["identity-operand"] == nil)
    }

    @Test("a comparison against zero outside a condition is still mutated")
    func zeroOutsideConditionKept() {
        let result = mutants("func f(x: Int) -> Bool { x > 0 }")
        #expect(result.mutants.map(\.replacement) == [">=", "1"])
        #expect(result.skipped.isEmpty)
    }

    @Test("an integer literal beside a bitwise operator is skipped and counted")
    func bitwiseLiteralSkipped() {
        let result = mutants("func f(x: Int) -> Int { x & 1 }")
        #expect(result.mutants.isEmpty)
        #expect(result.skipped["bitwise-literal"] == 1)
    }

    @Test("literal spellings are read as numbers", arguments: [
        ("10_000_000", "10000001"), ("0x7F", "128"), ("0b101", "6"), ("0o17", "16"),
    ])
    func literalSpellings(literal: String, expected: String) {
        let found = mutants("func f() -> Int { \(literal) }").mutants
        #expect(found.map(\.replacement) == [expected])
    }

    @Test("a mutant records its line, column and enclosing function")
    func location() throws {
        let source = "struct S {\n    func check(age: Int) -> Bool {\n        age >= 18\n    }\n    var big: Bool { 3 > 2 }\n}\n"
        let found = mutants(source).mutants
        let first = try #require(found.first)
        #expect(first.line == 3)
        #expect(first.column == 13)
        #expect(first.function == "check(age:)")
        #expect(found.last?.function == "big")
    }

    @Test("applying a mutant changes exactly its span")
    func apply() throws {
        let source = "func f(a: Int) -> Bool { a >= 18 }"
        let found = mutants(source).mutants
        let boundary = try #require(found.first { $0.op == .boundary })
        #expect(boundary.apply(to: source) == "func f(a: Int) -> Bool { a > 18 }")
        let negate = try #require(mutants("func f(x: Bool) { if x { return } }").mutants.first)
        #expect(negate.apply(to: "func f(x: Bool) { if x { return } }") == "func f(x: Bool) { if !(x) { return } }")
    }

    @Test("applying works after non-ASCII text, because spans are UTF-8 offsets")
    func applyAfterUnicode() throws {
        let source = "// Prüfung — é\nfunc f(a: Int) -> Bool { a < 2 }"
        let boundary = try #require(mutants(source).mutants.first { $0.op == .boundary })
        #expect(boundary.apply(to: source) == "// Prüfung — é\nfunc f(a: Int) -> Bool { a <= 2 }")
    }

    @Test("the same source gives the same mutants, ids included")
    func deterministic() {
        let source = "func f(a: Int, b: Int) -> Bool { if a + b > 3 && a != b { return true }; return a * 2 < b }"
        let first = mutants(source).mutants
        let second = mutants(source).mutants
        #expect(first == second)
        #expect(Set(first.map(\.id)).count == first.count)
    }
}
