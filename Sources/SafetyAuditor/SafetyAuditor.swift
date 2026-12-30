import Foundation
import IndexStoreInfra
import QualityGateLogging
import QualityGateCore
import ServerSurface
import SwiftSyntax
import SwiftParser

/// Scans Swift source files for forbidden patterns.
///
/// Forbidden patterns include:
/// - Force unwraps (`!`)
/// - Force casts (`as!`)
/// - Force try (`try!`)
/// - `fatalError()`
/// - `precondition()`
/// - `unowned`
/// - `assertionFailure()`
/// - `while true`
/// - C-style format strings (`String(format:)`, `NSString(format:)`,
///   `NSString.localizedStringWithFormat`)
///
/// ## Usage
///
/// ```swift
/// import QualityGateCore
///
/// let config = Configuration()
/// let auditor = SafetyAuditor()
/// let result = try await auditor.check(configuration: config)
/// ```
public struct SafetyAuditor: QualityChecker, Sendable {
    private static let logger = Logger(subsystem: "com.quality-gate", category: "SafetyAuditor")

    /// Unique identifier for this checker.
    public let id = "safety"

    /// Human-readable name for this checker.
    public let name = "Safety Auditor"

    /// One sentence: what this checker finds. The README's description column.
    public let summary = "Force unwraps, force casts, `try!`, `fatalError`, OWASP Mobile Top 10 security rules"

    /// The README section this checker is documented under.
    public let category = CheckerCategory.safetySecurity

    /// What this checker's findings are about — see `CheckerKind`.
    public let kind = CheckerKind.code

    /// What this checker leaves behind — see `CheckerEffect`.
    public let effect = CheckerEffect.readOnly

    /// Analyses source without running it — safe to point at a stranger's package.
    public let executesProjectCode = false
    /// Creates a new SafetyAuditor instance.
    public init() {}

    /// Declares this checker cacheable on the whole source tree.
    ///
    /// The verdict is a function of the source and of `swift package describe`, whose answer is
    /// itself a function of `Package.swift` — and the manifests are part of the fingerprint. The
    /// slowest checker in the gate, and it re-ran in full on every invocation until now.
    ///
    /// `wholeSource` is deliberately over-inclusive: over-including an input costs a cache miss,
    /// while under-including one serves a stale pass, which is the only way caching can be
    /// *wrong* rather than merely slow. The `Info.plist` files `security.ats-disabled` reads are
    /// inputs too, so they are fingerprinted with the sources.
    public func cacheInputs(configuration: Configuration) -> CacheInputs? {
        SourceCacheInputs.wholeSourceAndPropertyLists(
            projectRoot: configuration.resolvedProjectRoot,
            configuration: configuration
        )
    }

