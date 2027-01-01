import Foundation
import IndexStoreInfra
import QualityGateLogging
import QualityGateCore
import SwiftParser
import SwiftSyntax

/// Scans Swift source files for syntactically unreachable code.
///
/// Detects three classes of dead code (intra-file, syntactic only):
/// - Statements following an unconditional terminator (`return`, `throw`,
///   `break`, `continue`, `fatalError`, `preconditionFailure`).
/// - Branches of constant conditions (`if false { … }`, `if true { … } else { … }`).
/// - Private / fileprivate symbols never referenced in the same file.
///
/// Cross-module dead-code analysis (public symbols, protocol witnesses) is
/// out of scope for v1 — it requires IndexStore.
///
/// ## Usage
/// ```swift
/// import QualityGateCore
///
/// let config = Configuration()
/// let auditor = UnreachableCodeAuditor()
/// let result = try await auditor.check(configuration: config)
/// ```
public struct UnreachableCodeAuditor: QualityChecker, Sendable {
    private static let logger = Logger(subsystem: "com.quality-gate", category: "UnreachableCodeAuditor")

    /// Unique identifier for this checker.
    ///
    /// The literal must stay *here*, on the declaration: `doc-generated` derives the README's
    /// checker tables by reading this initializer, and an indirection through a constant left
    /// it unable to find the declaration for a checker its registry lists — six regions failed
    /// to regenerate rather than silently dropping a row, which is the checker working.
    public let id = "unreachable"

    /// The same id at type level, for the static diagnostic builders. Derived from an instance
    /// rather than a second literal so the two cannot drift.
    static let checkerId = UnreachableCodeAuditor().id

    /// Human-readable name for display.
    public let name = "Unreachable Code Auditor"

    /// One sentence: what this checker finds. The README's description column.
    public let summary = "Dead code via SwiftSyntax + IndexStore cross-reference"

    /// The README section this checker is documented under.
    public let category = CheckerCategory.correctness

    /// What this checker's findings are about — see `CheckerKind`.
    public let kind = CheckerKind.code

    /// What this checker leaves behind — see `CheckerEffect`.
    public let effect = CheckerEffect.readOnly

    /// Analyses source without running it — safe to point at a stranger's package.
    public let executesProjectCode = false
    /// Cross-module dead-code analysis depends on the whole source tree, so the result is
    /// cacheable keyed by all Swift sources + manifests + config.
    public func cacheInputs(configuration: Configuration) -> CacheInputs? {
        SourceCacheInputs.wholeSource(
            projectRoot: configuration.resolvedProjectRoot,
            configuration: configuration
        )
    }

    /// Creates a new auditor.
    public init() {}

    /// Run the audit against `Sources/` in the current working directory.
    ///
    /// - Parameter configuration: Project configuration (excludes are honored).
    /// - Returns: A `CheckResult` with one diagnostic per finding.
    public func check(configuration: Configuration) async throws -> CheckResult {
        let cwd = configuration.resolvedProjectRoot
        return try await audit(at: cwd, configuration: configuration)
    }

