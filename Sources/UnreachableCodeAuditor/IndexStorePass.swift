import Foundation
import IndexStoreDB
import IndexStoreInfra
import QualityGateLogging
import QualityGateCore

/// Cross-module dead-code analysis backed by IndexStoreDB (v3).
///
/// Builds a call graph from the index, BFS-walks it from a root set
/// derived from the v2 liveness allow-list (public library API,
/// `@main`, `@objc`, `unitTest`, witnesses, `// LIVE:` exemptions,
/// top-level statements in `main.swift`), and reports any checkable
/// symbol that the walk does not reach.
struct IndexStorePass {
    private static let logger = Logger(subsystem: "com.quality-gate", category: "IndexStorePass")

    struct Inputs {
        /// Root of the project being audited (for source enumeration).
        var rootURL: URL
        /// Configuration excludes are honored when walking sources.
        var excludePatterns: [String]
        var indexStorePath: URL
        var libIndexStoreDylib: URL
        /// Module-name → target type ("library", "executable", "test", ...).
        /// Empty for Xcode/Plain modes; the heuristic in `targetType(forModule:)`
        /// fills in defaults.
        var targetTypeByModule: [String: String]

        /// Resolve the target type for a given module name. SwiftPM mode
        /// has authoritative entries; Xcode/Plain modes fall back to a
        /// `Tests`/`UITests` suffix heuristic and otherwise treat the
        /// module as a `library` (the safe non-flagging default — see the
        /// design proposal for v4 question 2).
        func targetType(forModule module: String) -> String {
            if let t = targetTypeByModule[module] { return t }
            if module.hasSuffix("Tests") || module.hasSuffix("UITests") { return "test" }
            return "library"
        }
    }

    /// Runs the pass, returning the `// LIVE:` markers it honoured beside its findings.
    ///
    /// A `// LIVE:` declaration is made a root of the reachability graph. Whether it would
    /// have been reported without the marker is not computed — that is a second traversal
    /// from a different root set — so a record here says the declaration was *exempted from
    /// the analysis*, which is what is known, and counts as one.
    static func runRecordingMarkers(
        inputs: Inputs
    ) async throws -> (diagnostics: [Diagnostic], overrides: [DiagnosticOverride]) {
        let canonicalize = PathCanonicalizer()

        // The shared session, not a private throwaway database: this pass used to build
        // its own temp-directory IndexStoreDB, which re-ingested every unit record on
        // every run — a second full ingestion in the same process alongside the one the
        // six SharedIndexStore checkers already share, and the exact cost
        // `IngestionIsNotAnalysis.md` measured and removed.
        let session = try await SharedIndexStore.session(
            storePath: inputs.indexStorePath, libPath: inputs.libIndexStoreDylib)

        let run = Run(inputs: inputs, session: session, canonicalize: canonicalize)
        run.collectDefinitions()
        run.indexSites()
        run.seedRoots()
        run.buildEdges()
        let live = Self.reachableSites(from: run.roots.compactMap { run.siteOf[$0] }, edges: run.edges)
        run.judgeUnreachable(live: live)

        let diagnostics = Self.finalized(
            run.diagnostics, mismatches: run.sourceMismatches,
            noSymbols: run.defs.isEmpty && !run.swiftFiles.isEmpty,
            excludePatterns: inputs.excludePatterns)
        let overrides = Self.markerOverrides(
            run.liveRooted, liveness: run.liveness, excludePatterns: inputs.excludePatterns)
        return (diagnostics, overrides)
    }

    /// Memoised symlink resolution, so every path the pass compares is in one form.
    private final class PathCanonicalizer {
        private var cache: [String: String] = [:]

        func callAsFunction(_ path: String) -> String {
            if let cached = cache[path] { return cached }
            let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
            cache[path] = resolved
            return resolved
        }
    }

    /// One checkable definition, keyed by USR in `Run.defs`.
    private struct DefRecord {
        var symbol: Symbol
        var defFile: String
        var defLine: Int
        var defColumn: Int
        var fact: DeclFact?
        var moduleName: String
        var targetType: String
    }

    /// The state of one run of the pass, advanced phase by phase.
    private final class Run {
        let inputs: Inputs
        let db: IndexStoreDB
        let canonicalize: PathCanonicalizer
        let rawSwiftFiles: [String]
        let swiftFiles: [String]
        var liveness = LivenessIndex()
        var copies: DeclarationCopies
        let sharedSources: Set<String>?

