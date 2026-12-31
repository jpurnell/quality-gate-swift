import SwiftSyntax

/// Decides whether a call made inside a loop multiplies the loop's cost by the callee's.
///
/// ## Why "inside a loop" is not enough
///
/// `for file in files { audit(file) }` calls an O(n) function inside an O(n) loop, and the
/// amplifier used to report it as O(n²). It is not: `audit` scans *one file*, so the loop does
/// the whole tree's work once. The two n's are different collections — the callee's is a piece
/// of the caller's, handed over one element at a time. Against this repository that shape was
/// most of the ~960 `call-graph-amplification` notes.
///
/// The product is real only when the callee's input stays the **same size on every
/// iteration**: `for item in items { count(item, in: items) }` scans all of `items` once per
/// item. So a call scales with its loop when it passes an argument that
///
/// 1. the callee iterates (a `for`-in sequence, a `while` condition, a method called on it, or
///    a hand-off to another function in the file), and
/// 2. does not depend on anything the loop binds (its pattern, closure parameters, `$0`, or a
///    local declared in its body) — i.e. it is the same value every time round.
///
/// Both are syntactic approximations. A callee that iterates `self.items` rather than a
/// parameter is not seen, and an argument that is loop-invariant but tiny is still counted.
/// The first loses true positives the old rule found; that trade is deliberate for an
/// advisory note whose false positives outnumbered its true ones.
enum LoopScaling {

    /// One parameter of a function, as a call site sees it.
    struct Parameter: Sendable, Equatable {
        /// The argument label a caller writes, or `nil` for `_`.
        let label: String?
        /// Whether the function's cost grows with this parameter.
        let iterated: Bool
    }

    /// The parameters of `decl`, each marked with whether its body iterates it.
    ///
    /// - Parameters:
    ///   - decl: The function declaration.
    ///   - definedFunctions: Names of functions defined in the same file; handing a parameter
    ///     to one of them counts as iterating it, since that is how cost composes in the graph.
    static func parameters(of decl: FunctionDeclSyntax, definedFunctions: Set<String>) -> [Parameter] {
        let params = decl.signature.parameterClause.parameters
        let names = Set(params.map { ($0.secondName ?? $0.firstName).text })
        var iterated: Set<String> = []
        if let body = decl.body {
            let finder = IteratedNameFinder(candidates: names, definedFunctions: definedFunctions)
            finder.walk(body)
            iterated = finder.iterated
        }
        return params.map { param in
            let label = param.firstName.tokenKind == .wildcard ? nil : param.firstName.text
            let name = (param.secondName ?? param.firstName).text
            return Parameter(label: label, iterated: iterated.contains(name))
        }
    }

    /// Whether `call` passes a loop-invariant argument to a parameter the callee iterates.
    ///
    /// - Parameters:
    ///   - call: The call expression.
    ///   - overloads: The parameter lists of every function in the file with the callee's name.
    ///   - loopBindings: For each enclosing loop, outermost first, the names it binds.
    static func scales(
        _ call: FunctionCallExprSyntax,
        overloads: [[Parameter]],
        loopBindings: [Set<String>]
    ) -> Bool {
        guard !loopBindings.isEmpty else { return false }
        for parameters in overloads {
            for (argument, parameter) in matched(call.arguments, to: parameters) where parameter.iterated {
                if isInvariant(argument.expression, inAnyOf: loopBindings) { return true }
            }
        }
        return false
    }

    /// Pairs each argument with the parameter it binds to, by label, in order.
    ///
    /// A parameter whose label does not match the next argument is taken to be defaulted and
    /// skipped — the rule Swift itself applies.
    static func matched(
        _ arguments: LabeledExprListSyntax, to parameters: [Parameter]
    ) -> [(LabeledExprSyntax, Parameter)] {
        let args = Array(arguments)
        var pairs: [(LabeledExprSyntax, Parameter)] = []
        var next = 0
        for parameter in parameters where next < args.count {
            guard args[next].label?.text == parameter.label else { continue }
            pairs.append((args[next], parameter))
            next += 1
        }
        return pairs
    }