    /// Audit any Swift codebase rooted at `root`.
    ///
    /// Detects the project kind (SwiftPM / Xcode / plain) and dispatches
    /// the cross-module pass accordingly. The syntactic pass always runs
    /// over every `.swift` file under `root` (recursive, with the standard
    /// build / dependency / Xcode-container skip list applied).
    ///
    /// Cross-module behavior by project kind:
    /// - **SwiftPM** — auto-builds an isolated index store under
    ///   `.build/index-build` and runs the full reachability pass.
    /// - **Xcode** — looks up an existing index store under
    ///   `~/Library/Developer/Xcode/DerivedData/`. A *missing* store is still
    ///   a `.note`: nothing was found, and nothing is claimed.
    /// - **Plain** — cross-module is skipped with a `.note`; only the
    ///   syntactic pass runs.
    ///
    /// A **stale or undateable** index is different, and no longer a note. The cross-module
    /// pass does not run and an error-severity barrier replaces the findings it would have
    /// produced — see `indexProvenance(located:)`. This reverses the previous contract, under
    /// which the gate was never failed on a stale index: an advisory line is something a
    /// reader scrolls past, and the reader who scrolls past it acts on findings computed
    /// against a program that no longer exists.
    ///
    /// The syntactic pass is unaffected in every case, because it reads the sources directly.
    ///
    /// - Parameters:
    ///   - root: Absolute URL of the project root.
    ///   - configuration: Project configuration (excludes honored).
    /// - Returns: A combined `CheckResult`.
    public func audit(at root: URL, configuration: Configuration) async throws -> CheckResult {
        let start = ContinuousClock.now
        var diagnostics: [Diagnostic] = []
        // `// LIVE:` declarations the cross-module pass made roots of the graph.
        var liveMarkers: [DiagnosticOverride] = []

        let kind = ProjectKind.detect(at: root)

        // Vendored third-party trees the project does not own are excluded from
        // both passes: `vendorPaths` entries are treated as additional excludes
        // so declaring code as vendored keeps it out of every unreachable finding.
        let effectiveExcludes = configuration.excludePatterns + configuration.vendorPaths

        // Syntactic pass — works regardless of project kind.
        let swiftFiles = SourceWalker.swiftFiles(
            under: kind.rootURL,
            excludePatterns: effectiveExcludes)
        diagnostics.append(contentsOf: syntacticDiagnostics(files: swiftFiles))

        // Cross-module pass.
        do {
            let located = try Self.locateStore(
                kind: kind, configuration: configuration, excludePatterns: effectiveExcludes)

            guard let storeInfo = located else {
                diagnostics.append(Diagnostic(
                    severity: .note,
                    message: "Cross-module pass skipped: no index store available. (For Xcode projects, build in Xcode first or set `unreachableAutoBuildXcode: true`.)",
                    ruleId: "unreachable.cross_module.skipped"
                ))
                throw SkipMarker.skipped
            }
            let located2 = storeInfo
            // A stale index reports symbols at their old line numbers; once source
            // above them shifts (e.g. an added `#if canImport` guard), those lines
            // no longer line up with the current file — `// LIVE:` markers are missed
            // and live symbols look dead. The barrier replaces the cross-module findings
            // rather than accompanying them; the syntactic pass has already run and is
            // unaffected, because it reads the sources directly.
            //
            // This was a `.note` that let the run pass. A note is advice, and the reader
            // who scrolls past it is the reader who deletes live public API on a stale
            // index's authority — which is what all but happened.
            // Asked only of a SwiftPM package: a `Tests/` tree is that layout's convention, and
            // an Xcode project's test files are wherever its scheme says they are. Answering
            // `false` for a layout this cannot read would refuse a run for a gap it invented.
            let testUnits = Self.includesTestUnits(kind: kind, store: located2.url)
            let provenance = Self.indexProvenance(located: located2, includesTestUnits: testUnits)
            guard provenance.shouldRun else {
                diagnostics.append(contentsOf: provenance.diagnostics)
                throw SkipMarker.skipped
            }
            // The store as a whole is newer than the sources. That says a build ran after the
            // last edit; it does not say which units that build wrote. Opening the session
            // takes the census that does, and the note — or a second barrier — comes from it.
            let dylib: URL
            let session: IndexStoreSession
            do {
                dylib = try Self.locateLibIndexStore()
                session = try await SharedIndexStore.session(storePath: located2.url, libPath: dylib)
            } catch {
                // The store-wide note is still true and still worth having when the session
                // that would have refined it could not be opened.
                diagnostics.append(contentsOf: provenance.diagnostics)
                throw error
            }
            let examined = Self.unitProvenance(
                located: located2, census: session.unitCensus, projectSources: swiftFiles,
                compilingTargets: Self.compilingTargets(kind: kind))
            diagnostics.append(contentsOf: examined.diagnostics)
            guard examined.shouldRun else { throw SkipMarker.skipped }
            let targetTypeByModule = Self.targetTypeByModule(kind: kind)
            let inputs = IndexStorePass.Inputs(
                rootURL: kind.rootURL,
                excludePatterns: effectiveExcludes,
                indexStorePath: located2.url,
                libIndexStoreDylib: dylib,
                targetTypeByModule: targetTypeByModule
            )
            let pass = try await IndexStorePass.runRecordingMarkers(inputs: inputs)
            diagnostics.append(contentsOf: pass.diagnostics)
            liveMarkers = pass.overrides
        } catch SkipMarker.skipped {
            Self.logger.info("Cross-module pass skipped: no index store available")
        } catch {
            Self.logger.warning("Cross-module pass failed: \(error.localizedDescription, privacy: .public)")
            diagnostics.append(Diagnostic(
                severity: .note,
                message: "Cross-module pass skipped: \(error.localizedDescription)",
                ruleId: "unreachable.cross_module.skipped"
            ))
        }

        let duration = ContinuousClock.now - start
        let hasError = diagnostics.contains { $0.severity == .error }
        return CheckResult(
            checkerId: id,
            status: hasError ? .failed : .passed,
            diagnostics: diagnostics,
            overrides: liveMarkers,
            duration: duration
        )
    }

