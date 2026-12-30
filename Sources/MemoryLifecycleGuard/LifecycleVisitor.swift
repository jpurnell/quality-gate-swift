import Foundation
import QualityGateCore
import SwiftSyntax

/// SwiftSyntax visitor that detects memory lifecycle issues in Swift classes.
///
/// Scans class declarations for:
/// - Stored `Task` properties without a `deinit` (`lifecycle-task-no-deinit`)
/// - Stored `Task` properties with a `deinit` that omits `.cancel()` (`lifecycle-task-no-cancel`)
/// - Strong stored delegate/parent/owner properties (`lifecycle-strong-delegate`)
///
/// Actor declarations are exempt from all rules since actors manage
/// their own isolation and lifecycle.
final class LifecycleVisitor: SyntaxVisitor {
    /// File path used in emitted diagnostics.
    let filePath: String
    /// Original source text, split into lines for comment scanning.
    let sourceLines: [String]
    /// Source location converter for accurate line numbers.
    let converter: SourceLocationConverter
    /// Configuration controlling delegate patterns and exemptions.
    let config: MemoryLifecycleConfig

    /// Collected diagnostics from the walk.
    private(set) var diagnostics: [Diagnostic] = []

    /// Task property info collected for Pass 2 consumption.
    private(set) var taskPropertyInfos: [LifecycleIndexPass.TaskPropertyInfo] = []
    /// Delegate property info collected for Pass 2 consumption.
    private(set) var delegatePropertyInfos: [LifecycleIndexPass.DelegatePropertyInfo] = [] // lifecycle:exempt
    /// Stream creation sites collected for Pass 2 consumption.
    private(set) var streamCreationInfos: [LifecycleIndexPass.StreamCreationInfo] = []

    /// Creates a new lifecycle visitor.
    ///
    /// - Parameters:
    ///   - filePath: The file path for diagnostic messages.
    ///   - source: The full source text of the file.
    ///   - config: The memory lifecycle configuration.
    ///   - tree: The parsed syntax tree (used for SourceLocationConverter).
    init(filePath: String, source: String, config: MemoryLifecycleConfig, tree: SourceFileSyntax) {
        self.filePath = filePath
        self.sourceLines = source.lines
        self.converter = SourceLocationConverter(fileName: filePath, tree: tree)
        self.config = config
        super.init(viewMode: .sourceAccurate)
    }

    // MARK: - Class Declarations

    /// A stored `Task` property: its name, its line, and whether it is optional.
    private typealias TaskProperty = (name: String, line: Int, isOptional: Bool)

    override func visit(_ node: ClassDeclSyntax) -> SyntaxVisitorContinueKind {
        let members = node.memberBlock.members

        // Collect stored Task properties (not exempt)
        var taskProperties: [TaskProperty] = []
        // Track deinit presence and body text
        var hasDeinit = false
        var deinitBodyText: String?

        for member in members {
            // Check for deinit
            if let deinitDecl = member.decl.as(DeinitializerDeclSyntax.self) {
                hasDeinit = true
                deinitBodyText = deinitDecl.body?.description
            }

            // Check for variable declarations
            guard let varDecl = member.decl.as(VariableDeclSyntax.self) else { continue }

            // Skip static properties
            let isStatic = varDecl.modifiers.contains { $0.name.text == "static" }
            guard !isStatic else { continue }

            taskProperties += inspectStoredProperties(of: varDecl, in: node)
        }

        // Emit Task lifecycle diagnostics
        reportTaskLifecycle(taskProperties, hasDeinit: hasDeinit, deinitBodyText: deinitBodyText, in: node)

        return .visitChildren
    }

    /// Records the stored `Task` and delegate-pattern properties `varDecl` declares, reporting
    /// a strong delegate, and returns its `Task` properties.
    private func inspectStoredProperties(of varDecl: VariableDeclSyntax, in node: ClassDeclSyntax) -> [TaskProperty] {
        var taskProperties: [TaskProperty] = []
        let hasWeak = varDecl.modifiers.contains { $0.name.text == "weak" }
        let hasUnowned = varDecl.modifiers.contains { $0.name.text == "unowned" }

        for binding in varDecl.bindings {
            // Only stored properties (no accessor block)
            guard binding.accessorBlock == nil else { continue }

            guard let pattern = binding.pattern.as(IdentifierPatternSyntax.self) else {
                continue
            }
            let propertyName = pattern.identifier.text
            let line = startLine(of: Syntax(varDecl))

            // Check for lifecycle:exempt comment
            guard !isLifecycleExempt(varDecl) else { continue }

            // Check for Task type
            if let task = taskProperty(binding, named: propertyName, line: line, in: node) {
                taskProperties.append(task)
            }

            // Check for strong delegate pattern
            checkDelegate(propertyName, line: line, hasWeak: hasWeak, hasUnowned: hasUnowned, in: node)
        }
        return taskProperties
    }

