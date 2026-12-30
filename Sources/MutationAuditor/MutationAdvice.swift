/// The test a surviving mutant asks for.
///
/// A survivor says some input that tells the original from the mutant is missing from the tests. Where the syntax is
/// simple enough to name that input — a parameter compared with a literal — the recommendation names it and says what
/// each version gives there. Where it is not, the recommendation stays with the operator rather than guess at a value.
/// It never writes the assertion: the expected result of the function, as opposed to the comparison, is not knowable
/// from the syntax, and a guessed expectation is a test that passes for the wrong reason.
public enum MutationAdvice {

    /// The recommendation for a surviving mutant, ending with how to acknowledge a true equivalent.
    public static func recommend(for mutant: Mutant) -> String {
        let site = mutant.site ?? MutationSite()
        let subject = mutant.function.map { "`\($0)`" }
        let body: String
        switch mutant.op {
        case .boundary: body = boundary(mutant, site, subject)
        case .constant: body = constant(mutant, site, subject)
        case .equality: body = equality(mutant, site, subject)
        case .logical: body = logical(mutant, site, subject)
        case .arithmetic: body = arithmetic(mutant, site, subject)
        case .negate: body = negate(site, subject)
        }
        return body + " If no input can tell them apart, acknowledge it: quality-gate mutation acknowledge '\(mutant.id)' --reason \"…\""
    }

    /// The recommendation for a line no test reaches.
    public static func uncovered(function: String?) -> String {
        "No test reaches this line: add one that calls " + (function.map { "`\($0)`" } ?? "the code here") + "."
    }

    // MARK: Per operator

    private static func boundary(_ mutant: Mutant, _ site: MutationSite, _ subject: String?) -> String {
        let atEquality = "there `\(mutant.original)` gives \(holdsAtEquality(mutant.original)) and `\(mutant.replacement)` gives \(holdsAtEquality(mutant.replacement))"
        if let (parameter, value) = parameterAndLiteral(site) {
            return "Test \(subject ?? "this code") with `\(parameter)` = \(value): \(atEquality); no other input tells them apart."
        }
        if let lhs = site.lhs, let rhs = site.rhs {
            return "Add \(testOf(subject)) where `\(lhs)` equals `\(rhs)`: \(atEquality); no other input tells them apart."
        }
        return "Add \(testOf(subject)) where both sides of `\(mutant.original)` are equal: \(atEquality)."
    }

    private static func constant(_ mutant: Mutant, _ site: MutationSite, _ subject: String?) -> String {
        if let spelling = site.operatorSpelling, let (parameter, literalOnLeft) = parameterBeside(literal: mutant.original, site),
           let value = MutantEnumerator.integerValue(mutant.original) {
            let comparison = literalOnLeft ? mirrored(spelling) : spelling
            let separating = comparison == ">" || comparison == "<=" ? value + 1 : value
            return "Test \(subject ?? "this code") with `\(parameter)` = \(separating): comparing with \(mutant.original) and with "
                + "\(mutant.replacement) disagree there, and nowhere else."
        }
        return "Assert the exact result of \(subject ?? "this code") for an input that uses it: no test's expected value "
            + "depends on `\(mutant.original)`."
    }

    private static func equality(_ mutant: Mutant, _ site: MutationSite, _ subject: String?) -> String {
        if let lhs = site.lhs, let rhs = site.rhs {
            return "Test \(subject ?? "this code") once with `\(lhs)` equal to `\(rhs)` and once with them different, expecting "
                + "different results."
        }
        return "Test \(subject ?? "this code") once with both sides of `\(mutant.original)` equal and once with them different."
    }

    private static func logical(_ mutant: Mutant, _ site: MutationSite, _ subject: String?) -> String {
        let sides = site.lhs.flatMap { lhs in site.rhs.map { "`\(lhs)` and `\($0)`" } } ?? "the sides of `\(mutant.original)`"
        return "Test \(subject ?? "this code") with exactly one of \(sides) true: `&&` and `||` agree whenever both sides do."
    }

    private static func arithmetic(_ mutant: Mutant, _ site: MutationSite, _ subject: String?) -> String {
        let identity = mutant.original == "*" || mutant.original == "/" ? "1" : "0"
        let operand = site.rhs.map { "`\($0)` not \(identity)" } ?? "the right-hand operand of `\(mutant.original)` not \(identity)"
        return "Assert the exact result of \(subject ?? "this code") with \(operand): no test's expected value changes when "
            + "`\(mutant.original)` becomes `\(mutant.replacement)`. Before calling it equivalent: equal in algebra is not "
            + "equal in floating point — try operands far from zero."
    }

    private static func negate(_ site: MutationSite, _ subject: String?) -> String {
        let condition = site.condition.map { "`\($0)`" } ?? "the condition"
        return "Test \(subject ?? "this code") once with \(condition) true and once with it false, asserting what each branch produces."
    }

    // MARK: Helpers

    private static func testOf(_ subject: String?) -> String {
        subject.map { "a test of \($0)" } ?? "a test"
    }

    /// Whether a comparison holds when both sides are equal.
    private static func holdsAtEquality(_ spelling: String) -> String {
        spelling == ">=" || spelling == "<=" || spelling == "==" ? "true" : "false"
    }

    /// `a < 3` read from the other side is `3 > a`.
    private static func mirrored(_ spelling: String) -> String {
        switch spelling {
        case "<": return ">"
        case ">": return "<"
        case "<=": return ">="
        case ">=": return "<="
        default: return spelling
        }
    }

    private static func isLiteral(_ text: String) -> Bool {
        MutantEnumerator.integerValue(text) != nil || Double(text) != nil
    }

    /// A parameter compared with a literal, either way round.
    private static func parameterAndLiteral(_ site: MutationSite) -> (parameter: String, value: String)? {
        guard let lhs = site.lhs, let rhs = site.rhs else { return nil }
        if site.parameters.contains(lhs), isLiteral(rhs) { return (lhs, rhs) }
        if site.parameters.contains(rhs), isLiteral(lhs) { return (rhs, lhs) }
        return nil
    }

    /// The parameter on the other side of `literal`, and whether the literal is on the left.
    private static func parameterBeside(literal: String, _ site: MutationSite) -> (parameter: String, literalOnLeft: Bool)? {
        guard let lhs = site.lhs, let rhs = site.rhs else { return nil }
        if rhs == literal, site.parameters.contains(lhs) { return (lhs, false) }
        if lhs == literal, site.parameters.contains(rhs) { return (rhs, true) }
        return nil
    }
}
