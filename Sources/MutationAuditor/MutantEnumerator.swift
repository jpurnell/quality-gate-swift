import SwiftParser
import SwiftSyntax

/// What one file yields: the mutants, and the count of sites each skip rule declined.
public struct MutantEnumeration: Sendable, Equatable {
    /// The mutants, in source order.
    public let mutants: [Mutant]
    /// Sites a rule declined, by rule name (`zero-guard`, `identity-operand`, `bitwise-literal`). Reported, never dropped in silence.
    public let skipped: [String: Int]
}

/// Enumerates the logic profile's mutants in one Swift file.
///
/// Not mutated, by construction: attributes, string literals (interpolations included), `#if` conditions, `#if DEBUG`
/// bodies, enum raw values, macro arguments, and the arguments of `precondition`, `assert`, `fatalError`, `print`,
/// `os_log` and any `logger.` call. Floating-point literals are not mutated in this release (proposal §16, Q3).
public enum MutantEnumerator {
    /// Bumped whenever an operator or skip rule changes, so stored results made under other rules are not reused.
    public static let operatorSetVersion = 2

    /// The mutants in `source`, which is the content of `file` (a package-relative path).
    public static func enumerate(source: String, file: String) -> MutantEnumeration {
        let tree = Parser.parse(source: source)
        let visitor = Visitor(file: file, converter: SourceLocationConverter(fileName: file, tree: tree))
        visitor.walk(tree)
        return MutantEnumeration(
            mutants: visitor.found.sorted { ($0.utf8Offset, $0.op.rawValue) < ($1.utf8Offset, $1.op.rawValue) },
            skipped: visitor.skipped)
    }

    static let binaryPartners: [String: (MutationOperator, String)] = [
        "<": (.boundary, "<="), "<=": (.boundary, "<"), ">": (.boundary, ">="), ">=": (.boundary, ">"),
        "==": (.equality, "!="), "!=": (.equality, "=="),
        "+": (.arithmetic, "-"), "-": (.arithmetic, "+"), "*": (.arithmetic, "/"), "/": (.arithmetic, "*"),
        "&&": (.logical, "||"), "||": (.logical, "&&"),
    ]

    static let bitwiseOperators: Set<String> = ["&", "|", "^", "<<", ">>", "&<<", "&>>", "~"]
    static let silentCalls: Set<String> = ["precondition", "preconditionFailure", "assert", "assertionFailure",
                                           "fatalError", "print", "debugPrint", "os_log", "NSLog"]

    /// The integer value of a literal's spelling, or `nil` when it does not fit an `Int`.
    static func integerValue(_ spelling: String) -> Int? {
        let digits = spelling.replacingOccurrences(of: "_", with: "")
        let prefixes: [(String, Int)] = [("0x", 16), ("0b", 2), ("0o", 8)]
        for (prefix, radix) in prefixes where digits.hasPrefix(prefix) {
            return Int(digits.dropFirst(2), radix: radix)
        }
        return Int(digits)
    }

    private final class Visitor: SyntaxVisitor {
        let file: String
        let converter: SourceLocationConverter
        var found: [Mutant] = []
        var skipped: [String: Int] = [:]
        private var excluded: [Range<AbsolutePosition>] = []

        init(file: String, converter: SourceLocationConverter) {
            self.file = file
            self.converter = converter
            super.init(viewMode: .sourceAccurate)
        }

        // MARK: Exclusions

        private func exclude(_ node: some SyntaxProtocol) -> SyntaxVisitorContinueKind {
            excluded.append(node.position..<node.endPosition)
            return .skipChildren
        }

        private func isExcluded(_ node: some SyntaxProtocol) -> Bool {
            excluded.contains { $0.contains(node.position) }
        }

        override func visit(_ node: AttributeSyntax) -> SyntaxVisitorContinueKind { exclude(node) }
        override func visit(_ node: StringLiteralExprSyntax) -> SyntaxVisitorContinueKind { exclude(node) }
        override func visit(_ node: EnumCaseDeclSyntax) -> SyntaxVisitorContinueKind { exclude(node) }
        override func visit(_ node: MacroExpansionExprSyntax) -> SyntaxVisitorContinueKind { exclude(node) }
        override func visit(_ node: MacroExpansionDeclSyntax) -> SyntaxVisitorContinueKind { exclude(node) }

