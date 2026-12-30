import Foundation
import QualityGateCore
import SwiftSyntax
import SyntaxScope

// MARK: - Isolation context

enum IsolationContext: Equatable {
    case none
    case mainActor
    case actor(name: String)

    var isIsolated: Bool {
        switch self {
        case .none: return false
        case .mainActor, .actor: return true
        }
    }
}

// MARK: - Visitor

/// The visitor that walks one Swift source file, tracks isolation context, and applies
/// the syntactic ConcurrencyAuditor rules.
///
/// It is per-file, but not self-contained: an extension takes its isolation from the
/// type it extends, which may be declared in another file. That comes from the
/// ``IsolationTable`` built over the whole run before any file is walked.
final class ConcurrencyVisitor: SyntaxVisitor {
    let fileName: String
    let converter: SourceLocationConverter
    let sourceLines: [String]
    let firstPartyModules: Set<String>
    let allowPreconcurrencyImports: Set<String>
    let justificationKeyword: String
    /// Every type declaration in the run, for resolving what an extension extends.
    let isolationTable: IsolationTable

    private(set) var diagnostics: [Diagnostic] = []
    private(set) var overrides: [DiagnosticOverride] = []

    private let justificationValidator = JustificationValidator()
    private var seenJustifications: Set<String> = []

    /// Stack of isolation contexts, one per nested decl.
    private var isolationStack: [IsolationContext] = [.none]
    /// Stack of stored property name sets, one per nested type/extension.
    private var storedPropertyStack: [Set<String>] = []
    /// Stack of "is this enclosing type @MainActor" flags, used by deinit rule.
    private var typeIsolationStack: [IsolationContext] = []

    init(
        fileName: String,
        converter: SourceLocationConverter,
        sourceLines: [String],
        firstPartyModules: Set<String>,
        allowPreconcurrencyImports: Set<String>,
        justificationKeyword: String,
        isolationTable: IsolationTable
    ) {
        self.isolationTable = isolationTable
        self.fileName = fileName
        self.converter = converter
        self.sourceLines = sourceLines
        self.firstPartyModules = firstPartyModules
        self.allowPreconcurrencyImports = allowPreconcurrencyImports
        self.justificationKeyword = justificationKeyword
        super.init(viewMode: .sourceAccurate)
    }

    private var currentIsolation: IsolationContext { isolationStack.last ?? .none }
    private var currentTypeIsolation: IsolationContext { typeIsolationStack.last ?? .none }
    private var currentStoredProperties: Set<String> { storedPropertyStack.last ?? [] }

    // MARK: Type decls

    override func visit(_ node: ClassDeclSyntax) -> SyntaxVisitorContinueKind {
        let isolation: IsolationContext = hasMainActorAttribute(node.attributes) ? .mainActor : .none
        isolationStack.append(isolation)
        typeIsolationStack.append(isolation)
        storedPropertyStack.append(collectStoredProperties(memberBlock: node.memberBlock))

        // Rule: @unchecked Sendable on class
        checkUncheckedSendableInheritance(node.inheritanceClause, declStartLine: startLine(of: Syntax(node)))
        // Rule: Sendable class with mutable state / non-Sendable property
        if hasPlainSendableInheritance(node.inheritanceClause) {
            checkSendableClassMembers(memberBlock: node.memberBlock)
        }
        return .visitChildren
    }
    override func visitPost(_ node: ClassDeclSyntax) {
        isolationStack.removeLast()
        typeIsolationStack.removeLast()
        storedPropertyStack.removeLast()
    }

    override func visit(_ node: StructDeclSyntax) -> SyntaxVisitorContinueKind {
        let isolation: IsolationContext = hasMainActorAttribute(node.attributes) ? .mainActor : .none
        isolationStack.append(isolation)
        typeIsolationStack.append(isolation)
        storedPropertyStack.append(collectStoredProperties(memberBlock: node.memberBlock))
        checkUncheckedSendableInheritance(node.inheritanceClause, declStartLine: startLine(of: Syntax(node)))
        return .visitChildren
    }
    override func visitPost(_ node: StructDeclSyntax) {
        isolationStack.removeLast()
        typeIsolationStack.removeLast()
        storedPropertyStack.removeLast()
    }