        /// Every symbol each file's index answer names, aligned with `swiftFiles`. Pass 1
        /// fills it and Pass 3 reads it, so the per-file query and copy search run once.
        var symbolsByFile: [[Symbol]] = []
        /// Reference lines of a symbol, grouped by canonical file, fetched once per USR.
        var referenceLinesByUSR: [String: [String: [Int]]] = [:]
        var defs: [String: DefRecord] = [:]
        var siteOf: [String: String] = [:]
        var usrsAt: [String: [String]] = [:]
        var roots = Set<String>()
        var liveRooted: [(file: String, line: Int)] = []
        var edges: [String: Set<String>] = [:]
        var diagnostics: [Diagnostic] = []
        var sourceMismatches: [(name: String, file: String, line: Int)] = []

        /// Pre-pass: gathers syntactic facts for every source file under the project root
        /// (recursively, skipping build/dependency dirs).
        init(inputs: Inputs, session: IndexStoreSession, canonicalize: PathCanonicalizer) {
            self.inputs = inputs
            self.db = session.db
            self.canonicalize = canonicalize
            let rawSwiftFiles = SourceWalker.swiftFiles(
                under: inputs.rootURL,
                excludePatterns: inputs.excludePatterns)
            self.rawSwiftFiles = rawSwiftFiles
            self.swiftFiles = rawSwiftFiles.map { canonicalize($0) }
            // `symbols(inFilePath:)` answers from one compilation of the file. A file compiled
            // into several modules — a target per platform — has a compilation per module, and
            // each defines its own copy of every declaration under its own USR. The copies the
            // answer leaves out, and every reference made only by their module, would otherwise
            // be invisible; which module is seen is decided by the hash of the unit's name. Only
            // a file compiled into more than one module has copies to find. Without a census
            // that is not known, so every file is searched.
            self.copies = DeclarationCopies(db: session.db, canonicalize: { canonicalize($0) })
            self.sharedSources = session.unitCensus.map {
                Set($0.sourcesInSeveralModules.map { canonicalize($0) })
            }
            for (idx, file) in swiftFiles.enumerated() {
                ingestSource(file: file, rawFile: rawSwiftFiles[idx])
            }
        }

        private func ingestSource(file: String, rawFile: String) {
            let src: String
            do {
                src = try String(contentsOfFile: rawFile, encoding: .utf8)
            } catch {
                IndexStorePass.logger.warning("Skipping unreadable source file \(rawFile, privacy: .public): \(error.localizedDescription, privacy: .public)")
                return
            }
            liveness.ingest(file: file, source: src)
        }

        private func allSymbols(at idx: Int, _ file: String) -> [Symbol] {
            let rawFile = rawSwiftFiles[idx]
            var symbols = db.symbols(inFilePath: file)
            if symbols.isEmpty && rawFile != file {
                symbols = db.symbols(inFilePath: rawFile)
            }
            guard sharedSources?.contains(file) ?? true else { return symbols }
            return symbols.flatMap { [$0] + copies.of($0) }
        }

        /// Pass 1: collects every checkable definition keyed by USR.
        func collectDefinitions() {
            symbolsByFile = swiftFiles.indices.map { allSymbols(at: $0, swiftFiles[$0]) }
            for (file, symbols) in zip(swiftFiles, symbolsByFile) {
                for symbol in symbols
                where IndexStorePass.isCheckable(symbol) && defs[symbol.usr] == nil {
                    if let record = definitionRecord(of: symbol, in: file) {
                        defs[symbol.usr] = record
                    }
                }
            }
        }

        private func definitionRecord(of symbol: Symbol, in file: String) -> DefRecord? {
            let defOccs = db.occurrences(ofUSR: symbol.usr, roles: [.definition])
            // Prefer the occurrence the current source agrees with. More than one unit can
            // define a symbol in this file, and they need not agree on the line: taking
            // whichever came first anchored a live symbol to the line it had in an older
            // compilation, where the declaration fact belongs to something else.
            let inThisFile = defOccs.filter { canonicalize($0.location.path) == file }
            let agreeing = inThisFile.first { occ in
                IndexedDeclaration.appears(
                    indexedName: symbol.name,
                    inSourceLine: liveness.lineText(file: file, line: occ.location.line))
            }
            guard let def = agreeing ?? inThisFile.first ?? defOccs.first else {
                return nil
            }
            let defFile = canonicalize(def.location.path)
            let defLine = def.location.line
            let moduleName = def.location.moduleName
            return DefRecord(
                symbol: symbol,
                defFile: defFile,
                defLine: defLine,
                defColumn: def.location.utf8Column,
                fact: liveness.fact(file: defFile, line: defLine),
                moduleName: moduleName,
                targetType: inputs.targetType(forModule: moduleName)
            )
        }

