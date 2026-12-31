import Foundation
import QualityGateLogging
import IndexStoreInfra
import QualityGateCore
import SwiftSyntax
import SwiftParser

/// Advisory-only checker that computes cognitive complexity per function.
///
/// This checker never fails a build. It reports functions above the configured
/// threshold as informational notes, and produces structured complexity data
/// for corpus integration.
public struct ComplexityAnalyzer: QualityChecker, Sendable {
    private static let logger = Logger(subsystem: "com.quality-gate", category: "ComplexityAnalyzer")

    /// Unique identifier for this checker.
    public let id = "complexity"
    /// Human-readable name shown in quality-gate output.
    public let name = "Complexity Analyzer"

    /// One sentence: what this checker finds. The README's description column.
    public let summary = "Cognitive complexity per function, call-graph amplification, cross-module amplification, O(n) pattern detection"

    /// The README section this checker is documented under.
    public let category = CheckerCategory.correctness

    /// What this checker's findings are about — see `CheckerKind`.
    public let kind = CheckerKind.code

    /// What this checker leaves behind — see `CheckerEffect`.
    public let effect = CheckerEffect.readOnly

    /// Analyses source without running it — safe to point at a stranger's package.
    public let executesProjectCode = false
    /// Cross-module complexity analysis depends on the whole source tree (its call-graph
    /// amplification spans every module), so the result is cacheable keyed by all Swift
    /// sources + the manifests. Over-inclusive by design (a re-run on any change, never a
    /// stale reuse).
    public func cacheInputs(configuration: Configuration) -> CacheInputs? {
        SourceCacheInputs.wholeSourceAndIndex(
            projectRoot: configuration.resolvedProjectRoot,
            configuration: configuration
        )
    }

    /// Creates a new complexity analyzer.
    public init() {}

    /// Runs complexity analysis and returns advisory diagnostics for functions above threshold.
    ///
    /// Pass 1 scans all Swift source files syntactically. When both
    /// `configuration.complexity.useIndexStore` and
    /// `configuration.complexity.crossModuleAmplification` are enabled,
    /// Pass 2 resolves cross-module call edges via IndexStoreDB and computes
    /// amplified cognitive complexity scores. Any Pass 2 failure degrades
    /// gracefully — the checker emits an informational note and continues
    /// with Pass 1 results only.
    public func check(configuration: Configuration) async throws -> CheckResult {
        let startTime = ContinuousClock.now
        let threshold = configuration.complexity.cognitiveThreshold
        let records = scanProject(configuration: configuration)

        var diagnostics = thresholdDiagnostics(records, threshold: threshold, configuration: configuration)
        for record in records {
            diagnostics.append(contentsOf: patternDiagnostics(for: record))
        }

        // Pass 2: Cross-module cognitive complexity amplification via IndexStoreDB.
        if configuration.complexity.useIndexStore && configuration.complexity.crossModuleAmplification {
            do {
                let edges = try await resolveCrossModuleEdges(records: records, configuration: configuration)
                let inputs = ComplexityIndexPass.Inputs(
                    records: records,
                    edges: edges,
                    crossModuleMaxDepth: configuration.complexity.crossModuleMaxDepth,
                    cognitiveThreshold: threshold,
                    amplifiedCognitiveThreshold: configuration.complexity.amplifiedCognitiveThreshold,
                    moduleThresholds: configuration.complexity.moduleThresholds
                )
                diagnostics.append(contentsOf: ComplexityIndexPass.run(inputs: inputs).diagnostics)
            } catch {
                Self.logger.warning("Complexity index pass failed: \(error.localizedDescription, privacy: .public)")
                diagnostics.append(ComplexityIndexPass.unavailableNote())
            }
        }

        let duration = ContinuousClock.now - startTime
        return CheckResult(
            checkerId: id,
            status: .passed,
            diagnostics: diagnostics,
            duration: duration
        )
    }

