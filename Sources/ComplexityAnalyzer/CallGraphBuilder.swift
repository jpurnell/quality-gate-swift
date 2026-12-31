import SwiftSyntax
import SwiftParser

/// Builds an intra-module call graph from Swift source code.
///
/// Walks the AST to find all function declarations and the calls between them.
/// Only tracks calls to functions defined within the same source unit.
struct CallGraphBuilder {

    /// Builds a call graph from a Swift source string.
    static func build(source: String, moduleName: String) -> CallGraph {
        let tree = Parser.parse(source: source)
        let collector = FunctionCollector(viewMode: .sourceAccurate)
        collector.walk(tree)

        let definedNames = Set(collector.functions.map(\.name))
        var parametersByName: [String: [[LoopScaling.Parameter]]] = [:]
        for function in collector.functions {
            parametersByName[function.name, default: []].append(
                LoopScaling.parameters(of: function.decl, definedFunctions: definedNames))
        }
        var edges: [CallEdge] = []

        // One converter for the file. Building it inside `CallFinder` made it one per
        // *function*, which indexes every line of the file once per declaration —
        // O(functions x file), the same class defect as the per-node construction it
        // replaced, one level up. It is the 62% of `CallGraphAmplifier.analyze` a
        // profile attributed to `SourceLocationConverter.init`.
        let converter = SourceLocationConverter(fileName: "", tree: tree)

        for function in collector.functions {
            guard let body = function.body else { continue }
            let callFinder = CallFinder(
                callerName: function.name,
                definedFunctions: definedNames,
                parametersByName: parametersByName,
                converter: converter
            )
            callFinder.walk(body)
            edges.append(contentsOf: callFinder.edges)
        }

        return CallGraph(edges: edges, definedFunctions: definedNames)
    }
}

/// Collects top-level function declarations from a source file.
private final class FunctionCollector: SyntaxVisitor {
    struct FunctionInfo {
        let name: String
        let body: CodeBlockSyntax?
        let decl: FunctionDeclSyntax
    }

    var functions: [FunctionInfo] = []

    override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind {
        let name = node.name.text
        functions.append(FunctionInfo(name: name, body: node.body, decl: node))
        return .skipChildren
    }
}

/// Finds calls to known functions within a function body.
private final class CallFinder: SyntaxVisitor {
    let callerName: String
    let definedFunctions: Set<String>
    /// Each defined function's parameter lists (one per overload), for ``LoopScaling``.
    let parametersByName: [String: [[LoopScaling.Parameter]]]
    /// Built once per file by `CallGraphBuilder.build` and shared across every
    /// `CallFinder` it creates.
    private let converter: SourceLocationConverter
    var edges: [CallEdge] = []
    /// For each enclosing loop, outermost first, the names it binds. Its count is the loop depth.
    private var loopBindings: [Set<String>] = []

    init(
        callerName: String,
        definedFunctions: Set<String>,
        parametersByName: [String: [[LoopScaling.Parameter]]],
        converter: SourceLocationConverter
    ) {
        self.callerName = callerName
        self.definedFunctions = definedFunctions
        self.parametersByName = parametersByName
        self.converter = converter
        super.init(viewMode: .sourceAccurate)
    }

    // MARK: - Loop tracking

    override func visit(_ node: ForStmtSyntax) -> SyntaxVisitorContinueKind {
        walkLoopBody(node.body, binding: [Syntax(node.pattern), Syntax(node.body)])
        return .skipChildren
    }

    override func visit(_ node: WhileStmtSyntax) -> SyntaxVisitorContinueKind {
        walkLoopBody(node.body, binding: [Syntax(node.conditions), Syntax(node.body)])
        return .skipChildren
    }

    override func visit(_ node: RepeatStmtSyntax) -> SyntaxVisitorContinueKind {
        walkLoopBody(node.body, binding: [Syntax(node.body)])
        return .skipChildren
    }

    /// Walks `body` one loop deeper, with the names `binding` declares bound by that loop.
    private func walkLoopBody(_ body: CodeBlockSyntax, binding: [Syntax]) {
        loopBindings.append(LoopScaling.boundNames(in: binding))
        for statement in body.statements { walk(statement) }
        loopBindings.removeLast()
    }

    // MARK: - Higher-order iteration as loops

    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        if let memberAccess = node.calledExpression.as(MemberAccessExprSyntax.self) {
            let methodName = memberAccess.declName.baseName.text
            let iteratingMethods: Set<String> = ["map", "flatMap", "compactMap", "filter", "forEach", "reduce"]

            if iteratingMethods.contains(methodName) {
                var closures = node.arguments.map { Syntax($0) }
                if let trailing = node.trailingClosure { closures.append(Syntax(trailing)) }
                loopBindings.append(LoopScaling.boundNames(in: closures))
                for closure in closures { walk(closure) }
                loopBindings.removeLast()
                return .skipChildren
            }
        }

        recordCallIfLocal(node)
        return .visitChildren
    }

    // MARK: - Skip nested functions

    override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind {
        .skipChildren
    }

    // MARK: - Call detection

    private func recordCallIfLocal(_ node: FunctionCallExprSyntax) {
        guard let calleeName = extractCalleeName(node) else { return }
        guard definedFunctions.contains(calleeName) else { return }

        let line = converter.location(for: node.positionAfterSkippingLeadingTrivia).line

        edges.append(CallEdge(
            caller: callerName,
            callee: calleeName,
            insideLoop: !loopBindings.isEmpty,
            line: line,
            scalesWithLoop: LoopScaling.scales(
                node, overloads: parametersByName[calleeName] ?? [], loopBindings: loopBindings)
        ))
    }

    private func extractCalleeName(_ node: FunctionCallExprSyntax) -> String? {
        if let ident = node.calledExpression.as(DeclReferenceExprSyntax.self) {
            return ident.baseName.text
        }
        return nil
    }
}