        /// Keys every definition by its declaration site.
        ///
        /// A source compiled into several modules — one target per platform, sharing files —
        /// defines each of its declarations once per module, under a USR per module, and each
        /// module's references reach only its own copy. What is reachable is the declaration,
        /// not the copy: a call only one target compiles (a file the others leave out, a branch
        /// of `#if os(…)`) keeps it live. So the walk runs over declaration sites, and a
        /// finding is emitted once per site.
        func indexSites() {
            for (usr, rec) in defs {
                let site = IndexStorePass.site(file: rec.defFile, line: rec.defLine, column: rec.defColumn)
                siteOf[usr] = site
                usrsAt[site, default: []].append(usr)
            }
        }

        /// Pass 2: identifies root USRs (the live set's seed).
        func seedRoots() {
            for (usr, rec) in defs where isRoot(usr: usr, rec) {
                roots.insert(usr)
            }
        }

        private func isRoot(usr: String, _ rec: DefRecord) -> Bool {
            // unitTest property → root. Test target symbols → roots (test runner is the
            // entry point).
            if rec.symbol.properties.contains(.unitTest) || rec.targetType == "test" { return true }
            // // LIVE: exemption → root.
            if liveness.hasLiveExemption(file: rec.defFile, line: rec.defLine) {
                liveRooted.append((rec.defFile, rec.defLine))
                return true
            }
            if IndexStorePass.hasRootingFact(rec) { return true }
            // v6: protocol-witness allow-list. Combines:
            //   1. The hand-curated set (operators, conventional names
            //      like `body` that aren't universally requirements).
            //   2. The auto-generated set extracted from the Swift
            //      toolchain's symbol graph (Foundation, SwiftUI, UIKit,
            //      AppKit, Combine, SwiftData, Observation, …).
            // The generated set is updated by `scripts/regenerate-witnesses.sh`
            // and refreshes automatically when Apple ships a new SDK.
            if WellKnownWitnesses.all.contains(rec.symbol.name) { return true }
            return isWitness(usr)
        }

        /// Witness fallback: any def whose own relations include `.overrideOf` (protocol
        /// requirement) is treated as a root. This handles the user-defined protocol case
        /// (where the index *does* record the relation correctly); cross-module
        /// stdlib/SwiftUI conformances need the allow-list.
        private func isWitness(_ usr: String) -> Bool {
            let defOccs = db.occurrences(
                ofUSR: usr,
                roles: [.definition, .declaration]
            )
            return defOccs.contains { occ in
                occ.relations.contains { rel in
                    rel.roles.contains(.overrideOf) || rel.roles.contains(.baseOf)
                }
            }
        }

        /// Pass 3: builds the call/reference graph.
        ///
        /// Edge convention: caller site → callee site.
        ///
        /// We compute the enclosing decl of a reference *lexically* via SwiftSyntax
        /// (Liveness.enclosingDeclNameLine) instead of relying on IndexStoreDB's
        /// `.containedBy` / `.calledBy` relations, which are unreliable for many Swift
        /// constructs (static method calls, stored-property reads, generics, etc).
        ///
        /// Top-level references in main.swift have no enclosing decl; we promote their
        /// callees to roots directly.
        func buildEdges() {
            let sitesByLocation = sitesByDefinitionLocation()
            for (file, symbols) in zip(swiftFiles, symbolsByFile) {
                // A callee that is not a checkable definition has no site and no outgoing
                // edges, so it contributes nothing to the walk — and is not worth a query.
                for symbol in symbols {
                    guard let calleeSite = siteOf[symbol.usr] else { continue }
                    for refLine in referenceLines(of: symbol.usr)[file] ?? [] {
                        addEdges(
                            toSite: calleeSite, usr: symbol.usr, file: file,
                            refLine: refLine, sitesByLocation: sitesByLocation)
                    }
                }
            }
        }