    override func visit(_ node: EnumDeclSyntax) -> SyntaxVisitorContinueKind {
        let isolation: IsolationContext = hasMainActorAttribute(node.attributes) ? .mainActor : .none
        isolationStack.append(isolation)
        typeIsolationStack.append(isolation)
        storedPropertyStack.append([])
        return .visitChildren
    }
    override func visitPost(_ node: EnumDeclSyntax) {
        isolationStack.removeLast()
        typeIsolationStack.removeLast()
        storedPropertyStack.removeLast()
    }

    override func visit(_ node: ActorDeclSyntax) -> SyntaxVisitorContinueKind {
        let isolation = IsolationContext.actor(name: node.name.text)
        isolationStack.append(isolation)
        typeIsolationStack.append(isolation)
        storedPropertyStack.append(collectStoredProperties(memberBlock: node.memberBlock))
        return .visitChildren
    }
    override func visitPost(_ node: ActorDeclSyntax) {
        isolationStack.removeLast()
        typeIsolationStack.removeLast()
        storedPropertyStack.removeLast()
    }

    override func visit(_ node: ExtensionDeclSyntax) -> SyntaxVisitorContinueKind {
        let extended = extensionFacts(node)
        isolationStack.append(extended.isolation)
        typeIsolationStack.append(extended.isolation)
        storedPropertyStack.append(extended.storedProperties)
        checkUncheckedSendableInheritance(node.inheritanceClause, declStartLine: startLine(of: Syntax(node)))
        return .visitChildren
    }
    override func visitPost(_ node: ExtensionDeclSyntax) {
        isolationStack.removeLast()
        typeIsolationStack.removeLast()
        storedPropertyStack.removeLast()
    }

    /// The isolation an extension's members start from, and the stored properties
    /// implicit `self` can reach inside it.
    ///
    /// An extension has the isolation of the type it extends. What the extension itself
    /// says comes first; then the type's declaration, if the run can read it; and when
    /// it cannot, the extension is treated as non-isolated, which reports nothing.
    private func extensionFacts(_ node: ExtensionDeclSyntax) -> (isolation: IsolationContext, storedProperties: Set<String>) {
        let extended = isolationTable.resolve(node.extendedType, fromFile: fileName)
        if hasMainActorAttribute(node.attributes) {
            return (.mainActor, extended?.storedProperties ?? [])
        }
        // `nonisolated extension` (SE-0449).
        if node.modifiers.contains(where: { $0.name.tokenKind == .keyword(.nonisolated) }) {
            return (.none, [])
        }
        // Any attribute this visitor does not know to be harmless may name another
        // global actor, and the rules know only `MainActor`.
        if hasUnrecognisedAttribute(node.attributes) {
            return (.none, [])
        }
        if let extended, extended.isolation.isIsolated {
            return (extended.isolation, extended.storedProperties)
        }
        return (.none, [])
    }

    // MARK: Member-level decls (inherit isolation unless the member says otherwise)

    /// The isolation of a member, read from its own declaration first.
    ///
    /// 1. `@MainActor` on the member — the main actor.
    /// 2. `nonisolated` (plain or `(unsafe)`) — none.
    /// 3. `static` / `class` inside an actor — none. A static member of an actor is not
    ///    isolated to any instance; a static member of a global-actor type is isolated,
    ///    and falls through to 4.
    /// 4. Otherwise the enclosing isolation.
    private func memberIsolation(
        attributes: AttributeListSyntax,
        modifiers: DeclModifierListSyntax
    ) -> IsolationContext {
        if hasMainActorAttribute(attributes) { return .mainActor }
        if modifiers.contains(where: { $0.name.tokenKind == .keyword(.nonisolated) }) { return .none }
        if case .actor = currentIsolation,
           modifiers.contains(where: { $0.name.tokenKind == .keyword(.static) || $0.name.tokenKind == .keyword(.class) }) {
            return .none
        }
        return currentIsolation
    }

