import Foundation
import SwiftSyntax

// MARK: - Subject keys

/// Names the value an expression stands for, so a check written on it in one
/// place can be matched to a use of it in another.
enum FallbackSubjectKey {

    /// The key for `expr`, or nil when the expression is not a plain reference.
    ///
    /// `tenor`, `entry.tenor` and `self.tenor` are references. So is
    /// `Double(budget)`, which is `budget` in another type — a check on one is a
    /// check on the other. `rate * 1_000_000` is not: it is a different value,
    /// and a bound on `rate` says nothing certain about it.
    ///
    /// - Parameters:
    ///   - expr: The expression to name.
    ///   - genericNames: Generic parameters in scope that are floating-point, so
    ///     that `T(budget)` is read as a conversion.
    ///   - depth: Recursion budget for unwrapping. Guarded so the walk terminates
    ///     on any input.
    static func key(of expr: ExprSyntax, genericNames: Set<String> = [], depth: Int = 0) -> String? {
        guard depth < 8 else { return nil }

        if let reference = expr.as(DeclReferenceExprSyntax.self) {
            return reference.baseName.text
        }
        if expr.is(MemberAccessExprSyntax.self) || expr.is(SubscriptCallExprSyntax.self) {
            return normalised(expr.trimmedDescription)
        }
        if let chained = expr.as(OptionalChainingExprSyntax.self) {
            return key(of: chained.expression, genericNames: genericNames, depth: depth + 1)
        }
        if let unwrapped = expr.as(ForceUnwrapExprSyntax.self) {
            return key(of: unwrapped.expression, genericNames: genericNames, depth: depth + 1)
        }
        if let tuple = expr.as(TupleExprSyntax.self),
           tuple.elements.count == 1,
           let only = tuple.elements.first,
           only.label == nil {
            return key(of: only.expression, genericNames: genericNames, depth: depth + 1)
        }
        if let call = expr.as(FunctionCallExprSyntax.self),
           let callee = call.calledExpression.as(DeclReferenceExprSyntax.self),
           FallbackTypes.floatingPointTypeNames.contains(callee.baseName.text)
            || genericNames.contains(callee.baseName.text),
           call.arguments.count == 1,
           let only = call.arguments.first,
           only.label == nil {
            return key(of: only.expression, genericNames: genericNames, depth: depth + 1)
        }
        return nil
    }

    /// A member-access spelling with whitespace, optional-chaining marks and a
    /// leading `self.` removed, so `self.entry?.tenor` and `entry.tenor` agree.
    static func normalised(_ text: String) -> String {
        var result = text.filter { !$0.isWhitespace && $0 != "?" && $0 != "!" }
        if result.hasPrefix("self.") {
            result = String(result.dropFirst("self.".count))
        }
        return result
    }
}

// MARK: - Facts

/// What one function body establishes about the values it handles.
struct FallbackGuardFacts: Sendable {

    /// A kind of check.
    enum Kind: Sendable, Hashable {
        /// `x.isFinite`
        case finite
        /// `x.isNaN`, tested in either sense. That the question was asked is
        /// what is recorded, not which way it was answered.
        case notNaN
        /// `x > a`, `x >= a`
        case lowerBound
        /// `x < b`, `x <= b`
        case upperBound
        /// `abs(x) < b`, `x.magnitude < b`
        case magnitudeBound
        /// `x != 0`, `x > 0`, `x >= 1`, `abs(x) > .ulpOfOne`, `!x.isZero`,
        /// `xs.isEmpty` (recorded on `xs.count`) — the question "can this be
        /// zero?", asked in either sense. Enough to divide by.
        case nonZero
    }

    /// One check, on one value, at one place.
    struct Fact: Sendable {
        /// The value checked, as ``FallbackSubjectKey`` names it.
        let key: String
        /// What was checked.
        let kind: Kind
        /// UTF-8 offset of the check, so a check after a use does not count for it.
        let offset: Int
        /// Whether a `guard` asserts it: the check is a condition of the guard
        /// itself, un-negated and not one side of an `||`, so the code after the
        /// guard runs only when it held.
        ///
        /// An asserted comparison excludes a NaN on its own, because no
        /// comparison with a NaN is true. One that is merely *computed* — bound
        /// to a local, negated, tested in an `if` — excludes nothing.
        let isAsserted: Bool
    }

    /// Every check found.
    var facts: [Fact] = []