        override func visit(_ node: IfConfigClauseSyntax) -> SyntaxVisitorContinueKind {
            guard let condition = node.condition else { return .visitChildren }
            if condition.trimmedDescription.contains("DEBUG") { return exclude(node) }
            excluded.append(condition.position..<condition.endPosition)
            return .visitChildren
        }

        override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
            let callee = node.calledExpression.trimmedDescription
            if MutantEnumerator.silentCalls.contains(callee) || callee.lowercased().contains("logger.") {
                return exclude(node)
            }
            return .visitChildren
        }

        // MARK: Operators

        override func visit(_ node: BinaryOperatorExprSyntax) -> SyntaxVisitorContinueKind {
            guard !isExcluded(node) else { return .skipChildren }
            let spelling = node.operator.text
            guard let (op, partner) = MutantEnumerator.binaryPartners[spelling] else { return .skipChildren }
            if op == .boundary, isZeroGuard(node) {
                skipped["zero-guard", default: 0] += 1
                return .skipChildren
            }
            if op == .arithmetic, hasIdentityRightOperand(node, spelling: spelling) {
                skipped["identity-operand", default: 0] += 1
                return .skipChildren
            }
            let operands = simpleOperands(of: Syntax(node))
            record(node.operator, op: op, original: spelling, replacement: partner,
                   site: MutationSite(operatorSpelling: spelling, lhs: operands?.lhs, rhs: operands?.rhs,
                                      parameters: parameters(around: Syntax(node))))
            return .skipChildren
        }

        override func visit(_ node: IntegerLiteralExprSyntax) -> SyntaxVisitorContinueKind {
            guard !isExcluded(node) else { return .skipChildren }
            if neighbours(of: Syntax(node)).contains(where: { MutantEnumerator.bitwiseOperators.contains(operatorText($0)) }) {
                skipped["bitwise-literal", default: 0] += 1
                return .skipChildren
            }
            let spelling = node.literal.text
            guard let value = MutantEnumerator.integerValue(spelling) else { return .skipChildren }
            let (next, overflow) = value.addingReportingOverflow(1)
            guard !overflow else { return .skipChildren }
            record(node.literal, op: .constant, original: spelling, replacement: String(next), site: comparisonSite(of: node))
            return .skipChildren
        }

        override func visit(_ node: ConditionElementSyntax) -> SyntaxVisitorContinueKind {
            guard !isExcluded(node), case .expression(let expression) = node.condition else { return .visitChildren }
            let text = expression.trimmedDescription
            record(expression, op: .negate, original: text, replacement: "!(\(text))",
                   site: MutationSite(condition: text, parameters: parameters(around: Syntax(node))))
            return .visitChildren
        }

        // MARK: Helpers

        private func record(_ node: some SyntaxProtocol, op: MutationOperator, original: String, replacement: String,
                            site: MutationSite?) {
            let start = node.positionAfterSkippingLeadingTrivia
            let end = node.endPositionBeforeTrailingTrivia
            let location = converter.location(for: start)
            found.append(Mutant(
                file: file, line: location.line, column: location.column, op: op, original: original,
                replacement: replacement, utf8Offset: start.utf8Offset, utf8Length: end.utf8Offset - start.utf8Offset,
                function: enclosingDeclaration(of: Syntax(node)), site: site))
        }

        /// The operands of `operatorNode` when its expression is exactly `lhs <operator> rhs`.
        private func simpleOperands(of operatorNode: Syntax) -> (lhs: String, rhs: String)? {
            guard let list = operatorNode.parent?.as(ExprListSyntax.self) else { return nil }
            let elements = Array(list)
            guard elements.count == 3, Syntax(elements[1]).id == operatorNode.id else { return nil }
            return (elements[0].trimmedDescription, elements[2].trimmedDescription)
        }