    override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind {
        isolationStack.append(memberIsolation(attributes: node.attributes, modifiers: node.modifiers))
        return .visitChildren
    }
    override func visitPost(_ node: FunctionDeclSyntax) {
        isolationStack.removeLast()
    }

    override func visit(_ node: InitializerDeclSyntax) -> SyntaxVisitorContinueKind {
        isolationStack.append(memberIsolation(attributes: node.attributes, modifiers: node.modifiers))
        return .visitChildren
    }
    override func visitPost(_ node: InitializerDeclSyntax) {
        isolationStack.removeLast()
    }

    override func visit(_ node: SubscriptDeclSyntax) -> SyntaxVisitorContinueKind {
        isolationStack.append(memberIsolation(attributes: node.attributes, modifiers: node.modifiers))
        return .visitChildren
    }
    override func visitPost(_ node: SubscriptDeclSyntax) {
        isolationStack.removeLast()
    }

    override func visit(_ node: DeinitializerDeclSyntax) -> SyntaxVisitorContinueKind {
        // The body has the deinit's isolation, not the type's: a plain or `nonisolated`
        // deinit runs wherever the last reference is dropped, an `isolated deinit` on
        // the type's actor, and a `@MainActor deinit` on the main actor.
        isolationStack.append(deinitIsolation(node, typeIsolation: currentTypeIsolation))
        // Rule: @MainActor deinit touches state. A deinit the language has isolated
        // (`isolated deinit`, or `@MainActor deinit` — SE-0371) runs on the actor, so
        // touching the type's state is what it is for and the rule does not apply.
        if currentTypeIsolation == .mainActor,
           !deinitIsIsolated(node),
           let body = node.body {
            checkDeinitTouchesState(body: body, declStartLine: startLine(of: Syntax(node)))
        }
        return .visitChildren
    }
    override func visitPost(_ node: DeinitializerDeclSyntax) {
        isolationStack.removeLast()
    }

    // cancellation-checkpoint-after-loop moved to VigilKit.CancellationScan
    // (Phase 4 extraction); ConcurrencyAuditor composes it per file.

    // MARK: Variable / accessor

    override func visit(_ node: VariableDeclSyntax) -> SyntaxVisitorContinueKind {
        // An accessor body or an initializer expression has the property's isolation:
        // `nonisolated var description: String { … }` is not main-actor code.
        isolationStack.append(memberIsolation(attributes: node.attributes, modifiers: node.modifiers))
        // Rule: nonisolated(unsafe)
        if hasNonisolatedUnsafeModifier(node.modifiers) {
            let line = startLine(of: Syntax(node))
            if isJustified(line: line, ruleId: "concurrency.nonisolated-unsafe-no-justification") {
                // Justified, and recorded as an acknowledgement by `isJustified`.
            } else {
                diagnostics.append(Diagnostic(
                    severity: .error,
                    message: "nonisolated(unsafe) requires a justification comment explaining why this is safe",
                    filePath: fileName,
                    lineNumber: line,
                    columnNumber: 1,
                    ruleId: "concurrency.nonisolated-unsafe-no-justification",
                    suggestedFix: "Add a // \(justificationKeyword) ... comment on the line directly above."
                ))
            }
        }
        return .visitChildren
    }
    override func visitPost(_ node: VariableDeclSyntax) {
        isolationStack.removeLast()
    }