        /// The lines that reference `usr`, grouped by canonical file.
        ///
        /// A symbol is named by every file that mentions it, and the index answers for the
        /// whole project at once, so the answer is fetched once and kept rather than fetched
        /// again for each file and filtered down to it.
        private func referenceLines(of usr: String) -> [String: [Int]] {
            if let cached = referenceLinesByUSR[usr] { return cached }
            var byFile: [String: [Int]] = [:]
            for occ in db.occurrences(ofUSR: usr, roles: [.reference, .call, .read, .write]) {
                byFile[canonicalize(occ.location.path), default: []].append(occ.location.line)
            }
            referenceLinesByUSR[usr] = byFile
            return byFile
        }

        /// (file, defLine) → declaration sites — used to map an enclosing-decl name line back
        /// to the declarations written there.
        private func sitesByDefinitionLocation() -> [String: [Int: Set<String>]] {
            var sitesByLocation: [String: [Int: Set<String>]] = [:]
            for (usr, rec) in defs {
                if let site = siteOf[usr] {
                    sitesByLocation[rec.defFile, default: [:]][rec.defLine, default: []].insert(site)
                }
            }
            return sitesByLocation
        }

        private func addEdges(
            toSite calleeSite: String, usr: String, file: String, refLine: Int,
            sitesByLocation: [String: [Int: Set<String>]]
        ) {
            guard let enclosingLine = liveness.enclosingDeclNameLine(file: file, line: refLine),
                  let callerSites = sitesByLocation[file]?[enclosingLine] else {
                // No enclosing decl — top-level statement. main.swift
                // (or any other top-level script) seeds roots.
                if (file as NSString).lastPathComponent == "main.swift" {
                    roots.insert(usr)
                }
                return
            }
            for callerSite in callerSites {
                edges[callerSite, default: []].insert(calleeSite)
            }
        }

        /// Pass 5: judges every declaration site the walk did not reach.
        ///
        /// Conservative final filter (v3.1): a symbol is flagged only when
        /// BOTH the BFS reachability pass and the v2-style "incoming refs"
        /// pass agree that it is dead. This eliminates false positives that
        /// occur when our call graph misses an edge (path-canonicalization
        /// mismatches between SwiftSyntax and IndexStoreDB, generic methods,
        /// closures, computed-property accessors, etc.) at the cost of
        /// losing dead-chain detection — every link of an `A→B→C` chain
        /// would still have to have zero refs to be flagged.
        func judgeUnreachable(live: Set<String>) {
            var judgedSites = Set<String>()
            for (usr, rec) in defs {
                guard let site = siteOf[usr], !live.contains(site) else { continue }
                // One verdict per declaration, however many modules compiled it.
                guard judgedSites.insert(site).inserted else { continue }
                judge(usr: usr, rec, site: site)
            }
        }

        private func judge(usr: String, _ rec: DefRecord, site: String) {
            guard IndexStorePass.isReportable(rec) else { return }
            guard !hasExternalReferences(usr: usr, rec, site: site) else { return }
            // The index says this symbol is defined at `defLine`. Before that becomes a
            // finding a reader will open the file for, the line has to still say so. A
            // declaration fact exists at this line — checked above — but a fact is keyed by
            // line alone, and the line a deleted symbol used to occupy is usually occupied by
            // its neighbour.
            guard IndexedDeclaration.appears(
                indexedName: rec.symbol.name,
                inSourceLine: liveness.lineText(file: rec.defFile, line: rec.defLine)
            ) else {
                sourceMismatches.append((rec.symbol.name, rec.defFile, rec.defLine))
                return
            }
            diagnostics.append(Diagnostic(
                severity: .error,
                message: "Symbol '\(rec.symbol.name)' is unreachable from any entry point.",
                filePath: rec.defFile,
                lineNumber: rec.defLine,
                columnNumber: rec.defColumn,
                ruleId: "unreachable.cross_module.unreachable_from_entry",
                suggestedFix: "Remove '\(rec.symbol.name)', or mark its declaration with `// LIVE:` if it is invoked dynamically."
            ))
        }

        private func hasExternalReferences(usr: String, _ rec: DefRecord, site: String) -> Bool {
            // Every module's copy of the declaration: a reference to any of them counts.
            let refs = (usrsAt[site] ?? [usr]).flatMap { copy in
                db.occurrences(ofUSR: copy, roles: [.reference, .call, .read, .write])
            }
            let externalRefs = refs.filter { occ in
                !(canonicalize(occ.location.path) == rec.defFile && occ.location.line == rec.defLine)
            }
            return !externalRefs.isEmpty
        }
    }