    /// Runs the safety audit over every Swift file the project owns.
    ///
    /// The walk was a hardcoded `Sources/` under the resolved root, so a force unwrap in
    /// `Plugins/`, in `Tests/`, or at the package root passed a gate that forbids force
    /// unwraps unconditionally — the same narrow-scope defect that let six deadlocks sit
    /// under `process-safety` for months. `SourceWalker` is the correction and the reason
    /// pointing at the root is safe: it refuses build output, Xcode containers and
    /// git-ignored trees, so widening the scope does not start auditing vendored code this
    /// repository does not own.
    public func check(configuration: Configuration) async throws -> CheckResult {
        let startTime = ContinuousClock.now

        let root = configuration.resolvedProjectRoot
        let scan = SourceWalker.walk(under: root, excludePatterns: configuration.excludePatterns)

        var allDiagnostics: [Diagnostic] = []
        var allOverrides: [DiagnosticOverride] = []

        // Resolved once per run: whether a trap is a defect depends on who calls the target it
        // sits in. An empty map resolves every file to `.executable`, which is the strict
        // reading — a layout we cannot determine gets the rule that assumes an end user is
        // watching.
        //
        // Parsed, not described. `swift package describe` compiles and runs the manifest and
        // resolves the whole dependency graph to do it: surveying nine third-party packages
        // that way wrote 2.7 GB into repositories nobody here owns, to answer a question about
        // four folder names. `parsingManifest` reads `Package.swift` as the Swift source it is,
        // and falls back to SwiftPM's directory convention.
        let targetTypes = TargetTypeMap.parsingManifest(packageRoot: root.path)

        let result = auditFiles(
            scan.files,
            configuration: configuration,
            targetTypes: targetTypes
        )
        allDiagnostics.append(contentsOf: result.diagnostics)
        allOverrides.append(contentsOf: result.overrides)
        if let note = Self.trapNote(counted: result.countedTraps, targetKind: "library, test or plugin") {
            allDiagnostics.append(note)
        }
        if let note = Self.xmlNote(sites: result.xmlSites, overrides: allOverrides,
                                   security: configuration.security) {
            allDiagnostics.append(note)
        }
        if let note = Self.randomnessNote(sites: result.randomnessSites, security: configuration.security) {
            allDiagnostics.append(note)
        }

        // Listeners and handlers are package-wide facts, so these rules run once the walk has
        // seen every file. See `ServerSurfaceRules`.
        let surface = Self.runServerSurface(
            facts: result.serverSurface, targets: targetTypes, configuration: configuration,
            dependencies: PackageDependencies.reading(packageRoot: root.path),
            source: { try? String(contentsOfFile: $0, encoding: .utf8) }) // silent: an unreadable file has no line to acknowledge, and the walk above already logged it
        allDiagnostics.append(contentsOf: surface.diagnostics)
        allOverrides.append(contentsOf: surface.overrides)

        // Whether a URL is requested is a package-wide fact too: the request is usually in a
        // wrapper, not in the function that built the URL. See `RequestFlowRules`.
        let requests = Self.runRequestFlow(
            facts: result.requestFlows, configuration: configuration,
            source: { SourceFileReader.read($0, checker: "safety") })
        allDiagnostics.append(contentsOf: requests.diagnostics)
        allOverrides.append(contentsOf: requests.overrides)

        // App Transport Security lives in property lists, not Swift. Same walk, same scope.
        let ats = auditPropertyLists(scan.propertyLists, configuration: configuration.security)
        allDiagnostics.append(contentsOf: ats.diagnostics)
        allOverrides.append(contentsOf: ats.overrides)

        // Emitted pass or fail. A checker that examined nothing must not print what a checker
        // that found nothing prints — and this one spent its whole life examining one directory
        // while reporting on a package.
        let plural = scan.files.count == 1 ? "" : "s"
        allDiagnostics.append(Diagnostic(
            severity: .note,
            message: "safety examined \(scan.files.count) file\(plural)"
                + (scan.exclusionClause.map { " · \($0)" } ?? ""),
            ruleId: "safety.coverage"))

        let duration = ContinuousClock.now - startTime
        // A counted trap is a note, and notes do not fail a gate — the status must follow the
        // findings that assert a defect, not the count of the ones that do not.
        let status: CheckResult.Status = allDiagnostics.contains { $0.isViolation } ? .failed : .passed

        return CheckResult(
            checkerId: id,
            status: status,
            diagnostics: allDiagnostics,
            overrides: allOverrides,
            duration: duration
        )
    }

    /// Audit a single source code string.
    ///
    /// - Parameters:
    ///   - source: The Swift source code to audit.
    ///   - fileName: The name of the file (for diagnostics).
    ///   - configuration: The project configuration.
    /// - Returns: A check result with any violations found.
    public func auditSource(
        _ source: String,
        fileName: String,
        configuration: Configuration
    ) async throws -> CheckResult {
        let startTime = ContinuousClock.now

        let result = auditSourceCode(
            source,
            fileName: fileName,
            configuration: configuration
        )
        let surface = Self.runServerSurface(
            facts: result.serverSurface, targets: TargetTypeMap(targets: []),
            configuration: configuration, includeNote: false, source: { $0 == fileName ? source : nil })
        let requests = Self.runRequestFlow(
            facts: result.requestFlows, configuration: configuration, source: { $0 == fileName ? source : nil })
        let diagnostics = result.diagnostics + surface.diagnostics + requests.diagnostics

        let duration = ContinuousClock.now - startTime
        let status: CheckResult.Status = diagnostics.contains { $0.isViolation } ? .failed : .passed

        return CheckResult(
            checkerId: id,
            status: status,
            diagnostics: diagnostics,
            overrides: result.overrides + surface.overrides + requests.overrides,
            duration: duration
        )
    }

    // MARK: - Private Implementation