    // MARK: Function call expressions (Task / DispatchQueue)

    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        // Rule: Task { ... } captures self in actor / @MainActor context.
        //
        // Also when the enclosing member is `nonisolated` but the closure hops back:
        // `Task { @MainActor in self.x = 1 }` in a member of a @MainActor type. The
        // member is not isolated; the closure says it is, and the state it touches
        // belongs to a main-actor type — a deferred body touching isolated state.
        let inIsolatedContext = currentIsolation.isIsolated
            || (currentTypeIsolation == .mainActor && closureIsMainActor(node))
        if inIsolatedContext, isTaskCall(node) {
            if let closure = node.trailingClosure {
                if taskClosureTouchesState(call: node, closure: closure, storedProperties: currentStoredProperties) {
                    let line = startLine(of: Syntax(node))
                    diagnostics.append(Diagnostic(
                        severity: .error,
                        message: "Task closure touches actor state after the enclosing call has returned; the work is deferred, and by the time it runs the state may be something else",
                        filePath: fileName,
                        lineNumber: line,
                        columnNumber: 1,
                        ruleId: "concurrency.task-captures-self-no-isolation",
                        suggestedFix: "Do the isolated work before the Task, snapshot what the Task needs into locals or a capture list, or move a multi-step sequence into one isolated method the Task awaits. Adding 'await' alone does not help: a non-detached Task inherits the actor's isolation, so awaiting a synchronous member is redundant and the compiler says so."
                    ))
                }
            }
        }
        // Rule: DispatchQueue inside actor isolation
        if currentIsolation.isIsolated, isDispatchQueueAsyncCall(node) {
            let line = startLine(of: Syntax(node))
            diagnostics.append(Diagnostic(
                severity: .error,
                message: "DispatchQueue used inside actor-isolated context; prefer await MainActor.run or stay on-actor",
                filePath: fileName,
                lineNumber: line,
                columnNumber: 1,
                ruleId: "concurrency.dispatch-queue-in-actor",
                suggestedFix: "Use await MainActor.run { ... } or refactor to remain on the actor."
            ))
        }
        return .visitChildren
    }

    // MARK: Imports

    override func visit(_ node: ImportDeclSyntax) -> SyntaxVisitorContinueKind {
        // Rule: @preconcurrency import of first-party module
        guard hasPreconcurrencyAttribute(node.attributes) else { return .visitChildren }
        guard let firstComponent = node.path.first?.name.text else { return .visitChildren }
        if firstPartyModules.contains(firstComponent),
           !allowPreconcurrencyImports.contains(firstComponent) {
            let line = startLine(of: Syntax(node))
            diagnostics.append(Diagnostic(
                severity: .error,
                message: "@preconcurrency import of first-party module '\(firstComponent)' should be removed; fix the underlying concurrency issues instead",
                filePath: fileName,
                lineNumber: line,
                columnNumber: 1,
                ruleId: "concurrency.preconcurrency-first-party-import",
                suggestedFix: "Remove the @preconcurrency attribute and resolve the strict-concurrency warnings in '\(firstComponent)'."
            ))
        }
        return .visitChildren
    }


    // MARK: - Per-rule helpers

    private func checkUncheckedSendableInheritance(_ clause: InheritanceClauseSyntax?, declStartLine: Int) {
        guard let clause else { return }
        for inherited in clause.inheritedTypes {
            let text = inherited.type.trimmedDescription
            if text.contains("@unchecked") && text.contains("Sendable") {
                if isJustified(line: declStartLine, ruleId: "concurrency.unchecked-sendable-no-justification") {
                    // Justified, and recorded as an acknowledgement by `isJustified`.
                } else {
                    diagnostics.append(Diagnostic(
                        severity: .error,
                        message: "@unchecked Sendable requires a justification comment explaining why this is safe",
                        filePath: fileName,
                        lineNumber: declStartLine,
                        columnNumber: 1,
                        ruleId: "concurrency.unchecked-sendable-no-justification",
                        suggestedFix: "Add a // \(justificationKeyword) ... comment on the line directly above."
                    ))
                }
                return
            }
        }
    }

    private func hasPlainSendableInheritance(_ clause: InheritanceClauseSyntax?) -> Bool {
        guard let clause else { return false }
        for inherited in clause.inheritedTypes {
            let text = inherited.type.trimmedDescription
            if text == "Sendable" { return true }
        }
        return false
    }

    private func checkSendableClassMembers(memberBlock: MemberBlockSyntax) {
        for member in memberBlock.members {
            guard let varDecl = member.decl.as(VariableDeclSyntax.self) else { continue }
            // Skip computed properties (have accessor block).
            for binding in varDecl.bindings {
                checkSendableClassBinding(binding, isVar: varDecl.bindingSpecifier.text == "var")
            }
        }
    }

    /// One stored binding of a Sendable class: a `var` is mutable state, a `let` of a non-`@Sendable` closure type is
    /// a non-Sendable property.
    private func checkSendableClassBinding(_ binding: PatternBindingSyntax, isVar: Bool) {
        let isStored = binding.accessorBlock == nil
        guard isStored else { return }
        guard let pattern = binding.pattern.as(IdentifierPatternSyntax.self) else { return }
        let name = pattern.identifier.text
        let line = startLine(of: Syntax(binding))

        if isVar {
            diagnostics.append(Diagnostic(
                severity: .error,
                message: "Sendable class has mutable stored property '\(name)'; declare it 'let' or use @unchecked Sendable with a justification",
                filePath: fileName,
                lineNumber: line,
                columnNumber: 1,
                ruleId: "concurrency.sendable-class-mutable-state",
                suggestedFix: "Make '\(name)' immutable, or move synchronization out of band."
            ))
            return
        }
        // let property: check if it's a non-Sendable closure type
        guard let typeAnnotation = binding.typeAnnotation,
              isNonSendableClosureType(typeAnnotation.type) else { return }
        diagnostics.append(Diagnostic(
            severity: .error,
            message: "Sendable class has stored closure property '\(name)' that is not @Sendable",
            filePath: fileName,
            lineNumber: line,
            columnNumber: 1,
            ruleId: "concurrency.sendable-class-non-sendable-property",
            suggestedFix: "Mark the closure type as @Sendable, or store a Sendable wrapper instead."
        ))
    }

    private func isNonSendableClosureType(_ type: TypeSyntax) -> Bool {
        if let attributed = type.as(AttributedTypeSyntax.self) {
            // If marked @Sendable, do not flag.
            for attr in attributed.attributes {
                if let attribute = attr.as(AttributeSyntax.self),
                   attribute.attributeName.trimmedDescription == "Sendable" {
                    return false
                }
            }
            return attributed.baseType.is(FunctionTypeSyntax.self)
        }
        return type.is(FunctionTypeSyntax.self)
    }

    private func checkDeinitTouchesState(body: CodeBlockSyntax, declStartLine: Int) {
        let propertyNames = currentStoredProperties
        guard !propertyNames.isEmpty else { return }

        // The same resolution the Task rule uses: a bare name is the property only when
        // nothing nearer binds it, and a member of another base belongs to that base.
        // A deinit has no parameters, so nothing is bound outside its body.
        let walker = StateReferenceWalker(
            storedProperties: propertyNames,
            boundOutside: [],
            selfMembers: .storedProperties,
            skipsHopsAndNestedTasks: false
        )
        walker.walk(body)
        if walker.found {
            diagnostics.append(Diagnostic(
                severity: .error,
                message: "Nonisolated deinit of a @MainActor class touches stored state; it runs on whichever thread releases the last reference, so state shared with main-actor code can race",
                filePath: fileName,
                lineNumber: declStartLine,
                columnNumber: 1,
                ruleId: "concurrency.main-actor-deinit-touches-state",
                suggestedFix: "Declare it `isolated deinit` (SE-0371; back-deployed for @MainActor). If the only access is cancelling a Task handle you can also mark the property `nonisolated(unsafe)` with a // \(justificationKeyword) comment."
            ))
        }
    }

    /// Whether a call's trailing closure is attributed `@MainActor` (`{ @MainActor in … }`).
    private func closureIsMainActor(_ call: FunctionCallExprSyntax) -> Bool {
        guard let attributes = call.trailingClosure?.signature?.attributes else { return false }
        return hasMainActorAttribute(attributes)
    }

    private func isTaskCall(_ call: FunctionCallExprSyntax) -> Bool {
        guard let ident = call.calledExpression.as(DeclReferenceExprSyntax.self) else { return false }
        return ident.baseName.text == "Task"
    }

    /// Whether a Task's closure touches the enclosing instance's state: any member
    /// through `self`, or a stored property named bare that nothing nearer binds.
    ///
    /// The names bound outside the closure body — its own capture list and parameters,
    /// and every local visible at the call — are resolved before the name match, so a
    /// value that merely shares a property's spelling is not reported.
    private func taskClosureTouchesState(
        call: FunctionCallExprSyntax,
        closure: ClosureExprSyntax,
        storedProperties: Set<String>
    ) -> Bool {
        let boundOutside = visibleBindings(at: call).union(boundNames(of: closure))
        let walker = StateReferenceWalker(
            storedProperties: storedProperties,
            boundOutside: boundOutside,
            selfMembers: .all,
            skipsHopsAndNestedTasks: true
        )
        walker.walk(closure.statements)
        return walker.found
    }

    private func isDispatchQueueAsyncCall(_ call: FunctionCallExprSyntax) -> Bool {
        // Match `DispatchQueue.<chain>.async { }` or .sync { }
        guard let member = call.calledExpression.as(MemberAccessExprSyntax.self) else { return false }
        let methodName = member.declName.baseName.text
        guard methodName == "async" || methodName == "sync" || methodName == "asyncAfter" else { return false }
        return receiverChainRootsAtDispatchQueue(member.base)
    }

    /// Walks back through a receiver chain (`.main`, `.global()`, `DispatchQueue(label:)`) to find `DispatchQueue` at
    /// the root.
    private func receiverChainRootsAtDispatchQueue(_ base: ExprSyntax?) -> Bool {
        var current: ExprSyntax? = base
        while let expr = current {
            if isDispatchQueueReference(expr) { return true }
            if let inner = expr.as(MemberAccessExprSyntax.self) {
                current = inner.base
                continue
            }
            guard let funcCall = expr.as(FunctionCallExprSyntax.self) else { return false }
            if let calleeMember = funcCall.calledExpression.as(MemberAccessExprSyntax.self) {
                current = calleeMember.base
                continue
            }
            return isDispatchQueueReference(funcCall.calledExpression)
        }
        return false
    }

    private func isDispatchQueueReference(_ expr: ExprSyntax) -> Bool {
        expr.as(DeclReferenceExprSyntax.self)?.baseName.text == "DispatchQueue"
    }

    // MARK: - Source-level helpers

    private func startLine(of node: Syntax) -> Int {
        node.startLocation(converter: converter).line
    }

    /// Whether a justification comment answers the rule at `line` — and, when one that
    /// passes validation does, records the acknowledgement.
    ///
    /// A justification that fails validation still answers the rule, but it raises a
    /// `justification.*` finding of its own, so nothing has been silenced and nothing is
    /// recorded. One that passes used to leave no trace at all: a comment at each call site
    /// read "suppress without override record".
    private func isJustified(line: Int, ruleId: String) -> Bool {
        if let trimmed = inlineJustification(line: line) {
            if emitQualityDiagnosticsIfNeeded(justificationText: trimmed, line: line) {
                recordAcknowledgement(ruleId: ruleId, line: line, markerLine: line, comment: trimmed)
            }
            return true
        }
        if let prev = justificationAbove(line: line) {
            if emitQualityDiagnosticsIfNeeded(justificationText: prev, line: line) {
                recordAcknowledgement(ruleId: ruleId, line: line, markerLine: line - 1, comment: prev)
            }
            return true
        }
        return false
    }

    /// The trimmed text of a trailing `//` comment on `line` that carries the justification keyword, or `nil`.
    private func inlineJustification(line: Int) -> String? {
        let zeroIndexed = line - 1
        guard zeroIndexed >= 0 && zeroIndexed < sourceLines.count else { return nil }
        let lineText = sourceLines[zeroIndexed]
        guard let commentRange = lineText.range(of: "//") else { return nil }
        let commentText = String(lineText[commentRange.upperBound...])
        guard commentText.contains(justificationKeyword) else { return nil }
        return commentText.trimmingCharacters(in: .whitespaces)
    }

    /// The trimmed line above `line` when it is a `//` comment carrying the justification keyword, or `nil`.
    private func justificationAbove(line: Int) -> String? {
        let aboveIndex = line - 2
        guard aboveIndex >= 0 && aboveIndex < sourceLines.count else { return nil }
        let prev = sourceLines[aboveIndex].trimmingCharacters(in: .whitespaces)
        guard prev.hasPrefix("//") && prev.contains(justificationKeyword) else { return nil }
        return prev
    }

    private func recordAcknowledgement(ruleId: String, line: Int, markerLine: Int, comment: String) {
        overrides.append(.inlineMarker(
            form: "// \(justificationKeyword)", ruleId: ruleId, filePath: fileName,
            findingLine: line, markerLine: markerLine,
            comment: InlineMarker.reason(in: comment, after: justificationKeyword),
            validatedBy: SuppressionRecord.enforcedValidator, reportOnly: true))
    }

    /// Validates a justification, raising a finding when it fails.
    ///
    /// - Returns: `true` when the justification passed.
    private func emitQualityDiagnosticsIfNeeded(justificationText: String, line: Int) -> Bool {
        let result = justificationValidator.validateForDuplicates(
            justificationText,
            seen: &seenJustifications,
            keyword: justificationKeyword
        )
        switch result {
        case .valid:
            return true
        case .tooShort(let wordCount):
            diagnostics.append(Diagnostic(
                severity: .error,
                message: "Justification is too short (\(wordCount) words); provide at least 8 words explaining why this is safe",
                filePath: fileName,
                lineNumber: line,
                columnNumber: 1,
                ruleId: "justification.too-short",
                suggestedFix: "Expand the justification to describe the synchronization mechanism or safety reasoning."
            ))
        case .generic(let matchedPhrase):
            diagnostics.append(Diagnostic(
                severity: .error,
                message: "Justification matches known generic phrase '\(matchedPhrase)'; provide a substantive explanation",
                filePath: fileName,
                lineNumber: line,
                columnNumber: 1,
                ruleId: "justification.generic",
                suggestedFix: "Replace with a specific explanation of why this code is safe (e.g., synchronization strategy, immutability proof)."
            ))
        case .duplicate:
            diagnostics.append(Diagnostic(
                severity: .warning,
                message: "Duplicate justification text; each override should have a unique, site-specific explanation",
                filePath: fileName,
                lineNumber: line,
                columnNumber: 1,
                ruleId: "justification.duplicate",
                suggestedFix: "Write a justification specific to this particular usage site."
            ))
        }
        return false
    }
}