    /// Whether a declaration fact alone makes the definition a root.
    private static func hasRootingFact(_ rec: DefRecord) -> Bool {
        guard let fact = rec.fact else { return false }
        // @objc / @IBAction / @_cdecl / @_silgen_name; @main type / member;
        // public/open in a library product (API surface); initializers (kept alive
        // whenever the type itself is reachable — not modelled precisely yet);
        // cases of `enum X: CodingKey` (or named `CodingKeys`), referenced only by
        // synthesized Codable machinery; SwiftUI property wrappers (@State, @Binding,
        // @Published, @Environment, etc.); members of a SwiftUI View/Scene/App/Widget
        // type, rendered by the framework.
        return fact.isObjC
            || fact.isMainAttr
            || (fact.isPublic && rec.targetType == "library")
            || fact.isInit
            || fact.isCodingKey
            || fact.isSwiftUIWired
            || fact.isSwiftUIViewMember
    }

    /// Whether an unreached definition is one the pass may report.
    private static func isReportable(_ rec: DefRecord) -> Bool {
        if rec.targetType == "test" { return false }
        // v5: skip names that match a macro-generated pattern (silent
        // — these can't be user-written and we have nothing to flag).
        if looksMacroGenerated(rec.symbol.name) { return false }
        // Empty-name symbols come from anonymous things we can't act on.
        if rec.symbol.name.isEmpty { return false }
        // Fallback: if we still don't have a SwiftSyntax decl at the
        // reported line, the symbol is probably compiler-synthesized
        // by a path our visitor doesn't yet handle. Skip rather than
        // emit a false positive — but the looksMacroGenerated rule
        // above is the preferred filter.
        return rec.fact != nil
    }

    /// Pass 4: BFS the live set of declaration sites from the roots.
    private static func reachableSites(
        from rootSites: [String], edges: [String: Set<String>]
    ) -> Set<String> {
        var live = Set<String>()
        var queue = rootSites
        while let cur = queue.popLast() {
            if !live.insert(cur).inserted { continue }
            guard let outs = edges[cur] else { continue }
            for callee in outs where !live.contains(callee) {
                queue.append(callee)
            }
        }
        return live
    }

    /// Appends the run's notes, drops excluded files and puts the findings in a stable order.
    private static func finalized(
        _ findings: [Diagnostic],
        mismatches: [(name: String, file: String, line: Int)],
        noSymbols: Bool,
        excludePatterns: [String]
    ) -> [Diagnostic] {
        var diagnostics = findings
        if let note = sourceMismatchNote(mismatches) {
            diagnostics.append(note)
        }

        if noSymbols {
            diagnostics.append(Diagnostic(
                severity: .note,
                message: "Cross-module pass found no indexed symbols — index store may be empty or file paths may not match the compilation record.",
                ruleId: "unreachable.cross_module.no_symbols"
            ))
        }

        // Drop findings in excluded / vendored files. The reachability loop
        // iterates every indexed symbol, including those defined in vendored trees
        // that the file walk already skips — so filter emitted diagnostics with the
        // same substring rule. File-less diagnostics (notes) are always kept.
        if !excludePatterns.isEmpty {
            diagnostics = diagnostics.filter { diag in
                guard let path = diag.filePath else { return true }
                return !SourceWalker.isExcluded(path: path, patterns: excludePatterns)
            }
        }

        // Stable order — useful for golden output and human review.
        diagnostics.sort { lhs, rhs in
            if (lhs.filePath ?? "") != (rhs.filePath ?? "") { return (lhs.filePath ?? "") < (rhs.filePath ?? "") }
            return (lhs.lineNumber ?? 0) < (rhs.lineNumber ?? 0)
        }
        return diagnostics
    }

    /// One record per marked declaration line, in a stable order. Several symbols can be
    /// defined on one line; the marker is one decision.
    private static func markerOverrides(
        _ liveRooted: [(file: String, line: Int)],
        liveness: LivenessIndex,
        excludePatterns: [String]
    ) -> [DiagnosticOverride] {
        var seen: Set<String> = []
        var overrides: [DiagnosticOverride] = []
        for site in liveRooted.sorted(by: { ($0.file, $0.line) < ($1.file, $1.line) })
        where seen.insert("\(site.file):\(site.line)").inserted
            && !SourceWalker.isExcluded(path: site.file, patterns: excludePatterns) {
            overrides.append(markerOverride(file: site.file, line: site.line, liveness: liveness))
        }
        return overrides
    }