    /// Audits an already-scoped list of Swift files.
    ///
    /// Takes the file list rather than a directory because deciding *which* files a run owns
    /// is `SourceWalker`'s job, and duplicating that decision here is what produced two
    /// different answers — a private enumerator that honoured `excludePatterns` but not the
    /// git-ignore rule, the default skip list, or Xcode containers. The exclusion filter that
    /// used to live here is applied by the walk, so the local `shouldExclude` / `pathMatches`
    /// pair has gone with it.
    private func auditFiles(
        _ paths: [String],
        configuration: Configuration,
        targetTypes: TargetTypeMap = TargetTypeMap(targets: [])
    ) -> AuditOutcome {
        var outcome = AuditOutcome()

        for path in paths {
            do {
                let source = try String(contentsOfFile: path, encoding: .utf8)
                let result = auditSourceCode(
                    source,
                    fileName: path,
                    configuration: configuration,
                    targetTypes: targetTypes
                )
                outcome.diagnostics.append(contentsOf: result.diagnostics)
                outcome.overrides.append(contentsOf: result.overrides)
                for (rule, n) in result.countedTraps { outcome.countedTraps[rule, default: 0] += n }
                outcome.xmlSites.add(result.xmlSites)
                outcome.serverSurface.append(contentsOf: result.serverSurface)
                outcome.requestFlows.append(contentsOf: result.requestFlows)
                outcome.randomnessSites.add(result.randomnessSites)
            } catch {
                Self.logger.warning("Skipping unreadable source file \(path, privacy: .public): \(error.localizedDescription, privacy: .public)")
                continue
            }
        }

        return outcome
    }

    /// Runs `security.ats-disabled` over each property list the walk found.
    private func auditPropertyLists(
        _ paths: [String],
        configuration: SecurityAuditorConfig
    ) -> (diagnostics: [Diagnostic], overrides: [DiagnosticOverride]) {
        var diagnostics: [Diagnostic] = []
        var overrides: [DiagnosticOverride] = []
        for path in paths {
            let data: Data
            do {
                data = try Data(contentsOf: URL(fileURLWithPath: path))
            } catch {
                // The error becomes a finding through `ATSPolicy` below as an unparseable plist
                // would — an unexamined file must not look like a clean one.
                Self.logger.warning("Could not read property list \(path, privacy: .public): \(error.localizedDescription, privacy: .public)")
                data = Data()
            }
            let result = ATSPolicy.audit(path: path, data: data, configuration: configuration)
            diagnostics.append(contentsOf: result.diagnostics)
            overrides.append(contentsOf: result.overrides)
        }
        return (diagnostics, overrides)
    }

    func auditSourceCode(
        _ source: String,
        fileName: String,
        configuration: Configuration,
        targetTypes: TargetTypeMap = TargetTypeMap(targets: [])
    ) -> AuditOutcome {
        let sourceFile = Parser.parse(source: source)
        // One converter for the file, shared by both visitors. Each construction indexes every
        // line start in the tree, so building one per visited node was O(file) per node.
        let converter = SourceLocationConverter(fileName: fileName, tree: sourceFile)

        // Run code-safety checks
        let safetyVisitor = SafetyVisitor(
            fileName: fileName,
            source: source,
            converter: converter,
            exemptionPatterns: configuration.safetyExemptions,
            trapPolicy: configuration.trapPolicy,
            targetType: targetTypes.targetType(forFile: fileName)
        )
        safetyVisitor.walk(sourceFile)

        // Run security checks
        // No exemption patterns are passed: the visitor accepts `// SECURITY:` and nothing
        // else. `safetyExemptions` used to be passed here, so a marker that excused a force
        // unwrap also excused a hard-coded secret — see `SecurityVisitor.marker`.
        let securityVisitor = SecurityVisitor(
            fileName: fileName,
            source: source,
            converter: converter,
            configuration: configuration.security,
            sourceFile: sourceFile,
            targetType: targetTypes.targetType(forFile: fileName)
        )
        securityVisitor.walk(sourceFile)

        // One more visitor over the same tree, not a second parse: the server-surface facts
        // this file contributes to the package inventory.
        let surface = Self.serverSurfaceEnabled(configuration.security)
            ? [ServerSurfaceFileFacts.collect(from: sourceFile, converter: converter, fileName: fileName)]
            : []

        // And one for what this file does with URLs, for the package-wide request join.
        let requestFlows = Self.requestFlowEnabled(configuration.security)
            ? [RequestFlowCollector.collect(from: sourceFile, converter: converter, fileName: fileName)]
            : []

        return AuditOutcome(
            diagnostics: safetyVisitor.diagnostics + securityVisitor.diagnostics,
            overrides: safetyVisitor.overrides + securityVisitor.overrides,
            countedTraps: safetyVisitor.countedTraps,
            xmlSites: securityVisitor.xmlSites,
            serverSurface: surface,
            randomnessSites: securityVisitor.randomnessSites,
            requestFlows: requestFlows
        )
    }

    /// What auditing one file, or many, produced.
    struct AuditOutcome {
        var diagnostics: [Diagnostic] = []
        var overrides: [DiagnosticOverride] = []
        var countedTraps: [String: Int] = [:]
        var xmlSites = XMLSiteCounts()
        var serverSurface: [ServerSurfaceFileFacts] = []
        var randomnessSites = RandomnessSiteCounts()
        var requestFlows: [RequestFlowFileFacts] = []
    }