    /// One `let alias = target`, at one place.
    struct Alias: Sendable {
        /// The new name.
        let name: String
        /// The value it names, as ``FallbackSubjectKey`` names it.
        let target: String
        /// UTF-8 offset of the declaration.
        let offset: Int
    }

    /// Locals that are another value under a new name: `let sizable = Double(budget)`.
    ///
    /// Every declaration is kept, with where it was written. This was one
    /// dictionary per body, last write wins, and a body is allowed to declare
    /// `n` twice — once in each of two closures, say. The later `let n` then
    /// replaced the earlier one for the whole body: a guard on the first `n`'s
    /// value stopped reaching the division it was written for, and a guard on
    /// the second's cleared a division by the first.
    var aliases: [Alias] = []

    /// The kinds of check made on any of `keys` before `offset`.
    ///
    /// - Parameters:
    ///   - keys: The names the value goes by.
    ///   - offset: Where the value is used.
    ///   - assertedOnly: Count only checks a `guard` asserts.
    func kinds(for keys: Set<String>, before offset: Int, assertedOnly: Bool = false) -> Set<Kind> {
        var found: Set<Kind> = []
        for fact in facts where fact.offset < offset && keys.contains(fact.key) {
            if assertedOnly && !fact.isAsserted { continue }
            found.insert(fact.kind)
        }
        return found
    }

    /// `key`, plus every name that is the same value at `offset`: its aliases,
    /// and what it is itself an alias of.
    ///
    /// A name means its most recent declaration before the use. A declaration
    /// after the use says nothing about it.
    ///
    /// - Parameters:
    ///   - key: The value, as ``FallbackSubjectKey`` names it.
    ///   - offset: Where the value is used.
    func equivalents(of key: String, at offset: Int) -> Set<String> {
        var current: [String: Alias] = [:]
        for alias in aliases where alias.offset < offset {
            if let known = current[alias.name], known.offset > alias.offset { continue }
            current[alias.name] = alias
        }
        var keys: Set<String> = [key]
        if let own = current[key] {
            keys.insert(own.target)
        }
        for alias in current.values where alias.target == key {
            keys.insert(alias.name)
        }
        return keys
    }
}

// MARK: - Collector

/// Reads the checks out of one function body.
///
/// It records that a check was *written*, not that it was written correctly. A
/// bound with the comparison reversed still counts as a bound. What the rule
/// needs from this is weaker than proof: evidence that the author asked the
/// question. Requiring `isFinite` alongside any bound is what keeps that honest,
/// because a NaN fails every comparison and so slips through a range test
/// written as two negations.
final class FallbackGuardFactCollector: SyntaxVisitor {
    private let genericNames: Set<String>

    /// What the walk found.
    private(set) var result = FallbackGuardFacts()

    /// The condition expressions of every `guard` seen so far.
    private var guardConditions: Set<SyntaxIdentifier> = []

    /// Creates a collector.
    /// - Parameter genericNames: Generic parameters in scope that are floating-point.
    init(genericNames: Set<String>) {
        self.genericNames = genericNames
        super.init(viewMode: .sourceAccurate)
    }

    /// Collects the facts a body establishes.
    static func collect(from body: Syntax, genericNames: Set<String>) -> FallbackGuardFacts {
        let collector = FallbackGuardFactCollector(genericNames: genericNames)
        collector.walk(body)
        return collector.result
    }

    /// Collects the facts a file's top-level code establishes.
    ///
    /// A script, a `main.swift` or a playground page is a body: it asks its
    /// questions in the same spellings a function does. Only statements are
    /// read. A type or an extension declared at file scope is not part of the
    /// top-level program, and a guard inside one of its members answers for that
    /// member alone; a function's body is already left to the function.
    static func collectTopLevel(from file: SourceFileSyntax, genericNames: Set<String>) -> FallbackGuardFacts {
        var facts = FallbackGuardFacts()
        for item in file.statements where !declaresAType(item.item) {
            let found = collect(from: Syntax(item), genericNames: genericNames)
            facts.facts.append(contentsOf: found.facts)
            facts.aliases.append(contentsOf: found.aliases)
        }
        return facts
    }

    /// True for a file-scope declaration whose members are their own bodies.
    private static func declaresAType(_ item: CodeBlockItemSyntax.Item) -> Bool {
        guard case .decl(let declaration) = item else { return false }
        return declaration.is(StructDeclSyntax.self) || declaration.is(ClassDeclSyntax.self)
            || declaration.is(ActorDeclSyntax.self) || declaration.is(EnumDeclSyntax.self)
            || declaration.is(ExtensionDeclSyntax.self) || declaration.is(ProtocolDeclSyntax.self)
    }