    private static func markerOverride(
        file: String, line: Int, liveness: LivenessIndex
    ) -> DiagnosticOverride {
        let onLine = liveness.lineText(file: file, line: line) ?? ""
        let above = liveness.lineText(file: file, line: line - 1) ?? ""
        let markerLine = onLine.contains("LIVE:") ? line : line - 1
        let text = onLine.contains("LIVE:") ? onLine : above
        let form = text.contains("// LIVE:") ? "// LIVE:" : "//LIVE:"
        return .inlineMarker(
            form: form, ruleId: "unreachable.cross_module.unreachable_from_entry",
            filePath: file, findingLine: line, markerLine: markerLine, comment: text,
            reportOnly: true)
    }

    // MARK: - Helpers

    /// The note that accounts for findings withheld because the source disagreed with the index.
    ///
    /// Counted rather than dropped in silence. A withheld finding is evidence that the index
    /// described something other than the current source, and a run that hides the evidence
    /// reads exactly like a run that had none.
    ///
    /// - Parameter mismatches: Every would-be finding whose recorded line no longer mentions
    ///   the symbol.
    /// - Returns: A note naming the count and the first few, or `nil` when there were none.
    static func sourceMismatchNote(
        _ mismatches: [(name: String, file: String, line: Int)]
    ) -> Diagnostic? {
        guard !mismatches.isEmpty else { return nil }
        let ordered = mismatches.sorted { ($0.file, $0.line, $0.name) < ($1.file, $1.line, $1.name) }
        let shown = ordered.prefix(3).map { mismatch in
            "'\(mismatch.name)' at \((mismatch.file as NSString).lastPathComponent):\(mismatch.line)"
        }.joined(separator: ", ")
        let more = ordered.count > 3 ? ", and \(ordered.count - 3) more" : ""
        let noun = ordered.count == 1 ? "definition" : "definitions"
        return Diagnostic(
            severity: .note,
            message: """
                \(ordered.count) unreferenced \(noun) the index reports \
                \(ordered.count == 1 ? "is" : "are") not written at the recorded line in the \
                current source and \(ordered.count == 1 ? "was" : "were") not reported: \
                \(shown)\(more).
                """,
            ruleId: "\(UnreachableCodeAuditor.checkerId).index.source-mismatch",
            suggestedFix: """
                The index holds a record of code that has since changed. If this persists \
                after `swift build --build-tests`, the unit that carries it was not rewritten \
                by the build.
                """
        )
    }

    /// The key for a declaration's place in the source.
    ///
    /// Every USR defined at one site is the same declaration compiled into a different module,
    /// so the reachability walk and the findings are keyed by this rather than by USR.
    ///
    /// - Parameters:
    ///   - file: The canonical path of the defining file.
    ///   - line: The definition's line.
    ///   - column: The definition's UTF-8 column.
    /// - Returns: A key equal for every copy of the declaration.
    static func site(file: String, line: Int, column: Int) -> String {
        "\(file):\(line):\(column)"
    }

    /// v5 macro-pattern recogniser. Compiler-/macro-synthesized symbols
    /// (`@Observable`, member-wise inits, etc.) have characteristic name
    /// shapes that the user can't have written by hand. We skip them
    /// silently rather than emit a false positive.
    static func looksMacroGenerated(_ name: String) -> Bool {
        if name.hasPrefix("_$") { return true }                       // _$observationRegistrar
        if name.hasPrefix("_"),
           let second = name.dropFirst().first, second.isLetter {
            return true                                                // _id, _name, _correlationR
        }
        // Macro-generated memberwise inits look like `init:name` — colon
        // between bare identifiers, no parentheses. Real Swift function
        // names always include `(...)` (e.g. `doStuff(arg:)`).
        if name.contains(":") && !name.contains("(") { return true }
        switch name {
        case "withMutation(keyPath:_:)", "access(keyPath:)",
             "shouldNotifyObservers(_:_:)":
            return true
        default:
            return false
        }
    }

    private static func isCheckable(_ symbol: Symbol) -> Bool {
        // Skip compiler-synthesized accessors (top-level `let foo` produces
        // `setter:foo` / `getter:foo` symbols in the index).
        if symbol.name.hasPrefix("setter:") || symbol.name.hasPrefix("getter:") { return false }
        switch symbol.kind {
        case .function, .instanceMethod, .staticMethod, .classMethod,
             .variable, .instanceProperty, .staticProperty, .classProperty,
             .enumConstant:
            return true
        default:
            return false
        }
    }

}