    /// A note for each function whose cognitive complexity exceeds its module's threshold.
    private func thresholdDiagnostics(
        _ records: [FunctionComplexityRecord], threshold: Int, configuration: Configuration
    ) -> [Diagnostic] {
        var diagnostics: [Diagnostic] = []
        for record in records where record.cognitiveComplexity > threshold {
            let moduleThreshold = configuration.complexity.moduleThresholds[record.moduleName] ?? threshold
            guard record.cognitiveComplexity > moduleThreshold else { continue }

            var message = "\(record.functionName) has cognitive complexity \(record.cognitiveComplexity) (threshold: \(moduleThreshold))"
            if record.estimatedTimeComplexity != "O(1)" {
                message += ", estimated \(record.estimatedTimeComplexity)"
            }
            diagnostics.append(Diagnostic(
                severity: .note,
                message: message,
                filePath: record.filePath,
                lineNumber: record.startLine,
                ruleId: "complexity.cognitive-threshold"
            ))
        }
        return diagnostics
    }

    /// A note for each pattern detected in `record`, then one for each call it amplifies.
    private func patternDiagnostics(for record: FunctionComplexityRecord) -> [Diagnostic] {
        var diagnostics: [Diagnostic] = []
        for pattern in record.detectedPatterns {
            diagnostics.append(Diagnostic(
                severity: .note,
                message: patternMessage(pattern, in: record.functionName),
                filePath: record.filePath,
                lineNumber: patternLine(pattern),
                ruleId: patternRuleId(pattern)
            ))
        }

        for basis in record.complexityBasis {
            if case .callGraphAmplification(let callee, let calleeCost) = basis {
                diagnostics.append(Diagnostic(
                    severity: .note,
                    message: "\(record.functionName) calls \(callee) (\(calleeCost)) inside a loop — effective \(record.estimatedTimeComplexity)",
                    filePath: record.filePath,
                    lineNumber: record.startLine,
                    ruleId: "complexity.call-graph-amplification"
                ))
            }
        }
        return diagnostics
    }