    private enum SkipMarker: Error { case skipped }


    /// What to say about the index before reading it, and whether to read it at all.
    ///
    /// The barrier **replaces** the cross-module findings rather than accompanying them.
    /// Emitting both invites the reader to act on the findings and treat the barrier as
    /// noise, which is precisely what would have happened in the case that produced this
    /// rule: three plausible dead symbols and one advisory line about timestamps.
    ///
    /// - Parameters:
    ///   - located: The located store, carrying its measurement when it has one.
    ///   - includesTestUnits: Whether the store holds units from the package's test sources.
    ///     `nil` leaves the reachability run alone: a question nobody could answer must not
    ///     become a barrier, or a project without tests would be refused for lacking them.
    /// - Returns: The diagnostics to emit, and whether the index may be read.
    static func indexProvenance(
        located: StoreLocator.LocatedStore,
        includesTestUnits: Bool? = nil
    ) -> (diagnostics: [Diagnostic], shouldRun: Bool) {
        guard let measurement = located.measurement else {
            // An asserted store from the legacy initializer: nothing was measured, so there is
            // nothing to report. Preserves the behavior of callers that have not adopted the
            // measured path.
            return ([], !located.isStale)
        }

        switch measurement {
        case .measured(let freshness) where freshness.isStale:
            return ([freshness.staleBarrier(
                checkerId: checkerId,
                subject: "reachability",
                storeURL: located.url
            )], false)

        // Ordered after staleness deliberately: a stale index is the larger fact, and a store
        // can be both. Reporting the narrower gap first would send a reader to rebuild the
        // tests when the timestamps were the problem.
        case .measured(let freshness) where includesTestUnits == false:
            return ([freshness.testCoverageBarrier(
                checkerId: checkerId,
                subject: "reachability",
                storeURL: located.url,
                buildFailure: StoreLocator.lastTestBuildFailure.value
            )], false)

        case .measured(let freshness):
            return ([freshness.coverageNote(checkerId: checkerId)], true)

        case .noIndexUnits:
            // Worse than stale, and a different sentence. An index holding no units yields no
            // references, so *every* symbol in the package reads as unreachable — the largest
            // false-positive surface this checker has. It cannot be reported as staleness
            // because the timestamps that sentence would quote do not exist.
            return ([Diagnostic(
                severity: .error,
                message: """
                    The index store at \(located.url.path) holds no unit records, so \
                    reachability could not be determined. Read as-is it would report every \
                    symbol in the package as unreachable.
                    """,
                ruleId: "\(checkerId).index.unmeasurable",
                suggestedFix: """
                    Build the project — `swift build` — and re-run. If the store is being \
                    written to a path this checker does not read, that is a configuration \
                    fault rather than a missing build.
                    """
            )], false)

        case .noSources:
            // Nothing to be stale against; there is no reachability question to answer.
            return ([], false)
        }
    }