// MARK: - Standalone helpers

func hasMainActorAttribute(_ attributes: AttributeListSyntax) -> Bool {
    for element in attributes {
        if let attribute = element.as(AttributeSyntax.self),
           attribute.attributeName.trimmedDescription == "MainActor" {
            return true
        }
    }
    return false
}

/// Whether a deinit carries its own isolation: the `isolated` modifier, or a
/// `@MainActor` attribute on the deinit itself (SE-0371's two spellings).
///
/// Read from the declaration's modifier and attribute lists, never from text, so
/// the word in a comment or a string is not the modifier.
func deinitIsIsolated(_ node: DeinitializerDeclSyntax) -> Bool {
    if node.modifiers.contains(where: { $0.name.tokenKind == .keyword(.isolated) }) {
        return true
    }
    return hasMainActorAttribute(node.attributes)
}

/// The isolation a deinit's body runs with.
///
/// `@MainActor deinit` names its actor; `isolated deinit` takes the enclosing type's;
/// anything else is nonisolated, whatever the type is.
func deinitIsolation(_ node: DeinitializerDeclSyntax, typeIsolation: IsolationContext) -> IsolationContext {
    if hasMainActorAttribute(node.attributes) { return .mainActor }
    if node.modifiers.contains(where: { $0.name.tokenKind == .keyword(.isolated) }) {
        return typeIsolation
    }
    return .none
}