    /// Scans every Swift file the repository owns and returns per-function complexity records.
    ///
    /// ## This changed what the corpus measures
    ///
    /// The walk was a hardcoded `Sources/`, so complexity was reported for library code and
    /// for nothing else. It now covers whatever the repository owns — `Tests/`, `Plugins/`,
    /// and the package manifest included.
    ///
    /// That is a **discontinuity in the telemetry**, not a change in the code being measured.
    /// Records emitted after this commit cover a larger file set than records emitted before
    /// it, so any trend line crossing this point steps rather than drifts, and the step is a
    /// scope change. It is recorded here, in the CHANGELOG, and in the session summary,
    /// because a metric that moves for a reason nobody wrote down is indistinguishable from a
    /// regression — and this project's own pulse would have read it as one.
    public func scanProject(configuration: Configuration) -> [FunctionComplexityRecord] {
        let root = configuration.resolvedProjectRoot
        let rootPath = root.resolvingSymlinksInPath().path
        let scan = SourceWalker.walk(under: root, excludePatterns: configuration.excludePatterns)

        var allRecords: [FunctionComplexityRecord] = []
        let callGraphEnabled = configuration.complexity.callGraphEnabled
        let maxDepth = configuration.complexity.callGraphMaxDepth
        let userCosts = Self.buildUserCostDictionary(from: configuration.complexity.knownCosts)

        for fullPath in scan.files {
            let source: String
            do {
                source = try String(contentsOfFile: fullPath, encoding: .utf8)
            } catch {
                Self.logger.warning("Skipping unreadable file: \(fullPath, privacy: .public): \(error.localizedDescription, privacy: .public)")
                continue
            }

            let relativePath = fullPath.hasPrefix(rootPath)
                ? String(fullPath.dropFirst(rootPath.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                : fullPath
            let moduleName = extractModuleName(from: relativePath)

            if callGraphEnabled {
                let records = CallGraphAmplifier.analyze(
                    source: source,
                    moduleName: moduleName,
                    maxDepth: maxDepth,
                    userCosts: userCosts
                )
                let withPaths = records.map { record in
                    FunctionComplexityRecord(
                        functionName: record.functionName,
                        moduleName: record.moduleName,
                        filePath: fullPath,
                        startLine: record.startLine,
                        endLine: record.endLine,
                        cognitiveComplexity: record.cognitiveComplexity,
                        cognitiveBreakdown: record.cognitiveBreakdown,
                        estimatedTimeComplexity: record.estimatedTimeComplexity,
                        complexityBasis: record.complexityBasis,
                        confidence: record.confidence,
                        detectedPatterns: record.detectedPatterns
                    )
                }
                allRecords.append(contentsOf: withPaths)
            } else {
                let records = CognitiveComplexityVisitor.analyze(
                    source: source,
                    filePath: fullPath,
                    moduleName: moduleName,
                    userCosts: userCosts
                )
                allRecords.append(contentsOf: records)
            }
        }

        return allRecords
    }

    /// Analyzes a single source string and returns per-function complexity records.
    public func analyzeSource(
        _ source: String,
        filePath: String = "<test>",
        moduleName: String = "Test",
        callGraphEnabled: Bool = false,
        callGraphMaxDepth: Int = 1,
        userCosts: [String: String] = [:]
    ) -> [FunctionComplexityRecord] {
        guard callGraphEnabled else {
            return CognitiveComplexityVisitor.analyze(
                source: source,
                filePath: filePath,
                moduleName: moduleName,
                userCosts: userCosts
            )
        }
        return CallGraphAmplifier.analyze(
            source: source,
            moduleName: moduleName,
            maxDepth: callGraphMaxDepth,
            userCosts: userCosts
        )
    }

    /// Builds a dictionary from KnownCostEntry array for efficient lookup.
    static func buildUserCostDictionary(from entries: [QualityGateCore.KnownCostEntry]) -> [String: String] {
        var dict: [String: String] = [:]
        for entry in entries {
            dict[entry.pattern] = entry.cost
        }
        return dict
    }

    /// Directory names that hold modules rather than being one.
    ///
    /// The three source spellings SwiftPM permits, plus the two other trees a package owns.
    /// Without this list a repository-relative path reports its *container* as the module and
    /// every record in the corpus collapses to "Sources".
    private static let containerDirectories: Set<String> = ["Sources", "Source", "src", "Tests", "Plugins"]

    /// The module owning a repository-relative path.
    ///
    /// Takes the component *after* the container, so `Sources/Foo/Bar.swift` and
    /// `Tests/FooTests/Bar.swift` each name their own module. Previously the path was already
    /// relative to `Sources/`, so the first component was the module; widening the walk to the
    /// repository root moved the module one component along.
    ///
    /// - Parameter relativePath: A path relative to the package root.
    /// - Returns: The module name, or `"Unknown"` for a file that sits outside any module —
    ///   the package manifest, or a loose script at the root.
    private func extractModuleName(from relativePath: String) -> String {
        var components = relativePath.split(separator: "/")
        if let first = components.first, Self.containerDirectories.contains(String(first)) {
            components.removeFirst()
        }
        // Two components minimum: a module directory *and* a file inside it. One component is
        // a file sitting directly in the container, which belongs to no module.
        guard components.count >= 2, let module = components.first else { return "Unknown" }
        return String(module)
    }

    private func patternMessage(_ pattern: ComplexityPattern, in functionName: String) -> String {
        switch pattern {
        case .containsInFilter(let collection, _):
            return "\(functionName): linear search on '\(collection)' inside iteration — consider using a Set"
        case .nestedLoopSameCollection(let collection, _, _):
            return "\(functionName): nested loop over '\(collection)' — O(n²)"
        case .repeatedLinearSearch(let collection, let count):
            return "\(functionName): \(count) linear searches on '\(collection)' — consider a Dictionary"
        case .sortInLoop(_):
            return "\(functionName): sort inside loop — consider hoisting outside"
        case .quadraticStringConcat(_):
            return "\(functionName): string += in loop — consider joined() or array accumulation"
        }
    }

    private func patternLine(_ pattern: ComplexityPattern) -> Int {
        switch pattern {
        case .containsInFilter(_, let line): return line
        case .nestedLoopSameCollection(_, _, let innerLine): return innerLine
        case .repeatedLinearSearch(_, _): return 0
        case .sortInLoop(let line): return line
        case .quadraticStringConcat(let line): return line
        }
    }

    private func patternRuleId(_ pattern: ComplexityPattern) -> String {
        switch pattern {
        case .containsInFilter: return "complexity.contains-in-filter"
        case .nestedLoopSameCollection: return "complexity.nested-loop-same-collection"
        case .repeatedLinearSearch: return "complexity.repeated-linear-search"
        case .sortInLoop: return "complexity.sort-in-loop"
        case .quadraticStringConcat: return "complexity.quadratic-string-concat"
        }
    }

    // MARK: - Pass 2 Index Store Integration

    /// Errors specific to the index store pass integration.
    private enum IndexStorePassError: Error {
        /// No index store could be located for the project.
        case noIndexStore
        /// The Swift toolchain or libIndexStore.dylib could not be found.
        case toolchainNotFound
    }

    /// Resolves cross-module call edges from the index store for all Pass 1 records.
    ///
    /// Opens an IndexStoreDB session, enumerates all callable symbols across
    /// the project's source files, and identifies function calls that cross
    /// module boundaries. Each cross-module call is returned as a
    /// ``CrossModuleCallEdge`` suitable for ``ComplexityIndexPass``.
    ///
    /// - Parameters:
    ///   - records: Pass 1 function complexity records.
    ///   - configuration: The quality-gate configuration for this run.
    /// - Returns: An array of cross-module call edges.
    /// - Throws: ``IndexStorePassError`` when the index store or toolchain is unavailable.
    private func resolveCrossModuleEdges(
        records: [FunctionComplexityRecord],
        configuration: Configuration
    ) async throws -> [CrossModuleCallEdge] {
        let root = configuration.resolvedProjectRoot
        let kind = ProjectKind.detect(at: root)

        guard let located = try StoreLocator.locate(projectKind: kind, traits: configuration.traits) else {
            throw IndexStorePassError.noIndexStore
        }

        guard let libPath = IndexStoreSession.findLibIndexStore() else {
            throw IndexStorePassError.toolchainNotFound
        }

        let session = try await SharedIndexStore.session(storePath: located.url, libPath: libPath)
        let swiftFiles = SourceWalker.swiftFiles(under: kind.rootURL, excludePatterns: configuration.excludePatterns)
        return Self.crossModuleEdges(records: records, swiftFiles: swiftFiles, session: session)
    }

    /// The cross-module call edges for `records`, each attributed to the function whose body
    /// holds the call site.
    ///
    /// ## What this replaced
    ///
    /// The previous resolution matched a record to the index by `symbol.name == functionName`.
    /// The index names a Swift function with its labels — `heavy(_:)`, not `heavy` — so that
    /// match never succeeded, no record ever had a caller USR, and Pass 2 returned no edges on
    /// any project. Had it matched, it would have been wrong twice over: it queried every
    /// callable symbol's call sites once *per record* (records × symbols index queries, plus a
    /// `findReferences` whose result was discarded), and it attached each call to every
    /// function in the calling module rather than to the one that makes it.
    ///
    /// Now the index is read once per file — the callables each file defines and the calls it
    /// makes — and each call site is placed in the innermost Pass 1 record whose line span
    /// contains it.
    ///
    /// - Parameters:
    ///   - records: Pass 1 records; their file paths and line spans locate call sites.
    ///   - swiftFiles: The files whose symbols are candidate callees.
    ///   - session: An open index session.
    /// - Returns: Edges sorted by caller key, then call-site line, then callee. Two calls to one
    ///   callee on one line are two edges, as they always were.
    static func crossModuleEdges(
        records: [FunctionComplexityRecord],
        swiftFiles: [String],
        session: IndexStoreSession
    ) -> [CrossModuleCallEdge] {
        var complexityByKey: [String: Int] = [:]
        for record in records {
            complexityByKey["\(record.moduleName).\(record.functionName)"] = record.cognitiveComplexity
        }
        var locator = CallSiteLocator(records: records)
        let index = scanIndex(swiftFiles, session: session)
        var edges: [CrossModuleCallEdge] = []
        for call in index.calls {
            guard let callee = index.callables[call.calleeUSR],
                  let caller = locator.caller(at: call.filePath, line: call.line, outside: callee.moduleName)
            else { continue }
            edges.append(edge(from: caller, to: callee, at: call.line, complexityByKey: complexityByKey))
        }
        return edges.sorted { lhs, rhs in
            if lhs.callerUSR != rhs.callerUSR { return lhs.callerUSR < rhs.callerUSR }
            if lhs.line != rhs.line { return lhs.line < rhs.line }
            return lhs.calleeUSR < rhs.calleeUSR
        }
    }

    /// A project callable symbol, with its base name and the module its definition sits in.
    struct CallableEntry: Sendable {
        /// The symbol's USR.
        let usr: String
        /// The name without its argument labels: `heavy` for `heavy(_:)`.
        let baseName: String
        /// The module derived from the defining file's path under `Sources/`.
        let moduleName: String
    }

    /// One call occurrence: what it calls and where.
    struct CallSite: Hashable, Sendable {
        /// The callee's USR.
        let calleeUSR: String
        /// The file the call is written in, as the index spells it.
        let filePath: String
        /// The call's line.
        let line: Int
        /// The call's column, so two calls on one line stay two.
        let column: Int
    }

    /// Every callable defined in `swiftFiles`, by USR, and every call written in them.
    ///
    /// One occurrence read per file. Asking the index for each callable's callers instead is
    /// one query per symbol — thousands here — and measured slower against this repository
    /// (6.2–6.4s for the whole checker against 5.3–5.4s, in different sessions).
    private static func scanIndex(
        _ swiftFiles: [String], session: IndexStoreSession
    ) -> (callables: [String: CallableEntry], calls: [CallSite]) {
        var callables: [String: CallableEntry] = [:]
        var calls: Set<CallSite> = []
        for file in swiftFiles {
            for occurrence in session.db.symbolOccurrences(inFilePath: file) {
                if occurrence.roles.contains(.call) {
                    calls.insert(CallSite(
                        calleeUSR: occurrence.symbol.usr,
                        filePath: occurrence.location.path,
                        line: occurrence.location.line,
                        column: occurrence.location.utf8Column
                    ))
                }
                if let entry = callableDefinition(occurrence, in: file), callables[entry.usr] == nil {
                    callables[entry.usr] = entry
                }
            }
        }
        return (callables, Array(calls))
    }

    /// The callable `occurrence` defines or declares in `file`, or `nil` when it is anything else.
    private static func callableDefinition(_ occurrence: SymbolOccurrence, in file: String) -> CallableEntry? {
        guard !occurrence.roles.isDisjoint(with: [.definition, .declaration]),
              isCallableSymbol(occurrence.symbol),
              !isAccessor(occurrence.symbol.name) else { return nil }
        return CallableEntry(
            usr: occurrence.symbol.usr,
            baseName: baseName(of: occurrence.symbol.name),
            moduleName: moduleNameFromFilePath(file)
        )
    }

    /// Whether an index name is a property accessor — `getter:size`, `setter:mode`,
    /// `didSet:value`. The index records a property read as a call to one; a reader does not
    /// follow it as a call, and Pass 1 has no record for it.
    static func isAccessor(_ indexName: String) -> Bool {
        indexName.prefix { $0 != "(" }.contains(":")
    }

    /// `heavy(_:)` → `heavy`. The index spells a function with its labels; Pass 1 does not.
    static func baseName(of indexName: String) -> String {
        guard let paren = indexName.firstIndex(of: "(") else { return indexName }
        return String(indexName[..<paren])
    }

    /// The edge for one call from `caller` to `callee` at `line`.
    private static func edge(
        from caller: FunctionComplexityRecord,
        to callee: CallableEntry,
        at line: Int,
        complexityByKey: [String: Int]
    ) -> CrossModuleCallEdge {
        // Whether the call sits in a loop, as far as Pass 1's call graph recorded it.
        let insideLoop = caller.complexityBasis.contains { basis in
            if case .callGraphAmplification(let name, _) = basis { return name == callee.baseName }
            return false
        }
        let calleeKey = "\(callee.moduleName).\(callee.baseName)"
        return CrossModuleCallEdge(
            callerUSR: ComplexityIndexPass.callerKey(for: caller),
            calleeUSR: calleeKey,
            calleeName: callee.baseName,
            calleeModule: callee.moduleName,
            calleeCognitiveComplexity: complexityByKey[calleeKey] ?? 0,
            insideLoop: insideLoop,
            line: line
        )
    }

    /// Places index call sites in the Pass 1 record whose body contains them.
    struct CallSiteLocator {
        /// Records per canonical file path, narrowest span first so the first hit is innermost.
        private let recordsByFile: [String: [FunctionComplexityRecord]]
        /// Canonical forms of paths already seen; the index and the walker may spell one file
        /// through different symlinks.
        private var canonicalPaths: [String: String] = [:]

        init(records: [FunctionComplexityRecord]) {
            var byFile: [String: [FunctionComplexityRecord]] = [:]
            for record in records {
                byFile[Self.canonical(record.filePath), default: []].append(record)
            }
            recordsByFile = byFile.mapValues { list in
                list.sorted { ($0.endLine - $0.startLine) < ($1.endLine - $1.startLine) }
            }
        }

        /// The record making a call at `line` of `filePath`, when that record is in a different
        /// module from `calleeModule` and in the module the call's path names.
        mutating func caller(
            at filePath: String, line: Int, outside calleeModule: String
        ) -> FunctionComplexityRecord? {
            let refModule = ComplexityAnalyzer.moduleNameFromFilePath(filePath)
            guard refModule != calleeModule else { return nil }
            let path = canonicalPath(filePath)
            let enclosing = recordsByFile[path]?.first { $0.startLine <= line && line <= $0.endLine }
            guard let enclosing, enclosing.moduleName == refModule else { return nil }
            return enclosing
        }

        private mutating func canonicalPath(_ path: String) -> String {
            if let known = canonicalPaths[path] { return known }
            let resolved = Self.canonical(path)
            canonicalPaths[path] = resolved
            return resolved
        }

        private static func canonical(_ path: String) -> String {
            URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        }
    }

    /// Determines the module name from an absolute file path by extracting the
    /// first directory component after `Sources/`.
    ///
    /// Falls back to `"Unknown"` when the path does not contain a `Sources/`
    /// directory segment.
    ///
    /// - Parameter filePath: Absolute path to a Swift source file.
    /// - Returns: The inferred module name.
    static func moduleNameFromFilePath(_ filePath: String) -> String {
        guard let sourcesRange = filePath.range(of: "/Sources/") else { return "Unknown" }
        let afterSources = filePath[sourcesRange.upperBound...]
        let components = afterSources.split(separator: "/")
        guard let first = components.first else { return "Unknown" }
        return String(first)
    }

    /// Returns whether an IndexStoreDB symbol represents a callable declaration.
    ///
    /// Matches functions, instance methods, static methods, and class methods.
    ///
    /// - Parameter symbol: The symbol to check.
    /// - Returns: `true` if the symbol is callable.
    private static func isCallableSymbol(_ symbol: Symbol) -> Bool {
        switch symbol.kind {
        case .function, .instanceMethod, .staticMethod, .classMethod:
            return true
        default:
            return false
        }
    }
}