    /// Whether `expression` names something and binds nothing from at least one enclosing loop.
    ///
    /// An argument made only of literals names nothing and has a constant size, so it does not
    /// scale.
    private static func isInvariant(_ expression: ExprSyntax, inAnyOf loopBindings: [Set<String>]) -> Bool {
        let names = referencedNames(in: Syntax(expression))
        guard !names.isEmpty else { return false }
        return loopBindings.contains { names.isDisjoint(with: $0) }
    }

    /// The base names an expression refers to — `a.b.c()` refers to `a`, not to `b` or `c`.
    static func referencedNames(in node: Syntax) -> Set<String> {
        let collector = ReferencedNameCollector(viewMode: .sourceAccurate)
        collector.walk(node)
        return collector.names
    }

    /// The names a loop binds: everything declared in `nodes`, plus `$0`-style shorthand.
    static func boundNames(in nodes: [Syntax]) -> Set<String> {
        let collector = BoundNameCollector(viewMode: .sourceAccurate)
        for node in nodes { collector.walk(node) }
        return collector.names
    }
}

// MARK: - Visitors

/// Collects the base names an expression refers to.
private final class ReferencedNameCollector: SyntaxVisitor {
    var names: Set<String> = []

    override func visit(_ node: DeclReferenceExprSyntax) -> SyntaxVisitorContinueKind {
        // The `b` of `a.b` is a member name, not a reference to anything in scope.
        if let member = node.parent?.as(MemberAccessExprSyntax.self), member.declName.id == node.id {
            return .skipChildren
        }
        names.insert(node.baseName.text)
        return .skipChildren
    }
}

/// Collects every name a region of code declares, and the `$n` shorthand it uses.
private final class BoundNameCollector: SyntaxVisitor {
    var names: Set<String> = []

    override func visit(_ node: IdentifierPatternSyntax) -> SyntaxVisitorContinueKind {
        names.insert(node.identifier.text)
        return .visitChildren
    }

    override func visit(_ node: ClosureShorthandParameterSyntax) -> SyntaxVisitorContinueKind {
        names.insert(node.name.text)
        return .visitChildren
    }

    override func visit(_ node: ClosureParameterSyntax) -> SyntaxVisitorContinueKind {
        names.insert((node.secondName ?? node.firstName).text)
        return .visitChildren
    }

    override func visit(_ node: DeclReferenceExprSyntax) -> SyntaxVisitorContinueKind {
        if case .dollarIdentifier = node.baseName.tokenKind {
            names.insert(node.baseName.text)
        }
        return .visitChildren
    }
}

/// Finds which of a function's parameters its body iterates.
private final class IteratedNameFinder: SyntaxVisitor {
    let candidates: Set<String>
    let definedFunctions: Set<String>
    var iterated: Set<String> = []

    init(candidates: Set<String>, definedFunctions: Set<String>) {
        self.candidates = candidates
        self.definedFunctions = definedFunctions
        super.init(viewMode: .sourceAccurate)
    }

    private func note(_ node: some SyntaxProtocol) {
        iterated.formUnion(LoopScaling.referencedNames(in: Syntax(node)).intersection(candidates))
    }

    override func visit(_ node: ForStmtSyntax) -> SyntaxVisitorContinueKind {
        note(node.sequence)
        return .visitChildren
    }

    override func visit(_ node: WhileStmtSyntax) -> SyntaxVisitorContinueKind {
        note(node.conditions)
        return .visitChildren
    }

    override func visit(_ node: RepeatStmtSyntax) -> SyntaxVisitorContinueKind {
        note(node.condition)
        return .visitChildren
    }

    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        // `items.sorted()`, `items.contains(x)`, `items.map { … }`: a method on the parameter.
        if let member = node.calledExpression.as(MemberAccessExprSyntax.self),
           let base = member.base?.as(DeclReferenceExprSyntax.self),
           candidates.contains(base.baseName.text) {
            iterated.insert(base.baseName.text)
        }
        // `helper(items)`: handed to a function whose own cost the graph will compose.
        if let callee = node.calledExpression.as(DeclReferenceExprSyntax.self),
           definedFunctions.contains(callee.baseName.text) {
            for argument in node.arguments {
                guard let name = argument.expression.as(DeclReferenceExprSyntax.self)?.baseName.text,
                      candidates.contains(name) else { continue }
                iterated.insert(name)
            }
        }
        return .visitChildren
    }
}