    /// The binding as a stored `Task` property, recorded for Pass 2; `nil` if it is not one.
    private func taskProperty(
        _ binding: PatternBindingSyntax, named propertyName: String, line: Int, in node: ClassDeclSyntax
    ) -> TaskProperty? {
        guard let typeAnnotation = binding.typeAnnotation else { return nil }
        let typeText = typeAnnotation.type.trimmedDescription
        guard isTaskType(typeText) else { return nil }
        taskPropertyInfos.append(LifecycleIndexPass.TaskPropertyInfo(
            typeName: node.name.text,
            propertyName: propertyName,
            filePath: filePath,
            line: line
        ))
        return (name: propertyName, line: line, isOptional: isOptionalType(typeAnnotation.type))
    }

    /// Records a property whose name matches a delegate pattern, and reports it if it is strong.
    private func checkDelegate(
        _ propertyName: String, line: Int, hasWeak: Bool, hasUnowned: Bool, in node: ClassDeclSyntax
    ) {
        let loweredName = propertyName.lowercased()
        let matchesPattern = config.delegatePatterns.contains { pattern in
            loweredName.contains(pattern.lowercased())
        }
        if matchesPattern {
            delegatePropertyInfos.append(LifecycleIndexPass.DelegatePropertyInfo(
                typeName: node.name.text,
                propertyName: propertyName,
                isWeak: hasWeak,
                filePath: filePath,
                line: line
            ))
        }
        if matchesPattern && !hasWeak && !hasUnowned {
            diagnostics.append(Diagnostic(
                severity: .warning,
                message: "Stored property '\(propertyName)' matches delegate pattern and is not weak or unowned; this may cause a retain cycle",
                filePath: filePath,
                lineNumber: line,
                columnNumber: 1,
                ruleId: "lifecycle-strong-delegate",
                suggestedFix: "Add 'weak' or 'unowned' modifier to '\(propertyName)'."
            ))
        }
    }

    /// `lifecycle-task-no-deinit` and `lifecycle-task-no-cancel` for a class's `Task` properties.
    private func reportTaskLifecycle(
        _ taskProperties: [TaskProperty], hasDeinit: Bool, deinitBodyText: String?, in node: ClassDeclSyntax
    ) {
        guard !taskProperties.isEmpty else { return }
        guard hasDeinit else {
            reportMissingDeinit(taskProperties, in: node)
            return
        }
        // lifecycle-task-no-cancel: deinit exists but doesn't call cancel()
        guard let bodyText = deinitBodyText, !bodyText.contains("cancel()") else { return }
        for prop in taskProperties {
            diagnostics.append(Diagnostic(
                severity: .warning,
                message: "Class has stored Task property '\(prop.name)' but deinit does not call cancel(); the task may outlive the object",
                filePath: filePath,
                lineNumber: prop.line,
                columnNumber: 1,
                ruleId: "lifecycle-task-no-cancel",
                suggestedFix: "Add \(prop.name)?.cancel() or \(prop.name).cancel() to deinit."
            ))
        }
    }

    /// lifecycle-task-no-deinit
    ///
    /// On a @MainActor class a plain deinit that cancels the handle is what
    /// `concurrency.main-actor-deinit-touches-state` reports, so the advice
    /// names the deinit that both checkers accept.
    private func reportMissingDeinit(_ taskProperties: [TaskProperty], in node: ClassDeclSyntax) {
        let isMainActor = hasMainActorAttribute(node.attributes)
        for prop in taskProperties {
            let suggestedFix: String
            if isMainActor {
                let call = prop.isOptional ? "\(prop.name)?.cancel()" : "\(prop.name).cancel()"
                suggestedFix = "Add an `isolated deinit` that calls \(call)."
            } else {
                suggestedFix = "Add a deinit that calls \(prop.name).cancel()."
            }
            diagnostics.append(Diagnostic(
                severity: .warning,
                message: "Class has stored Task property '\(prop.name)' but no deinit to cancel it; this may leak the task",
                filePath: filePath,
                lineNumber: prop.line,
                columnNumber: 1,
                ruleId: "lifecycle-task-no-deinit",
                suggestedFix: suggestedFix
            ))
        }
    }