    /// What to say about the index once its units have been examined one by one, and whether
    /// to read it.
    ///
    /// Follows ``indexProvenance(located:includesTestUnits:)``, which judges the store as a
    /// whole and has already allowed the run. This judges it file by file.
    ///
    /// - Parameters:
    ///   - located: The located store, carrying its store-wide measurement.
    ///   - census: The session's unit census, or `nil` when the units could not be examined.
    ///   - projectSources: The files this checker reads — the project's own, after exclusions.
    ///     A source the index no longer describes is a barrier only when it is one of these.
    ///   - compilingTargets: The names of the targets that compile a file. An Xcode project
    ///     answers from its project file; anything else answers no targets, and the check it
    ///     feeds — a compiled file no build has indexed — does not apply.
    /// - Returns: The diagnostics to emit, and whether the index may be read.
    static func unitProvenance(
        located: StoreLocator.LocatedStore,
        census: IndexUnitCensus?,
        projectSources: [String],
        compilingTargets: (String) -> [String] = { _ in [] }
    ) -> (diagnostics: [Diagnostic], shouldRun: Bool) {
        guard case .measured(let freshness)? = located.measurement else {
            // An asserted store: nothing was measured before, and nothing is claimed now.
            return ([], true)
        }
        guard let census else {
            return ([freshness.coverageNote(checkerId: checkerId, census: nil)], true)
        }

        // The compiler records the path it was given and the walker the path it found;
        // only their resolved forms are comparable.
        func resolved(_ path: String) -> String {
            URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        }
        if !census.sourcesWithoutCurrentUnit.isEmpty {
            let own = Set(projectSources.map(resolved))
            let undescribed = census.sourcesWithoutCurrentUnit.filter { own.contains(resolved($0)) }
            if !undescribed.isEmpty {
                return ([census.undescribedSourcesBarrier(
                    checkerId: checkerId,
                    subject: "reachability",
                    storeURL: located.url,
                    sources: undescribed
                )], false)
            }
        }

        // Ordered after the stale barrier: a file edited since it was indexed is the more
        // specific fact, and rebuilding for it may index the rest as well.
        let indexed = Set(census.indexedSources.map(resolved))
        var unbuilt: [String: [String]] = [:]
        for source in projectSources where !indexed.contains(resolved(source)) {
            for target in compilingTargets(source) { unbuilt[target, default: []].append(source) }
        }
        if !unbuilt.isEmpty {
            return ([unbuiltTargetsBarrier(unbuilt, storeURL: located.url)], false)
        }
        return ([freshness.coverageNote(checkerId: checkerId, census: census)], true)
    }

    /// The barrier for files a target compiles that no build has indexed.
    ///
    /// An index describes what has been built, and no more. An Xcode project with an iOS app
    /// and a Mac app, of which only the iOS scheme was built since the index was last cleared,
    /// holds no unit for a Mac-only file: not a stale one, none. Nothing then records what that
    /// file calls, and everything only it calls reads as unreachable. In KEXPPower that was six
    /// live symbols, all of them called from the Mac or tvOS app.
    ///
    /// - Parameters:
    ///   - unbuilt: Target names, and the project files each compiles that have no unit.
    ///   - storeURL: The store, named so the reader can inspect it.
    /// - Returns: An error-severity diagnostic naming the targets and the first few files.
    static func unbuiltTargetsBarrier(_ unbuilt: [String: [String]], storeURL: URL) -> Diagnostic {
        let targets = unbuilt.keys.sorted()
        let files = Set(unbuilt.values.joined()).sorted()
        let shown = files.prefix(3).map { ($0 as NSString).lastPathComponent }.joined(separator: ", ")
        let more = files.count > 3 ? ", and \(files.count - 3) more" : ""
        let count = files.count == 1 ? "1 source file" : "\(files.count) source files"
        let named = targets.map { "'\($0)'" }.joined(separator: ", ")
        return Diagnostic(
            severity: .error,
            message: """
                \(count) that \(targets.count == 1 ? "the target" : "the targets") \(named) \
                \(targets.count == 1 ? "compiles have" : "compile have") never been indexed, so \
                reachability could not be determined: \(shown)\(more). The index at \
                \(storeURL.path) describes only what has been built, and whatever only these \
                files reference would be reported as unreachable.
                """,
            ruleId: "\(checkerId).index.unbuilt-targets",
            suggestedFix: """
                Build the schemes that contain \(targets.count == 1 ? "that target" : "those targets") \
                — in Xcode, or `xcodebuild -scheme <name> -destination 'generic/platform=<platform>' build` \
                — and re-run. A target nobody builds any more belongs out of the project.
                """
        )
    }