    private func record(_ key: String, _ kind: FallbackGuardFacts.Kind, at node: some SyntaxProtocol) {
        result.facts.append(FallbackGuardFacts.Fact(
            key: key,
            kind: kind,
            offset: node.positionAfterSkippingLeadingTrivia.utf8Offset,
            isAsserted: guardConditions.contains(node.id)
        ))
    }

    // MARK: Guards

    override func visit(_ node: GuardStmtSyntax) -> SyntaxVisitorContinueKind {
        for condition in node.conditions {
            guard case .expression(let expr) = condition.condition else { continue }

            // `a || b` holds when either side does, so it asserts neither.
            if let sequence = expr.as(SequenceExprSyntax.self), containsDisjunction(sequence) {
                continue
            }
            guardConditions.insert(expr.id)
        }
        return .visitChildren
    }

    private func containsDisjunction(_ sequence: SequenceExprSyntax) -> Bool {
        sequence.elements.contains { element in
            element.as(BinaryOperatorExprSyntax.self)?.operator.text == "||"
        }
    }

    private func key(of expr: ExprSyntax) -> String? {
        FallbackSubjectKey.key(of: expr, genericNames: genericNames)
    }

    // A nested function is its own body, with its own checks.
    override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind {
        .skipChildren
    }

    // MARK: !x.isZero

    override func visit(_ node: PrefixOperatorExprSyntax) -> SyntaxVisitorContinueKind {
        if node.operator.text == "!",
           let member = node.expression.as(MemberAccessExprSyntax.self),
           member.declName.baseName.text == "isZero",
           let base = member.base,
           let subject = key(of: base) {
            record(subject, .nonZero, at: node)
        }
        return .visitChildren
    }

    // MARK: isFinite, isNaN, isEmpty

    override func visit(_ node: MemberAccessExprSyntax) -> SyntaxVisitorContinueKind {
        let name = node.declName.baseName.text
        if name == "isFinite" || name == "isNaN",
           let base = node.base,
           let subject = key(of: base) {
            record(subject, name == "isFinite" ? .finite : .notNaN, at: node)
        }
        // `xs.isEmpty` asks whether `xs.count` is zero. Either sense, on the
        // bar already stated for `isNaN`: that the question was asked.
        if name == "isEmpty",
           let base = node.base,
           let subject = key(of: base) {
            record(subject + ".count", .nonZero, at: node)
        }
        return .visitChildren
    }

    // MARK: Comparisons

    override func visit(_ node: SequenceExprSyntax) -> SyntaxVisitorContinueKind {
        let elements = Array(node.elements)
        for (index, element) in elements.enumerated() {
            guard let op = element.as(BinaryOperatorExprSyntax.self) else { continue }
            let text = op.operator.text
            let lhs = operand(in: elements, at: index - 1, neighbour: index - 2)
            let rhs = operand(in: elements, at: index + 1, neighbour: index + 2, conditional: true)
            recordNonZero(
                operator: text,
                lhs: lhs,
                rhs: rhs,
                lhsThreshold: threshold(in: elements, before: index),
                rhsThreshold: threshold(in: elements, after: index),
                at: node
            )
            guard Self.comparisonOperators.contains(text) else { continue }

            let lessThan = text == "<" || text == "<="
            if let lhs {
                recordBound(on: lhs, isUpper: lessThan, at: node)
            }
            if let rhs {
                recordBound(on: rhs, isUpper: !lessThan, at: node)
            }
        }
        return .visitChildren
    }

    override func visit(_ node: InfixOperatorExprSyntax) -> SyntaxVisitorContinueKind {
        guard let op = node.operator.as(BinaryOperatorExprSyntax.self) else {
            return .visitChildren
        }
        recordNonZero(
            operator: op.operator.text,
            lhs: node.leftOperand,
            rhs: node.rightOperand,
            lhsThreshold: NumericLiteralFacts.threshold(of: node.leftOperand, conversions: genericNames),
            rhsThreshold: NumericLiteralFacts.threshold(of: node.rightOperand, conversions: genericNames),
            at: node
        )
        guard Self.comparisonOperators.contains(op.operator.text) else {
            return .visitChildren
        }
        let lessThan = op.operator.text == "<" || op.operator.text == "<="
        recordBound(on: node.leftOperand, isUpper: lessThan, at: node)
        recordBound(on: node.rightOperand, isUpper: !lessThan, at: node)
        return .visitChildren
    }