        /// For a literal that is one side of a simple comparison, the comparison; otherwise only the parameters.
        private func comparisonSite(of literal: IntegerLiteralExprSyntax) -> MutationSite {
            let parameters = parameters(around: Syntax(literal))
            guard let list = literal.parent?.as(ExprListSyntax.self) else { return MutationSite(parameters: parameters) }
            let elements = Array(list)
            guard elements.count == 3, let comparison = elements[1].as(BinaryOperatorExprSyntax.self),
                  let (op, _) = MutantEnumerator.binaryPartners[comparison.operator.text], op == .boundary || op == .equality
            else { return MutationSite(parameters: parameters) }
            return MutationSite(operatorSpelling: comparison.operator.text, lhs: elements[0].trimmedDescription,
                                rhs: elements[2].trimmedDescription, parameters: parameters)
        }

        /// The names the enclosing function's body uses for its parameters.
        private func parameters(around node: Syntax) -> [String] {
            var current = node.parent
            while let parent = current {
                if let function = parent.as(FunctionDeclSyntax.self) {
                    return names(function.signature.parameterClause.parameters)
                }
                if let initializer = parent.as(InitializerDeclSyntax.self) {
                    return names(initializer.signature.parameterClause.parameters)
                }
                current = parent.parent
            }
            return []
        }

        private func names(_ parameters: FunctionParameterListSyntax) -> [String] {
            parameters.map { ($0.secondName ?? $0.firstName).text }.filter { $0 != "_" }
        }

        /// The elements either side of `node` in its unfolded operator sequence.
        private func neighbours(of node: Syntax) -> [Syntax] {
            guard let list = node.parent?.as(ExprListSyntax.self) else { return [] }
            let elements = Array(list)
            guard let index = elements.firstIndex(where: { Syntax($0).id == node.id }) else { return [] }
            return [index - 1, index + 1].filter { elements.indices.contains($0) }.map { Syntax(elements[$0]) }
        }

        /// `x + 0` → `x - 0` and `x * 1` → `x / 1` cannot change a result: the right operand is the identity of
        /// both the operation and its swap. (On the left it is not: `0 - x` and `0 + x` differ.)
        private func hasIdentityRightOperand(_ node: BinaryOperatorExprSyntax, spelling: String) -> Bool {
            guard let list = Syntax(node).parent?.as(ExprListSyntax.self) else { return false }
            let elements = Array(list)
            guard let index = elements.firstIndex(where: { Syntax($0).id == Syntax(node).id }), index + 1 < elements.count
            else { return false }
            let right = elements[index + 1].trimmedDescription
            let identities: Set<String> = spelling == "+" || spelling == "-" ? ["0", "0.0"] : ["1", "1.0"]
            return identities.contains(right)
        }

        private func operatorText(_ node: Syntax) -> String {
            node.as(BinaryOperatorExprSyntax.self)?.operator.text ?? ""
        }

        /// A boundary comparison whose other operand is zero, inside an `if`/`guard`/`while` condition: at zero the
        /// strict and non-strict forms almost always give the same result (every equivalent the spike found).
        private func isZeroGuard(_ node: BinaryOperatorExprSyntax) -> Bool {
            let zero = neighbours(of: Syntax(node)).contains { neighbour in
                let text = neighbour.trimmedDescription
                return text == "0" || text == "0.0" || text == ".zero"
            }
            guard zero else { return false }
            var current = node.parent
            while let parent = current {
                if parent.is(ConditionElementSyntax.self) { return true }
                if parent.is(CodeBlockSyntax.self) || parent.is(ClosureExprSyntax.self) { return false }
                current = parent.parent
            }
            return false
        }

        private func enclosingDeclaration(of node: Syntax) -> String? {
            var current = node.parent
            while let parent = current {
                if let function = parent.as(FunctionDeclSyntax.self) {
                    return function.name.text + signatureLabels(function.signature.parameterClause.parameters)
                }
                if let initializer = parent.as(InitializerDeclSyntax.self) {
                    return "init" + signatureLabels(initializer.signature.parameterClause.parameters)
                }
                if parent.is(SubscriptDeclSyntax.self) { return "subscript" }
                if parent.is(DeinitializerDeclSyntax.self) { return "deinit" }
                if let binding = parent.as(PatternBindingSyntax.self) { return binding.pattern.trimmedDescription }
                current = parent.parent
            }
            return nil
        }

        private func signatureLabels(_ parameters: FunctionParameterListSyntax) -> String {
            "(" + parameters.map { "\($0.firstName.text):" }.joined() + ")"
        }
    }
}