    /// Which targets compile a file, for the project kinds that say.
    ///
    /// An Xcode project or workspace answers from the project files under its root. A SwiftPM
    /// package's index is built by this checker from every target, so it has no unbuilt
    /// target to find, and a plain directory has no targets at all.
    ///
    /// - Parameter kind: The detected project kind.
    /// - Returns: A lookup from file path to target names.
    static func compilingTargets(kind: ProjectKind) -> @Sendable (String) -> [String] {
        switch kind {
        case .xcode, .xcworkspace:
            let sources = XcodeTargetSources.discover(under: kind.rootURL)
            return { sources.targets(compiling: $0) }
        case .swiftPM, .plain:
            return { _ in [] }
        }
    }

    /// Build the Xcode project / workspace via `xcodebuild` and return a
    /// freshly-located index store. Used by the v5 `--auto-build-xcode`
    /// opt-in path.
    private static func runXcodebuildAndRelocate(
        kind: ProjectKind,
        configuration: Configuration
    ) throws -> StoreLocator.LocatedStore {
        var options = StoreLocator.XcodebuildOptions.defaults(rootURL: kind.rootURL)
        if let s = configuration.xcodeScheme { options.scheme = s }
        if let d = configuration.xcodeDestination { options.destination = d }
        let store = try StoreLocator.runXcodebuild(projectKind: kind, options: options)
        return StoreLocator.LocatedStore(url: store, isStale: false)
    }

    /// Backwards-compatible alias for the v3 entry point. Prefer `audit(at:)`.
    public func auditPackage(at root: URL, configuration: Configuration) async throws -> CheckResult {
        try await audit(at: root, configuration: configuration)
    }

    /// Audit a single in-memory source string.
    ///
    /// - Parameters:
    ///   - source: The Swift source to analyze.
    ///   - fileName: A label used in diagnostics.
    ///   - configuration: Project configuration (currently unused for in-memory audits).
    /// - Returns: A `CheckResult` with the findings.
    public func auditSource(
        _ source: String,
        fileName: String,
        configuration: Configuration
    ) async throws -> CheckResult {
        let start = ContinuousClock.now
        let diagnostics = analyze(source: source, fileName: fileName)
        let duration = ContinuousClock.now - start
        return CheckResult(
            checkerId: id,
            status: diagnostics.isEmpty ? .passed : .failed,
            diagnostics: diagnostics,
            duration: duration
        )
    }

    // MARK: - Toolchain helpers

    enum ToolchainError: LocalizedError {
        case libIndexStoreNotFound
        case describeFailed(String)
        var errorDescription: String? {
            switch self {
            case .libIndexStoreNotFound:
                return "Could not locate libIndexStore.dylib via xcrun."
            case .describeFailed(let msg):
                return "swift package describe failed: \(msg)"
            }
        }
    }

    /// The index-store library, resolved the way every other index-backed checker resolves it.
    ///
    /// This was a second implementation: `xcrun --find swift`, then
    /// `usr/lib/libIndexStore.dylib`, both written in as literals. Seven other checkers —
    /// `concurrency`, `recursion`, `complexity`, `doc-coverage`, `memory-lifecycle`,
    /// `legibility` — already went through ``IndexStoreSession/findLibIndexStore()``, and this
    /// one did not, so teaching that function about Linux fixed every checker except the one
    /// whose tests were failing. The duplicate is the reason: a second copy of a resolution
    /// does not announce itself when the first is corrected.
    ///
    /// Kept as a thin adapter rather than deleted so the throwing contract and
    /// ``ToolchainError`` stay as callers expect.
    static func locateLibIndexStore() throws -> URL {
        guard let library = IndexStoreSession.findLibIndexStore() else {
            throw ToolchainError.libIndexStoreNotFound
        }
        return library
    }