    /// The `security.randomness-coverage` note (`ASeedIsNotASecret.md` §3.8): how many
    /// security-named values drew on randomness, the clock or a UUID, and what each turned out to
    /// be — including the two numbers that say where the rules stop: generators this file cannot
    /// resolve, and credential-producing functions that take their caller's generator.
    ///
    /// Emitted with zeros too, for the reason `xmlNote` is: the rules are tripwires, and
    /// *examined 0* is a different statement from silence. Not emitted when none of them runs.
    static func randomnessNote(sites: RandomnessSiteCounts, security: SecurityAuditorConfig) -> Diagnostic? {
        guard security.enabledRules.isEmpty
            || SecurityVisitor.randomnessRules.contains(where: security.enabledRules.contains) else {
            return nil
        }
        let values = sites.examined == 1 ? "value" : "values"
        let seams = sites.generatorSeams == 1 ? "function accepts" : "functions accept"
        return Diagnostic(
            severity: .note,
            message: "security examined \(sites.examined) security-named \(values) · \(sites.safe) from a safe source · "
                + "\(sites.weak) weak · \(sites.predictable) predictable · \(sites.uuid) UUID · "
                + "\(sites.unresolvedGenerator) from a generator this file cannot resolve · "
                + "\(sites.generatorSeams) credential-producing \(seams) a caller's generator",
            ruleId: "security.randomness-coverage")
    }

    /// The `security.xml-coverage` note: how many XML parse sites were examined, of which kind.
    ///
    /// Emitted with zero sites too. Both XML rules are tripwires that find nothing in the
    /// portfolio they were written for, and *examined 0* is a different statement from silence.
    /// Not emitted when neither rule runs, because then nothing was examined.
    static func xmlNote(
        sites: XMLSiteCounts,
        overrides: [DiagnosticOverride],
        security: SecurityAuditorConfig
    ) -> Diagnostic? {
        let rules: Set<String> = [XMLEntityRules.externalRule, XMLEntityRules.expansionRule]
        guard security.enabledRules.isEmpty || rules.contains(where: security.enabledRules.contains) else {
            return nil
        }
        let acknowledged = overrides.filter { rules.contains($0.ruleId) }.count
        let plural = sites.total == 1 ? "" : "s"
        return Diagnostic(
            severity: .note,
            message: "security.xml examined \(sites.total) XML parse site\(plural) · \(sites.xmlParser) XMLParser · "
                + "\(sites.xmlDocument) XMLDocument · \(sites.libxml2) libxml2 · "
                + "\(sites.configuredToLoad) configured to load external entities · \(acknowledged) acknowledged",
            ruleId: "security.xml-coverage")
    }

    /// One line stating what was counted rather than reported.
    ///
    /// A checker that examined less than everything must say so — the standing rule this
    /// project applies to `doc-lint`, `doc-code` and `gpu-safety`. Silence here would let a
    /// reader conclude a library has no traps when it has seventy, and a count that *moves* is
    /// the signal worth having.
    ///
    /// - Parameters:
    ///   - counted: Traps not reported, by rule id.
    ///   - targetKind: What kind of target they were found in, for the sentence.
    /// - Returns: The note, or `nil` when nothing was counted — a checker with nothing to say
    ///   should say nothing.
    static func trapNote(counted: [String: Int], targetKind: String) -> Diagnostic? {
        let total = counted.values.reduce(0, +)
        guard total > 0 else { return nil }
        let breakdown = counted
            .sorted { $0.value > $1.value }
            .map { "\($0.key) \($0.value)" }
            .joined(separator: ", ")
        let plural = total == 1 ? "" : "s"
        let message = "\(total) trap\(plural) in \(targetKind) code counted, not reported "
            + "(\(breakdown)). There the caller is a programmer with a stack trace, and a trap "
            + "is the documented way to report a logic failure. Set `trapPolicy: forbidden` to "
            + "report them, or `justified` to require a stated reason."
        return Diagnostic(
            severity: .note,
            message: message,
            ruleId: "safety.traps-counted"
        )
    }
}

// MARK: - Syntax Visitor

private final class SafetyVisitor: SyntaxVisitor {
    let fileName: String
    let source: String
    let exemptionPatterns: [String]
    let sourceLines: [String]
    /// Built once per file. A converter indexes every line start in the tree, so constructing
    /// one per visited node is O(file) per node — quadratic in node count.
    let converter: SourceLocationConverter
    var diagnostics: [Diagnostic] = []
    var overrides: [DiagnosticOverride] = []

    /// How traps are treated here — see ``TrapPolicy``.
    let trapPolicy: TrapPolicy
    /// The type of the target owning this file, which decides who the caller is.
    let targetType: TargetType
    /// Traps not reported, by rule id. Counted so the run can state what it did not report:
    /// "not a defect" is not the same as "not worth knowing".
    var countedTraps: [String: Int] = [:]