    private static let comparisonOperators: Set<String> = ["<", "<=", ">", ">="]
    private static let logicalOperators: Set<String> = ["&&", "||"]

    /// The operand at `index`, provided it is the *whole* operand.
    ///
    /// In an unfolded sequence `a + b < c`, the element left of `<` is `b`, but
    /// what is being compared is `a + b`. The operand is taken only when the
    /// element beyond it is the edge of the sequence, a logical operator, or an
    /// assignment: in `rate = interval > 0 ? 60 / interval : 0` the `=` ends
    /// the condition as surely as the start of the line would.
    ///
    /// - Parameter conditional: Also accept a `?` beyond it, so that the
    ///   condition of `x > 0 ? a / x : 0` is read as a condition.
    private func operand(
        in elements: [ExprSyntax],
        at index: Int,
        neighbour: Int,
        conditional: Bool = false
    ) -> ExprSyntax? {
        guard index >= 0, index < elements.count else { return nil }
        if neighbour >= 0, neighbour < elements.count {
            if conditional, elements[neighbour].is(UnresolvedTernaryExprSyntax.self) {
                return elements[index]
            }
            if elements[neighbour].is(AssignmentExprSyntax.self) {
                return elements[index]
            }
            guard let op = elements[neighbour].as(BinaryOperatorExprSyntax.self),
                  Self.logicalOperators.contains(op.operator.text) else {
                return nil
            }
        }
        return elements[index]
    }

    /// True for an element that ends a condition: a logical operator, the `?`
    /// of a ternary, or an assignment.
    private func endsCondition(_ element: ExprSyntax) -> Bool {
        if element.is(UnresolvedTernaryExprSyntax.self) || element.is(AssignmentExprSyntax.self) {
            return true
        }
        guard let op = element.as(BinaryOperatorExprSyntax.self) else { return false }
        return Self.logicalOperators.contains(op.operator.text)
    }

    /// What the whole operand right of the operator at `index` is, as a threshold.
    private func threshold(in elements: [ExprSyntax], after index: Int) -> NumericLiteralFacts.Threshold? {
        let start = index + 1
        guard start < elements.count else { return nil }
        let end = elements[start...].firstIndex(where: endsCondition) ?? elements.count
        return NumericLiteralFacts.threshold(ofRun: elements[start..<end], conversions: genericNames)
    }

    /// What the whole operand left of the operator at `index` is, as a threshold.
    private func threshold(in elements: [ExprSyntax], before index: Int) -> NumericLiteralFacts.Threshold? {
        guard index > 0, index <= elements.count else { return nil }
        let start = elements[..<index].lastIndex(where: endsCondition).map { $0 + 1 } ?? 0
        return NumericLiteralFacts.threshold(ofRun: elements[start..<index], conversions: genericNames)
    }

    /// Records a test that leaves its subject safe to divide by.
    ///
    /// The other side has to be a literal, because only then is the comparison
    /// about zero. `x != 0` and `x == 0` ask the question outright, in either
    /// sense. `x > 0` and `x > 3` exclude zero; so does `x >= 1`, and `x >= 0`
    /// does not. `x <= 0` is the negative sense of `x > 0`. Each is read
    /// mirrored too: `0 < x`, `1 <= x`, `0 >= x`.
    ///
    /// This used to accept `x != e` and `x > e` for any `e`, on the reasoning
    /// that nobody writes a threshold below zero. People do write `segLen > n`,
    /// which is not a threshold at all, and it was clearing divisions by
    /// `segLen` by coincidence.
    private func recordNonZero(
        operator text: String,
        lhs: ExprSyntax?,
        rhs: ExprSyntax?,
        lhsThreshold: NumericLiteralFacts.Threshold?,
        rhsThreshold: NumericLiteralFacts.Threshold?,
        at node: some SyntaxProtocol
    ) {
        let tested = Self.testedOperand(
            operator: text, lhs: lhs, rhs: rhs,
            lhsThreshold: lhsThreshold, rhsThreshold: rhsThreshold)
        guard let tested else { return }
        let value = magnitudeArgument(of: tested) ?? tested
        if let subject = key(of: value) {
            record(subject, .nonZero, at: node)
        }
    }