    // MARK: - Actor Declarations (exempt)

    override func visit(_ node: ActorDeclSyntax) -> SyntaxVisitorContinueKind {
        return .skipChildren
    }

    // MARK: - Unbounded AsyncStream Detection

    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        checkUnboundedStream(node)
        return .visitChildren
    }

    /// Detects `AsyncStream.makeStream()` or `AsyncThrowingStream.makeStream()`
    /// calls without an explicit `bufferingPolicy` argument. These create
    /// unbounded buffers that can grow indefinitely if the producer outpaces
    /// the consumer.
    private func checkUnboundedStream(_ node: FunctionCallExprSyntax) {
        let calleeText = node.calledExpression.trimmedDescription

        // Match: AsyncStream<T>.makeStream(...) or AsyncThrowingStream<T>.makeStream(...)
        let isStreamMakeStream = (calleeText.hasPrefix("AsyncStream") || calleeText.hasPrefix("AsyncThrowingStream"))
            && calleeText.contains("makeStream")

        // Match: AsyncStream<T>(...) or AsyncThrowingStream<T>(...) init with continuation closure
        let isStreamInit = (calleeText.hasPrefix("AsyncStream<") || calleeText.hasPrefix("AsyncThrowingStream<"))
            && !calleeText.contains("makeStream")
            && !calleeText.contains(".")

        guard isStreamMakeStream || isStreamInit else { return }

        // Check if bufferingPolicy is specified
        let hasBufferingPolicy = node.arguments.contains { arg in
            arg.label?.text == "bufferingPolicy"
        }
        guard !hasBufferingPolicy else { return }

        // Check for lifecycle:exempt on the same line
        let line = startLine(of: Syntax(node))
        let zeroIndexed = line - 1
        if zeroIndexed >= 0, zeroIndexed < sourceLines.count,
           sourceLines[zeroIndexed].contains("lifecycle:exempt") {
            return
        }

        streamCreationInfos.append(LifecycleIndexPass.StreamCreationInfo(
            variableName: nil,
            filePath: filePath,
            line: line
        ))

        diagnostics.append(Diagnostic(
            severity: .warning,
            message: "AsyncStream created without explicit bufferingPolicy; defaults to .unbounded which can cause memory growth if producer outpaces consumer",
            filePath: filePath,
            lineNumber: line,
            columnNumber: 1,
            ruleId: "lifecycle-unbounded-stream",
            suggestedFix: "Add bufferingPolicy: .bufferingNewest(1) (or .bufferingOldest(N)) to cap memory usage."
        ))
    }

    // MARK: - Loop Memory Rules

    override func visit(_ node: ForStmtSyntax) -> SyntaxVisitorContinueKind {
        checkLoopBody(node.body, loopNode: Syntax(node))
        return .visitChildren
    }

    override func visit(_ node: WhileStmtSyntax) -> SyntaxVisitorContinueKind {
        checkLoopBody(node.body, loopNode: Syntax(node))
        return .visitChildren
    }

    /// Checks a loop body for array growth and missing autoreleasepool patterns.
    private func checkLoopBody(_ body: CodeBlockSyntax, loopNode: Syntax) {
        guard !isLoopExempt(loopNode) else { return }
        let bodyText = body.description

        // Rule: lifecycle-missing-autoreleasepool
        let hasAutoreleasepool = bodyText.contains("autoreleasepool")
        if !hasAutoreleasepool {
            for typeName in config.heavyFrameworkTypes {
                if bodyText.contains(typeName + "(") {
                    let line = startLine(of: loopNode)
                    diagnostics.append(Diagnostic(
                        severity: .warning,
                        message: "Loop creates '\(typeName)' objects without autoreleasepool; GPU/framework memory may accumulate across iterations",
                        filePath: filePath,
                        lineNumber: line,
                        columnNumber: 1,
                        ruleId: "lifecycle-missing-autoreleasepool",
                        suggestedFix: "Wrap the loop body in autoreleasepool { } to release framework objects each iteration."
                    ))
                    break
                }
            }
        }

        // Rule: lifecycle-loop-array-growth
        // Find .append( calls inside the loop body on variables that may grow unboundedly
        checkLoopArrayGrowth(body: body, loopNode: loopNode)
    }

    /// Detects arrays appended to inside a loop that have no size bound or removal.
    private func checkLoopArrayGrowth(body: CodeBlockSyntax, loopNode: Syntax) {
        let bodyText = body.description

        // Skip if the loop body contains removal/bounds logic
        let hasBoundsCheck = bodyText.contains(".removeAll(")
            || bodyText.contains(".removeFirst(")
            || bodyText.contains(".removeLast(")
            || bodyText.contains(".count >")
            || bodyText.contains(".count >=")

        guard !hasBoundsCheck else { return }

        // Look for .append( calls on identifiers that reference heavy framework types
        // We check if the append pattern co-occurs with heavy type construction
        let hasAppend = bodyText.contains(".append(")
        guard hasAppend else { return }

        let hasHeavyType = config.heavyFrameworkTypes.contains { typeName in
            bodyText.contains(typeName)
        }
        guard hasHeavyType else { return }

        // Skip if wrapped in autoreleasepool
        guard !bodyText.contains("autoreleasepool") else { return }

        let line = startLine(of: loopNode)
        diagnostics.append(Diagnostic(
            severity: .warning,
            message: "Loop appends framework objects to a collection without size bounds; this can cause unbounded memory growth",
            filePath: filePath,
            lineNumber: line,
            columnNumber: 1,
            ruleId: "lifecycle-loop-array-growth",
            suggestedFix: "Add a size cap with removal, or scope allocations within autoreleasepool."
        ))
    }

    // MARK: - Helpers

    /// Returns whether a type annotation string represents a Task type.
    ///
    /// Matches: `Task<...>`, `Task<...>?`, `Task<...>!`, `Task`,
    /// `Optional<Task<...>>`.
    /// Whether a declared type is optional (`T?`, `T!`, or `Optional<T>`), so that
    /// suggested code calls through it with the spelling that compiles.
    private func isOptionalType(_ type: TypeSyntax) -> Bool {
        if type.is(OptionalTypeSyntax.self) || type.is(ImplicitlyUnwrappedOptionalTypeSyntax.self) {
            return true
        }
        return type.trimmedDescription.hasPrefix("Optional<")
    }

    /// Whether a declaration's attribute list carries `@MainActor`.
    private func hasMainActorAttribute(_ attributes: AttributeListSyntax) -> Bool {
        attributes.contains { element in
            element.as(AttributeSyntax.self)?.attributeName.trimmedDescription == "MainActor"
        }
    }

    private func isTaskType(_ typeText: String) -> Bool {
        let trimmed = typeText.trimmingCharacters(in: .whitespaces)
        // Exact match "Task"
        if trimmed == "Task" { return true }
        // Starts with "Task<"
        if trimmed.hasPrefix("Task<") { return true }
        // Optional/IUO: ends with ? or ! after Task<...>
        let stripped = trimmed.replacingOccurrences(of: "?", with: "")
            .replacingOccurrences(of: "!", with: "")
            .trimmingCharacters(in: .whitespaces)
        if stripped == "Task" || stripped.hasPrefix("Task<") { return true }
        // Optional<Task<...>>
        if trimmed.hasPrefix("Optional<Task") { return true }
        return false
    }

    /// Checks if a variable declaration has a trailing `// lifecycle:exempt` comment.
    ///
    /// Scans the source line containing the declaration for the marker text.
    private func isLifecycleExempt(_ varDecl: VariableDeclSyntax) -> Bool {
        // Check the full text of the declaration including trivia for the exempt marker
        let fullText = varDecl.description
        if fullText.contains("lifecycle:exempt") { return true }

        // Also check the source line
        let line = startLine(of: Syntax(varDecl))
        let zeroIndexed = line - 1
        guard zeroIndexed >= 0, zeroIndexed < sourceLines.count else { return false }
        return sourceLines[zeroIndexed].contains("lifecycle:exempt")
    }

    /// Checks if a loop statement has a `// lifecycle:exempt` comment on its line
    /// or on the immediately preceding line.
    private func isLoopExempt(_ node: Syntax) -> Bool {
        let line = startLine(of: node)
        let zeroIndexed = line - 1
        guard zeroIndexed >= 0, zeroIndexed < sourceLines.count else { return false }
        if sourceLines[zeroIndexed].contains("lifecycle:exempt") { return true }
        if zeroIndexed > 0, sourceLines[zeroIndexed - 1].contains("lifecycle:exempt") { return true }
        return false
    }

    /// Returns the 1-based line number for a syntax node using the source location converter.
    private func startLine(of node: Syntax) -> Int {
        node.startLocation(converter: converter).line
    }
}