    init(
        fileName: String,
        source: String,
        converter: SourceLocationConverter,
        exemptionPatterns: [String],
        trapPolicy: TrapPolicy = .default,
        targetType: TargetType = .executable
    ) {
        self.fileName = fileName
        self.source = source
        self.converter = converter
        self.exemptionPatterns = exemptionPatterns
        self.sourceLines = source.lines
        self.trapPolicy = trapPolicy
        self.targetType = targetType
        super.init(viewMode: .sourceAccurate)
    }

    // MARK: - Force Unwrap Detection

    override func visit(_ node: ForceUnwrapExprSyntax) -> SyntaxVisitorContinueKind {
        let location = node.startLocation(converter: converter)
        let line = location.line

        if isExempted(line: line, ruleId: "force-unwrap") {
            return .visitChildren
        }

        diagnostics.append(Diagnostic(
            severity: .error,
            message: "Force unwrap detected. This will crash if the value is nil.",
            filePath: fileName,
            lineNumber: line,
            columnNumber: location.column,
            ruleId: "force-unwrap",
            suggestedFix: "Use optional binding (if let/guard let) or nil coalescing (??)"
        ))

        return .visitChildren
    }

    // MARK: - Force Cast Detection

    // Note: SwiftSyntax Parser produces UnresolvedAsExprSyntax, not AsExprSyntax.
    // AsExprSyntax only exists after OperatorTable.foldAll() is called.
    override func visit(_ node: UnresolvedAsExprSyntax) -> SyntaxVisitorContinueKind {
        // Check if this is a force cast (as!)
        if node.questionOrExclamationMark?.tokenKind == .exclamationMark {
            let location = node.startLocation(converter: converter)
            let line = location.line

            if isExempted(line: line, ruleId: "force-cast") {
                return .visitChildren
            }

            diagnostics.append(Diagnostic(
                severity: .error,
                message: "Force cast detected. This will crash if the cast fails.",
                filePath: fileName,
                lineNumber: line,
                columnNumber: location.column,
                ruleId: "force-cast",
                suggestedFix: "Use conditional cast (as?) with optional binding"
            ))
        }

        return .visitChildren
    }

    // MARK: - Force Try Detection

    override func visit(_ node: TryExprSyntax) -> SyntaxVisitorContinueKind {
        // Check if this is a force try (try!)
        if node.questionOrExclamationMark?.tokenKind == .exclamationMark {
            let location = node.startLocation(converter: converter)
            let line = location.line

            if isExempted(line: line, ruleId: "force-try") {
                return .visitChildren
            }

            diagnostics.append(Diagnostic(
                severity: .error,
                message: "Force try detected. This will crash if an error is thrown.",
                filePath: fileName,
                lineNumber: line,
                columnNumber: location.column,
                ruleId: "force-try",
                suggestedFix: "Use do-catch or try? for error handling"
            ))
        }

        return .visitChildren
    }

    // MARK: - Dangerous Function Calls

    /// Splitting text into lines in a way that mishandles CRLF. See `newlineSplitKind`.
    private func checkNewlineSplit(_ node: FunctionCallExprSyntax) {
        guard let kind = newlineSplitKind(node) else { return }
        let location = node.startLocation(converter: converter)
        let line = location.line

        if !isExempted(line: line, ruleId: "newline-split") {
            diagnostics.append(Diagnostic(
                severity: .error,
                message: kind.message,
                filePath: fileName,
                lineNumber: line,
                columnNumber: location.column,
                ruleId: "newline-split",
                suggestedFix: kind.suggestedFix
            ))
        }
    }

    /// C-style format string detection (handles both DeclReference and MemberAccess callees)
    private func checkFormatString(_ node: FunctionCallExprSyntax) {
        guard isCStyleFormatStringCall(node) else { return }
        let location = node.startLocation(converter: converter)
        let line = location.line

        if isExempted(line: line, ruleId: "c-style-format-string") {
            // Silenced, and recorded as silenced by `isExempted`.
        } else {
            diagnostics.append(Diagnostic(
                severity: .error,
                message: "C-style format string call detected. String(format:) bridges to the C printf ABI: %s expects a C string pointer (not Swift String) and will crash at runtime with SIGSEGV. Type errors are caught only at runtime.",
                filePath: fileName,
                lineNumber: line,
                columnNumber: location.column,
                ruleId: "c-style-format-string",
                suggestedFix: "Use string interpolation \"\\(value)\", or value.formatted(), or value.formatted(.number.precision(.fractionLength(N))) for decimal places, or String.padding(toLength:withPad:startingAt:) for column alignment. See development-guidelines/00_CORE_RULES/01_CODING_RULES.md §3.7."
            ))
        }
    }

    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        checkNewlineSplit(node)
        checkFormatString(node)