    /// The operand a comparison proves nonzero, or `nil` if it proves nothing about zero.
    private static func testedOperand(
        operator text: String,
        lhs: ExprSyntax?,
        rhs: ExprSyntax?,
        lhsThreshold: NumericLiteralFacts.Threshold?,
        rhsThreshold: NumericLiteralFacts.Threshold?
    ) -> ExprSyntax? {
        switch text {
        case "!=", "==":
            return rhsThreshold == .zero ? lhs : (lhsThreshold == .zero ? rhs : nil)
        case ">", "<", ">=", "<=":
            return orderedOperand(
                operator: text, lhs: lhs, rhs: rhs,
                lhsThreshold: lhsThreshold, rhsThreshold: rhsThreshold)
        default:
            return nil
        }
    }

    /// `testedOperand` for the four ordering comparisons.
    private static func orderedOperand(
        operator text: String,
        lhs: ExprSyntax?,
        rhs: ExprSyntax?,
        lhsThreshold: NumericLiteralFacts.Threshold?,
        rhsThreshold: NumericLiteralFacts.Threshold?
    ) -> ExprSyntax? {
        switch text {
        case ">":
            return rhsThreshold == nil ? nil : lhs
        case "<":
            return lhsThreshold == nil ? nil : rhs
        case ">=":
            return rhsThreshold == .positive ? lhs : (lhsThreshold == .zero ? rhs : nil)
        default: // "<="
            return lhsThreshold == .positive ? rhs : (rhsThreshold == .zero ? lhs : nil)
        }
    }

    private func recordBound(on expr: ExprSyntax, isUpper: Bool, at node: some SyntaxProtocol) {
        if let inner = magnitudeArgument(of: expr) {
            // A lower bound on a magnitude bounds nothing: `abs(x) > 1` is true
            // of 1e300.
            if isUpper, let subject = key(of: inner) {
                record(subject, .magnitudeBound, at: node)
            }
            return
        }
        if let subject = key(of: expr) {
            record(subject, isUpper ? .upperBound : .lowerBound, at: node)
        }
    }

    /// `x` from `abs(x)`, `Swift.abs(x)` or `x.magnitude`.
    private func magnitudeArgument(of expr: ExprSyntax) -> ExprSyntax? {
        if let call = expr.as(FunctionCallExprSyntax.self),
           FallbackTypes.freeFunctionName(of: call.calledExpression) == "abs",
           call.arguments.count == 1,
           let only = call.arguments.first,
           only.label == nil {
            return only.expression
        }
        if let member = expr.as(MemberAccessExprSyntax.self),
           member.declName.baseName.text == "magnitude",
           let base = member.base {
            return base
        }
        return nil
    }

    // MARK: Range membership

    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        guard let callee = node.calledExpression.as(MemberAccessExprSyntax.self),
              callee.declName.baseName.text == "contains",
              let base = callee.base,
              isRangeLiteral(base),
              node.arguments.count == 1,
              let only = node.arguments.first,
              only.label == nil,
              let subject = key(of: only.expression) else {
            return .visitChildren
        }
        record(subject, .lowerBound, at: node)
        record(subject, .upperBound, at: node)
        return .visitChildren
    }

    /// True for `(a...b)` and `(a..<b)`. A named collection is not accepted:
    /// `allowed.contains(x)` may be a set, and membership of a set bounds nothing.
    private func isRangeLiteral(_ expr: ExprSyntax) -> Bool {
        guard let tuple = expr.as(TupleExprSyntax.self),
              tuple.elements.count == 1,
              let only = tuple.elements.first else {
            return false
        }
        if let sequence = only.expression.as(SequenceExprSyntax.self) {
            return sequence.elements.contains { element in
                guard let op = element.as(BinaryOperatorExprSyntax.self) else { return false }
                return op.operator.text == "..." || op.operator.text == "..<"
            }
        }
        if let infix = only.expression.as(InfixOperatorExprSyntax.self),
           let op = infix.operator.as(BinaryOperatorExprSyntax.self) {
            return op.operator.text == "..." || op.operator.text == "..<"
        }
        return false
    }

    // MARK: Aliases

    override func visit(_ node: VariableDeclSyntax) -> SyntaxVisitorContinueKind {
        for binding in node.bindings {
            guard let pattern = binding.pattern.as(IdentifierPatternSyntax.self),
                  let initializer = binding.initializer,
                  let target = key(of: initializer.value) else {
                continue
            }
            let alias = pattern.identifier.text
            if alias != target {
                result.aliases.append(FallbackGuardFacts.Alias(
                    name: alias,
                    target: target,
                    offset: binding.positionAfterSkippingLeadingTrivia.utf8Offset
                ))
            }
        }
        return .visitChildren
    }
}