/// `self`, `self?`, `self!` or `(self)` — the receiver is the enclosing instance
/// however it was captured and however it was unwrapped.
func isSelfReference(_ expr: ExprSyntax) -> Bool {
    if let reference = expr.as(DeclReferenceExprSyntax.self) {
        return reference.baseName.tokenKind == .keyword(.self)
    }
    if let chain = expr.as(OptionalChainingExprSyntax.self) {
        return isSelfReference(chain.expression)
    }
    if let unwrap = expr.as(ForceUnwrapExprSyntax.self) {
        return isSelfReference(unwrap.expression)
    }
    if let tuple = expr.as(TupleExprSyntax.self),
       tuple.elements.count == 1,
       let only = tuple.elements.first,
       only.label == nil {
        return isSelfReference(only.expression)
    }
    return false
}

/// Whether an attribute list carries anything other than attributes known to say
/// nothing about isolation. Conditional attributes count as unrecognised.
func hasUnrecognisedAttribute(_ attributes: AttributeListSyntax) -> Bool {
    let harmless: Set<String> = ["available", "objc", "nonobjc", "_spi", "_documentation", "preconcurrency"]
    for element in attributes {
        guard let attribute = element.as(AttributeSyntax.self) else { return true }
        if !harmless.contains(attribute.attributeName.trimmedDescription) { return true }
    }
    return false
}