        let functionName: String

        if let identifierExpr = node.calledExpression.as(DeclReferenceExprSyntax.self) {
            functionName = identifierExpr.baseName.text
        } else {
            return .visitChildren
        }

        let location = node.startLocation(converter: converter)
        let line = location.line

        let ruleId: String
        let message: String
        let suggestedFix: String

        switch functionName {
        case "fatalError":
            ruleId = "fatal-error"
            message = "fatalError() will crash the application unconditionally."
            suggestedFix = "Throw an error instead of crashing"

        case "precondition":
            ruleId = "precondition"
            message = "precondition() will crash in release builds if the condition is false."
            suggestedFix = "Use guard with proper error handling"

        case "assertionFailure":
            ruleId = "assertion-failure"
            message = "assertionFailure() indicates a bug and crashes in debug builds."
            suggestedFix = "Log the error and handle gracefully, or throw an error"

        default:
            return .visitChildren
        }

        // The verdict is taken first so the marker is recorded only where it silenced
        // something: a trap the policy merely counts was never going to be a finding.
        let trapVerdict = trapPolicy.verdict(targetType: targetType, message: Self.messageLiteral(of: node))
        if let marker = exemptionMarker(near: line) {
            let wouldReport: Bool
            switch trapVerdict {
            case .count: wouldReport = false
            case .requireJustification: wouldReport = justification(above: line) == nil
            case .report: wouldReport = true
            }
            if wouldReport { record(marker, silencing: ruleId, at: line) }
            return .visitChildren
        }

        // Whether a trap is a defect depends on who the caller is. In an executable the caller
        // is an end user who cannot act on a crash; in a library, test or plugin the caller is
        // a programmer with a stack trace, and trapping on misuse is the language's documented
        // mechanism for a logic failure. A trap naming unfinished work reports either way.
        switch trapVerdict {
        case .count:
            countedTraps[ruleId, default: 0] += 1
            return .visitChildren

        case .requireJustification:
            if let justified = justification(above: line) {
                // The reason is whatever follows the keyword; nothing here checks it, so it
                // is judged like any other unvalidated form.
                overrides.append(.inlineMarker(
                    form: Self.justificationForm, ruleId: ruleId, filePath: fileName,
                    findingLine: line, markerLine: justified.line, comment: justified.text,
                    reportOnly: true))
                return .visitChildren
            }
            diagnostics.append(Diagnostic(
                severity: .warning,
                message: message + " Add a `// Justification:` comment stating why this trap is correct here.",
                filePath: fileName,
                lineNumber: line,
                columnNumber: location.column,
                ruleId: ruleId,
                suggestedFix: "// Justification: <why trapping is the right behaviour for this caller>"
            ))
            return .visitChildren

        case .report:
            break
        }

        diagnostics.append(Diagnostic(
            severity: .error,
            message: message,
            filePath: fileName,
            lineNumber: line,
            columnNumber: location.column,
            ruleId: ruleId,
            suggestedFix: suggestedFix
        ))