    /// Returns a `module name → target type` map from `swift package
    /// describe --type json`. SwiftPM target names are also their module
    /// names, so this is a direct lookup for `IndexStorePass`.
    static func describeTargetTypes(packageRoot: URL) throws -> [String: String] {
        // SAFETY: runs swift package describe to map target types
        let result = try ProcessRunner.run(
            "/usr/bin/env",
            arguments: ["swift", "package", "--package-path", packageRoot.path, "describe", "--type", "json"],
            // `swift package` may resolve dependencies with git; a hook's GIT_DIR must not reach it.
            environment: ChildProcessEnvironment.forBuildTool
        )
        guard result.exitCode == 0 else {
            throw ToolchainError.describeFailed(result.stderr)
        }
        guard let data = result.stdout.data(using: .utf8) else {
            throw ToolchainError.describeFailed("non-UTF-8 output from swift package describe")
        }
        struct Described: Decodable {
            struct Target: Decodable { let name: String; let type: String }
            let targets: [Target]
        }
        let described = try JSONDecoder().decode(Described.self, from: data)
        return Dictionary(uniqueKeysWithValues: described.targets.map { ($0.name, $0.type) })
    }

    // MARK: - Private

    private func analyze(source: String, fileName: String) -> [Diagnostic] {
        let tree = Parser.parse(source: source)
        let converter = SourceLocationConverter(fileName: fileName, tree: tree)

        let visitor = UnreachableVisitor(fileName: fileName, converter: converter)
        visitor.walk(tree)

        var diagnostics = visitor.diagnostics
        diagnostics.append(contentsOf: visitor.unusedPrivateDiagnostics())
        return diagnostics
    }
}

// MARK: - Visitor

private final class UnreachableVisitor: SyntaxVisitor {
    let fileName: String
    let converter: SourceLocationConverter
    var diagnostics: [Diagnostic] = []

    /// Declared private/fileprivate symbol name -> (line, column) of declaration.
    private var privateDecls: [String: (Int, Int)] = [:]
    /// Names referenced anywhere in the file.
    private var references: Set<String> = []

    init(fileName: String, converter: SourceLocationConverter) {
        self.fileName = fileName
        self.converter = converter
        super.init(viewMode: .sourceAccurate)
    }

    // MARK: Post-terminator

    override func visit(_ node: CodeBlockItemListSyntax) -> SyntaxVisitorContinueKind {
        let items = Array(node)
        for (index, item) in items.enumerated() where index < items.count - 1 {
            if isTerminator(item.item) {
                let next = items[index + 1]
                let loc = next.startLocation(converter: converter)
                diagnostics.append(Diagnostic(
                    severity: .error,
                    message: "Unreachable code after terminator statement.",
                    filePath: fileName,
                    lineNumber: loc.line,
                    columnNumber: loc.column,
                    ruleId: "unreachable.after_terminator",
                    suggestedFix: "Remove the unreachable statements or restructure the control flow."
                ))
                break
            }
        }
        return .visitChildren
    }

    private func isTerminator(_ item: CodeBlockItemSyntax.Item) -> Bool {
        switch item {
        case .stmt(let stmt):
            if stmt.is(ReturnStmtSyntax.self) { return true }
            if stmt.is(ThrowStmtSyntax.self) { return true }
            if stmt.is(BreakStmtSyntax.self) { return true }
            if stmt.is(ContinueStmtSyntax.self) { return true }
            if let expr = stmt.as(ExpressionStmtSyntax.self) {
                return isNeverReturningCall(expr.expression)
            }
            return false
        case .expr(let expr):
            return isNeverReturningCall(expr)
        default:
            return false
        }
    }

    private func isNeverReturningCall(_ expr: ExprSyntax) -> Bool {
        guard let call = expr.as(FunctionCallExprSyntax.self),
              let ref = call.calledExpression.as(DeclReferenceExprSyntax.self) else {
            return false
        }
        switch ref.baseName.text {
        case "fatalError", "preconditionFailure":
            return true
        default:
            return false
        }
    }

    // MARK: Constant condition