func hasPreconcurrencyAttribute(_ attributes: AttributeListSyntax) -> Bool {
    for element in attributes {
        if let attribute = element.as(AttributeSyntax.self),
           attribute.attributeName.trimmedDescription == "preconcurrency" {
            return true
        }
    }
    return false
}

func hasNonisolatedUnsafeModifier(_ modifiers: DeclModifierListSyntax) -> Bool {
    for modifier in modifiers {
        if modifier.name.text == "nonisolated",
           let detail = modifier.detail,
           detail.detail.text == "unsafe" {
            return true
        }
    }
    return false
}

func collectStoredProperties(memberBlock: MemberBlockSyntax) -> Set<String> {
    var names: Set<String> = []
    for member in memberBlock.members {
        guard let varDecl = member.decl.as(VariableDeclSyntax.self) else { continue }
        // Skip static
        let isStatic = varDecl.modifiers.contains { $0.name.text == "static" }
        if isStatic { continue }
        // Skip nonisolated. A property declared outside the type's isolation is not
        // isolated state, so a deinit touching it cannot trap — and counting it as
        // isolated made two rules contradict each other: `task-no-deinit` asks for a
        // deinit that cancels a stored Task, while `main-actor-deinit-touches-state`
        // forbids a deinit that reads isolated state. `nonisolated(unsafe)` is the
        // declaration that resolves the pair, and it was being ignored here.
        let isNonisolated = varDecl.modifiers.contains { $0.name.text == "nonisolated" }
        if isNonisolated { continue }
        for binding in varDecl.bindings {
            let isStored = binding.accessorBlock == nil
            guard isStored else { continue }
            if let pattern = binding.pattern.as(IdentifierPatternSyntax.self) {
                names.insert(pattern.identifier.text)
            }
        }
    }
    return names
}