        return .visitChildren
    }

    /// The first string literal argument of a trap call, when it has one.
    ///
    /// `precondition(x != y, "Can't advance past endIndex")` → the message. Used to tell a
    /// documented contract from unfinished work.
    static func messageLiteral(of node: FunctionCallExprSyntax) -> String? {
        for argument in node.arguments {
            if let literal = argument.expression.as(StringLiteralExprSyntax.self) {
                return literal.segments.description
            }
        }
        return nil
    }

    /// The comment form that answers a trap the policy asks to be justified.
    static let justificationForm = "// Justification:"

    /// The `// Justification:` comment on the line above, if there is one.
    func justification(above line: Int) -> InlineMarker.Location? {
        guard line >= 2, line - 2 < sourceLines.count,
              sourceLines[line - 2].contains(Self.justificationForm) else { return nil }
        return InlineMarker.Location(line: line - 1, text: sourceLines[line - 2])
    }

    // MARK: - Unowned Detection

    override func visit(_ node: VariableDeclSyntax) -> SyntaxVisitorContinueKind {
        for modifier in node.modifiers {
            if modifier.name.tokenKind == .keyword(.unowned) {
                let location = modifier.startLocation(converter: converter)
                let line = location.line

                if isExempted(line: line, ruleId: "unowned") {
                    return .visitChildren
                }

                diagnostics.append(Diagnostic(
                    severity: .error,
                    message: "unowned reference will crash if accessed after the object is deallocated.",
                    filePath: fileName,
                    lineNumber: line,
                    columnNumber: location.column,
                    ruleId: "unowned",
                    suggestedFix: "Use weak reference with guard let, or justify the lifecycle guarantee with // SAFETY:"
                ))
            }
        }

        return .visitChildren
    }

    // MARK: - Infinite Loop Detection

    override func visit(_ node: WhileStmtSyntax) -> SyntaxVisitorContinueKind {
        // Check if the condition is `true`
        if let boolLiteral = node.conditions.first?.condition.as(BooleanLiteralExprSyntax.self),
           boolLiteral.literal.tokenKind == .keyword(.true) {

            let location = node.startLocation(converter: converter)
            let line = location.line

            if isExempted(line: line, ruleId: "infinite-loop") {
                return .visitChildren
            }

            diagnostics.append(Diagnostic(
                severity: .error,
                message: "while true loop may run indefinitely without a break condition.",
                filePath: fileName,
                lineNumber: line,
                columnNumber: location.column,
                ruleId: "infinite-loop",
                suggestedFix: "Add a break condition or use a different loop construct"
            ))
        }

        return .visitChildren
    }

    // MARK: - C-Style Format String Helpers

    private func isCStyleFormatStringCall(_ node: FunctionCallExprSyntax) -> Bool {
        if let ref = node.calledExpression.as(DeclReferenceExprSyntax.self),
           (ref.baseName.text == "String" || ref.baseName.text == "NSString"),
           hasFormatArgument(node) {
            return true
        }

        if let member = node.calledExpression.as(MemberAccessExprSyntax.self),
           member.declName.baseName.text == "localizedStringWithFormat",
           let base = member.base?.as(DeclReferenceExprSyntax.self),
           base.baseName.text == "NSString" {
            return true
        }

        return false
    }

    private func hasFormatArgument(_ node: FunctionCallExprSyntax) -> Bool {
        guard let first = node.arguments.first else { return false }
        return first.label?.text == "format"
    }

    /// How a call gets line-splitting wrong, if it does.
    ///
    /// Three spellings, three different wrong answers, and they are worth telling apart because
    /// the obvious fix for one of them *is* another one.
    ///
    /// `"\r\n"` is a single `Character` in Swift — one extended grapheme cluster — but only
    /// `split(separator:)` compares whole `Character`s. `components(separatedBy: String)`
    /// searches by scalar and so does find the `\n` inside a `\r\n`. And `CharacterSet.newlines`
    /// treats the `\r` and the `\n` as two separators in a row. Hence:
    ///
    /// | Written as | `"a\r\nb"` becomes |
    /// | --- | --- |
    /// | `split(separator: "\n")` | `["a\r\nb"]` — the whole document, one element |
    /// | `components(separatedBy: "\n")` | `["a\r", "b"]` — a stray return on every line |
    /// | `components(separatedBy: .newlines)` | `["a", "", "b"]` — an empty line per CRLF |
    /// | `split(whereSeparator: \.isNewline)` | `["a", "b"]` |
    ///
    /// The third is the trap that catches people fixing the first two: it looks like the
    /// Unicode-aware answer and silently doubles the line count of a Windows file, which shifts
    /// every line number reported against it.
    ///
    /// Only literal separators are matched. Resolving a variable needs type information this
    /// visitor does not have, and guessing would cost a false positive on every `split` in a
    /// codebase.
    private func newlineSplitKind(_ node: FunctionCallExprSyntax) -> NewlineSplitKind? {
        guard let member = node.calledExpression.as(MemberAccessExprSyntax.self) else {
            return nil
        }

        let separatorLabel: String
        switch member.declName.baseName.text {
        case "split": separatorLabel = "separator"
        case "components": separatorLabel = "separatedBy"
        default: return nil
        }

        guard let argument = node.arguments.first(where: { $0.label?.text == separatorLabel })
        else { return nil }

        // `components(separatedBy: .newlines)` — the plausible-looking one.
        if separatorLabel == "separatedBy",
           let set = argument.expression.as(MemberAccessExprSyntax.self),
           set.base == nil,
           ["newlines", "whitespacesAndNewlines"].contains(set.declName.baseName.text) {
            return .newlineCharacterSet
        }

        guard let literal = argument.expression.as(StringLiteralExprSyntax.self) else {
            return nil
        }

        // An escape sequence is its own segment — `"\n"` parses as the escape plus an empty
        // trailing segment — so the pieces are rejoined rather than counted. An interpolation
        // is not a segment at all, and a separator built at runtime is out of reach here.
        var literalText = ""
        for segment in literal.segments {
            guard let text = segment.as(StringSegmentSyntax.self) else { return nil }
            literalText += text.content.text
        }
        guard Self.newlineSeparators.contains(literalText) else { return nil }

        return separatorLabel == "separator" ? .characterSplit : .stringComponents
    }

    /// Separator literals that mean "a newline", in both source spellings.
    ///
    /// `content.text` is the *source* text, so an escaped newline arrives as the two characters
    /// `\` and `n`. A raw string or a multiline literal can carry the real character instead.
    private static let newlineSeparators: Set<String> = [
        #"\n"#, #"\r"#, #"\r\n"#,
        "\n", "\r", "\r\n"
    ]

    // MARK: - Exemption Checking

    /// The first configured exemption marker on the finding's line or the line above.
    ///
    /// The line above is examined first, as it always has been, so which marker is credited
    /// when both lines carry one does not change.
    private func exemptionMarker(near line: Int) -> (form: String, location: InlineMarker.Location)? {
        let linesToCheck = [line - 1, line]
            .filter { $0 >= 1 && $0 <= sourceLines.count }
        for lineNum in linesToCheck {
            let lineContent = sourceLines[lineNum - 1]
            for pattern in exemptionPatterns where lineContent.contains(pattern) {
                return (pattern, InlineMarker.Location(line: lineNum, text: lineContent))
            }
        }
        return nil
    }

    private func record(
        _ marker: (form: String, location: InlineMarker.Location), silencing ruleId: String, at line: Int
    ) {
        overrides.append(.inlineMarker(
            form: marker.form, ruleId: ruleId, filePath: fileName, findingLine: line,
            markerLine: marker.location.line, comment: marker.location.text, reportOnly: true))
    }

    /// Whether a marker silences the finding at `line` — and, when one does, records that it
    /// did.
    ///
    /// `// SAFETY:` is the most-written marker in the portfolio and was the pattern the
    /// others were made to copy when override records were removed: it returned a bare
    /// `Bool`, and a comment reading "suppresses without creating override" sat at one of its
    /// call sites. Call this only where the finding would otherwise be raised, so a marker
    /// that silences nothing leaves no record — which is how a decorative one is found.
    private func isExempted(line: Int, ruleId: String) -> Bool {
        guard let marker = exemptionMarker(near: line) else { return false }
        record(marker, silencing: ruleId, at: line)
        return true
    }
}