    override func visit(_ node: IfExprSyntax) -> SyntaxVisitorContinueKind {
        guard let first = node.conditions.first?.condition,
              let lit = first.as(BooleanLiteralExprSyntax.self) else {
            return .visitChildren
        }
        let isTrue = lit.literal.tokenKind == .keyword(.true)
        if !isTrue {
            // entire then-branch is dead
            let loc = node.body.startLocation(converter: converter)
            diagnostics.append(Diagnostic(
                severity: .error,
                message: "Unreachable branch: condition is constant `false`.",
                filePath: fileName,
                lineNumber: loc.line,
                columnNumber: loc.column,
                ruleId: "unreachable.dead_branch",
                suggestedFix: "Remove the dead branch."
            ))
        } else if let elseBody = node.elseBody {
            let loc = elseBody.startLocation(converter: converter)
            diagnostics.append(Diagnostic(
                severity: .error,
                message: "Unreachable branch: `else` after constant `true` condition.",
                filePath: fileName,
                lineNumber: loc.line,
                columnNumber: loc.column,
                ruleId: "unreachable.dead_branch",
                suggestedFix: "Remove the dead else branch."
            ))
        }
        return .visitChildren
    }

    // MARK: Unused private symbols

    override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind {
        if hasPrivateModifier(node.modifiers) {
            let loc = node.name.startLocation(converter: converter)
            privateDecls[node.name.text] = (loc.line, loc.column)
        }
        return .visitChildren
    }

    override func visit(_ node: DeclReferenceExprSyntax) -> SyntaxVisitorContinueKind {
        references.insert(node.baseName.text)
        return .visitChildren
    }

    private func hasPrivateModifier(_ modifiers: DeclModifierListSyntax) -> Bool {
        for m in modifiers {
            let kind = m.name.tokenKind
            if kind == .keyword(.private) || kind == .keyword(.fileprivate) {
                return true
            }
        }
        return false
    }

    func unusedPrivateDiagnostics() -> [Diagnostic] {
        var out: [Diagnostic] = []
        for (name, loc) in privateDecls where !references.contains(name) {
            out.append(Diagnostic(
                severity: .warning,
                message: "Private symbol '\(name)' is never referenced in this file.",
                filePath: fileName,
                lineNumber: loc.0,
                columnNumber: loc.1,
                ruleId: "unreachable.unused_private",
                suggestedFix: "Remove '\(name)' or make it internal/public if it is intended for use elsewhere."
            ))
        }
        return out
    }
}

// MARK: - audit(at:configuration:) phases

extension UnreachableCodeAuditor {
    /// The syntactic pass over every source file; unreadable files are logged and skipped.
    private func syntacticDiagnostics(files: [String]) -> [Diagnostic] {
        var diagnostics: [Diagnostic] = []
        for file in files {
            let src: String
            do {
                src = try String(contentsOfFile: file, encoding: .utf8)
            } catch {
                Self.logger.warning("Skipping unreadable source file \(file, privacy: .public): \(error.localizedDescription, privacy: .public)")
                continue
            }
            diagnostics.append(contentsOf: analyze(source: src, fileName: file))
        }
        return diagnostics
    }

    /// Locates the index store, building an Xcode project or workspace first when it is
    /// missing or stale and the configuration allows it (v5).
    private static func locateStore(
        kind: ProjectKind, configuration: Configuration, excludePatterns: [String]
    ) throws -> StoreLocator.LocatedStore? {
        let located = try StoreLocator.locate(
            projectKind: kind, excludePatterns: excludePatterns, traits: configuration.traits)
        guard (located == nil || located?.isStale == true)
                && configuration.unreachableAutoBuildXcode else { return located }
        switch kind {
        case .xcode, .xcworkspace:
            return try runXcodebuildAndRelocate(kind: kind, configuration: configuration)
        case .swiftPM, .plain:
            return located
        }
    }

    /// Whether the store holds the package's test units, asked only of a SwiftPM package.
    private static func includesTestUnits(kind: ProjectKind, store: URL) -> Bool? {
        guard case .swiftPM(let pkgRoot) = kind else { return nil }
        return IndexTestCoverage.includesTestUnits(store: store, packageRoot: pkgRoot)
    }

    /// Module name → target type; empty (synthesized via heuristic) outside SwiftPM.
    private static func targetTypeByModule(kind: ProjectKind) -> [String: String] {
        guard case .swiftPM(let pkgRoot) = kind else { return [:] }
        do {
            return try describeTargetTypes(packageRoot: pkgRoot)
        } catch {
            logger.warning("SPM describe failed, falling back to empty type map: \(error.localizedDescription, privacy: .public)")
            return [:]
        }
    }
}