/// How a line-splitting call mishandles CRLF.
///
/// Separate cases because the three go wrong in three different ways, and because the tempting
/// fix for the first two is the third.
private enum NewlineSplitKind {

    /// `split(separator: "\n")` — matches whole `Character`s, and `"\r\n"` is one of them.
    case characterSplit

    /// `components(separatedBy: "\n")` — finds the `\n` inside a `\r\n` and leaves the `\r`.
    case stringComponents

    /// `components(separatedBy: .newlines)` — counts the `\r` and the `\n` as two separators.
    case newlineCharacterSet

    /// What went wrong, in terms of what the code will actually produce.
    var message: String {
        switch self {
        case .characterSplit:
            return "Text split on a newline literal. \"\\r\\n\" is a single Character in Swift — one extended grapheme cluster — and split(separator:) compares whole Characters, so it does not match. A file written on Windows comes back as ONE element containing the whole document. Nothing throws; the first symptom appears somewhere else entirely."
        case .stringComponents:
            return "Lines split on a newline literal. components(separatedBy:) searches by scalar, so it does find the \\n inside a \\r\\n — but it leaves the \\r on the end of every line. Comparisons, suffix checks and column arithmetic are then all one character out on any file written on Windows."
        case .newlineCharacterSet:
            return "Lines split on CharacterSet.newlines. The set contains both \\r and \\n, so a \\r\\n counts as two separators in a row and yields an empty element between every pair of lines — doubling the line count of a file written on Windows and shifting every line number reported against it."
        }
    }

    /// The replacement that is right for all four line endings.
    ///
    /// `.isNewline` is a property of `Character`, so a `\r\n` is one separator rather than two,
    /// and CR, LF, CRLF, NEL and the Unicode line separators all match.
    var suggestedFix: String {
        let escape = "If one specific terminator really is meant — a wire protocol that "
            + "specifies it — say so with a // SAFETY: comment."
        switch self {
        case .characterSplit:
            return "Use split(whereSeparator: \\.isNewline). " + escape
        case .stringComponents, .newlineCharacterSet:
            return "Use split(omittingEmptySubsequences: false, whereSeparator: \\.isNewline), which keeps blank lines exactly as components(separatedBy: \"\\n\") did. Do NOT reach for components(separatedBy: .newlines) — it inserts an empty element for every CRLF. " + escape
        }
    }
}
