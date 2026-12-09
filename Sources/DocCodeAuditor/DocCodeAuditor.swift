import Foundation
import QualityGateLogging
import QualityGateCore

/// Compiles the fenced Swift in DocC articles against the built module.
///
/// Documentation code is unverified by default: nothing compiles it, so it drifts silently
/// from the API it describes, and the first person to notice is a reader who copies a block
/// that cannot build. A sweep of one 73-article catalogue found 2,092 errors across 67 of
/// them — including three constructors documented with argument labels the API never had,
/// and a type documented as public that is internal.
///
/// ## The compilation unit is the article
///
/// Every checked block in an article, concatenated in document order, must compile as one
/// file-scope program — so an article pastes into a playground and runs. Under that rule a
/// later block referring to an earlier binding is *correct* and must keep working, and two
/// independent examples that both open with `let data = …` are *a defect in the article*
/// whose repair is a rename (`salesData`, `returnsData`), not an annotation.
///
/// ## Not a replacement for the other documentation checkers
///
/// This checker is complementary to `doc-lint` and `doc-coverage`, and merging them would
/// lose all three:
///
/// - `doc-lint` runs `swift package generate-documentation` and parses DocC's own
///   diagnostics — unresolved topic references, malformed markup. It never compiles a fence.
/// - `doc-coverage` asks whether public API carries a doc comment. It never reads what the
///   comment says.
/// - `doc-code` asks whether the code a reader would copy actually builds. It is blind to
///   everything outside a fence, and blind to code that compiles while being wrong.
///
/// Each is blind exactly where the others see.
public struct DocCodeAuditor: QualityChecker, Sendable {

    private static let logger = Logger(subsystem: "com.quality-gate", category: "DocCodeAuditor")

    /// Lists a directory that may legitimately not exist, reporting only real failures.
    ///
    /// Every caller probes an *optional* layout path — `.build/checkouts` in a package
    /// with no dependencies, `Sources` vs `Source` vs `src`, two competing module-map
    /// layouts. Absence is the ordinary answer and says nothing.
    ///
    /// A directory that exists and will not enumerate is a different fact. The scan
    /// quietly loses header or module-map paths, and the failure surfaces later as a
    /// compile error naming a header that "does not exist" — pointing nowhere near the
    /// directory that could not be read.
    private static func directoryContents(_ manager: FileManager, at url: URL) -> [URL] {
        guard manager.fileExists(atPath: url.path) else { return [] } // SAFETY: read-only probe of a build-layout path
        // SwiftPM's classic build leaves `.build/debug` as a symlink to `.build/<triple>/debug`.
        // Foundation does not treat a symlinked directory the same way on every platform:
        // macOS throws "Not a directory", and Linux returned a listing that held none of the
        // entries (the CI log carried no warning at all). Either way every generated modulemap
        // went missing, and swift-cli-kit's nightly stopped at
        // `missing required module 'CNIOAtomics'`. A fallback after a failure cannot cover the
        // platform that does not fail, so the link is resolved up front and the real directory
        // is what gets listed. Entries are mapped back under the path the caller passed, so
        // nobody downstream sees a different spelling of the same location.
        let resolved = url.resolvingSymlinksInPath()
        do {
            return try manager.contentsOfDirectory(atPath: resolved.path)
                .filter { !$0.hasPrefix(".") }
                .map { url.appendingPathComponent($0) }
        } catch {
            Self.logger.warning(
                "doc-code could not list \(url.path, privacy: .public), continuing without it: \(error.localizedDescription, privacy: .public)")
            return []
        }
    }

    /// Unique identifier for this checker.
    public let id = "doc-code"

    /// Human-readable name for this checker.
    public let name = "Documentation Code Compiler"

    /// One sentence: what this checker finds. The README's description column.
    public let summary = "Fenced Swift in DocC articles must compile against the built module — the article is one program"

    /// The README section this checker is documented under.
    public let category = CheckerCategory.documentation

    /// What this checker's findings are about — see `CheckerKind`.
    public let kind = CheckerKind.documentation

    /// What this checker leaves behind — see `CheckerEffect`.
    public let effect = CheckerEffect.readOnly

    /// Analyses source without running it — safe to point at a stranger's package.
    public let executesProjectCode = false
    /// Safe to run in the concurrent group — and that placement is what orders it correctly.
    ///
    /// `CheckerRunner` runs every non-parallel-safe checker to completion first, then the
    /// parallel-safe ones together. `BuildChecker` declares itself non-parallel-safe, so
    /// declaring this checker parallel-safe is precisely what guarantees it reads a finished
    /// `.build/debug` instead of racing `swift build` writing into it. Declaring `false`
    /// would order it identically and serialise a minutes-long checker against every other
    /// one for nothing.
    ///
    /// It never writes to the build tree: each article is assembled and typechecked in its
    /// own `NSTemporaryDirectory()` working directory, which is also what lets the articles
    /// themselves be audited concurrently.
    public var isParallelSafe: Bool { true }

    /// Hermetic: the verdict is a function of the working tree and the module built from it.
    ///
    /// No calendar, no network, no service. The one input that is not source — the built
    /// module — is derived from the same commit, and the toolchain is already folded into
    /// the cache's gate identity, so a byte-identical commit checked twice returns the same
    /// answer. The case that might otherwise argue for `Hermeticity/external` — a module
    /// that was never built — is handled explicitly as a `.skipped` result carrying its
    /// reason, so the classification does not have to carry it, and a genuine documentation
    /// failure keeps its authority to block the commit.
    public var hermeticity: Hermeticity { .hermetic }

    /// Creates a new auditor.
    public init() {}

    /// Inputs whose change could change the verdict.
    public func cacheInputs(configuration: Configuration) -> CacheInputs? {
        Self.cacheInputs(
            projectRoot: configuration.resolvedProjectRoot,
            configuration: configuration)
    }

    /// Inputs whose change could change the verdict, for a given project root.
    ///
    /// Three groups, deliberately over-inclusive, because over-including only costs an extra
    /// cache miss while under-including is the one way a cache can serve a verdict that is
    /// simply wrong:
    ///
    /// 1. **The articles.** The obvious input, and the one a source-only helper misses —
    ///    `SourceCacheInputs.wholeSource` walks `.swift` files, so relying on it alone would
    ///    let an edited article reuse a cached pass.
    /// 2. **The module.** The verdict is a claim about an API surface. Every first-party
    ///    Swift source covers the case where the module is rebuilt from them; the built
    ///    artefacts cover the case where it is not.
    /// 3. **The manifest.** It decides the language mode and `swiftSettings`, and the same
    ///    article passes under Swift 5 and fails under Swift 6.
    ///
    /// The salt carries the whole configuration, so any knob change invalidates too.
    public static func cacheInputs(projectRoot: URL, configuration: Configuration) -> CacheInputs? {
        let catalogues = ArticleDiscovery.catalogues(projectRoot: projectRoot, configuration: configuration)
        guard !catalogues.isEmpty else { return nil }

        var files = catalogues.flatMap(\.articles).map(\.path)
        files += swiftSources(under: projectRoot, excluding: configuration.excludePatterns)
        for manifest in ["Package.swift", "Package.resolved"] {
            files.append(projectRoot.appendingPathComponent(manifest).path)
        }
        for catalogue in catalogues {
            guard let searchPath = ArticleDiscovery.moduleSearchPath(
                projectRoot: projectRoot, moduleName: catalogue.moduleName, configuration: configuration
            ) else { continue }
            files += builtModuleFiles(searchPath: searchPath, moduleName: catalogue.moduleName)
        }
        return CacheInputs(files: files, salt: configurationSalt(configuration))
    }

    /// Every first-party `.swift` file, which together define the API the articles document.
    ///
    /// Scoped to `Sources` and `Tests` rather than the whole root, because the root descends
    /// into `.build/checkouts` — thousands of dependency files, and a fingerprint nobody
    /// would wait for. A dependency change reaches the fingerprint via `Package.resolved`.
    static func swiftSources(under projectRoot: URL, excluding patterns: [String]) -> [String] {
        var files: [String] = []
        for subdirectory in SourceLayout.spellings + ["Tests"] {
            let directory = projectRoot.appendingPathComponent(subdirectory, isDirectory: true)
            // Most spellings are absent; probing them is not a failed walk worth a warning.
            files += FileTreeWalker(root: directory, options: [.skipsHiddenFiles])
                .filter { $0.url.pathExtension == "swift" }
                .map(\.path)
                .filter { path in !patterns.contains { path.contains($0) } }
        }
        return files
    }

    /// Header search paths for the C targets the built modules depend on.
    ///
    /// Without these, an article that opens `import <Module>` never reaches typechecking:
    /// clang cannot find `_SwiftSyntaxCShims`, the compiler reports
    /// `<unknown>:0: error: missing required module`, and every finding behind that is a
    /// finding the checker did not make. Clang looks for a `module.modulemap` in any header
    /// search path, which is what `-Xcc -I<dir>` buys.
    ///
    /// Derived by walking `.build/checkouts/<package>/Sources/<target>/` and keeping every
    /// directory that carries a `module.modulemap`. Both shapes SwiftPM uses are accepted:
    /// under `include/` for a C target with a hand-written modulemap (the swift-syntax
    /// shims), and beside the sources for a system-library target (`CSQLite`). Requiring
    /// `include/` missed the second, and the article importing it stopped dead at
    /// `missing required module 'CSQLite'`.
    ///
    /// **Why not read the build manifest**, which is where these flags authoritatively live:
    /// because it is the less portable of the two here. Under SwiftPM's Swift Build engine
    /// `.build/debug` is a symlink to `.build/out/Products/Debug`, there is no
    /// `.build/debug.yaml`, and the only llbuild manifest on disk sits under
    /// `.build/index-build/` — an artifact of whether an index build happened to run. A
    /// checker keyed to that would be reading another tool's incidental state.
    ///
    /// Over-inclusive on purpose: it offers clang search paths for C targets an article may
    /// never touch. That is the same trade ``cacheInputs(projectRoot:configuration:)`` makes
    /// — over-including costs a search path, under-including costs a wrong verdict.
    ///
    /// - Returns: The derived directories, plus any configured in `docCode.headerSearchPaths`.
    static func headerSearchPaths(projectRoot: URL, configuration: Configuration) -> [String] {
        let manager = FileManager.default
        let checkouts = projectRoot.appendingPathComponent(".build/checkouts", isDirectory: true)
        var found: [String] = []

        // A bounded descent rather than a recursive enumeration: `.build/checkouts` holds
        // every dependency's whole source tree, and walking it would cost thousands of
        // stats to answer a question the layout already answers in four levels.
        let resolved = directoryContents(manager, at: checkouts)

        // The project itself, on the same footing as any dependency. A `.systemLibrary` target
        // is declared in the package that consumes it and commits its modulemap in-tree, so it
        // never appears under `.build/checkouts` — reading only the checkouts made a package's
        // own C target invisible, and every fence importing it stopped at
        // `missing required module`. The descent is identical; only the starting set widens.
        //
        // Path-based dependencies widen it again: `.package(path: "../Sibling")` is never
        // checked out, so it is neither the project root nor a checkout. SwiftPM records
        // those in `.build/workspace-state.json`, which is where they are read from.
        let packages = [projectRoot] + resolved + localDependencies(projectRoot: projectRoot)
        for package in packages {
            // SwiftPM does not require the directory to be called `Sources`, and a dependency's
            // layout is not ours to choose. `mlx-swift` uses `Source`, singular; C-heavy
            // packages wrapped for SwiftPM sometimes use `src`. Hardcoding one spelling made
            // every fence importing such a module stop at a barrier — and the barrier said the
            // count meant nothing, correctly, while the cause was this function looking in a
            // directory that did not exist. Three `stat`s per package, against a wrong verdict.
            for spelling in ["Sources", "Source", "src"] {
                let sources = package.appendingPathComponent(spelling, isDirectory: true)
                let targets = directoryContents(manager, at: sources)
                for target in targets {
                    for directory in [target.appendingPathComponent("include", isDirectory: true), target] {
                        // SAFETY: CLI tool checks a dependency checkout for a C target's modulemap
                        if manager.fileExists(atPath: directory.appendingPathComponent("module.modulemap").path) {
                            found.append(directory.path)
                        }
                    }
                }
            }
        }

        return found.sorted() + configuration.docCode.headerSearchPaths
    }

    /// Directories of path-based dependencies, from SwiftPM's workspace state.
    ///
    /// A `.package(path:)` dependency is never copied into `.build/checkouts`, so a search
    /// of the checkouts cannot see it. SwiftPM records it in `.build/workspace-state.json`
    /// with `kind` `fileSystem` and an absolute location.
    ///
    /// - Parameter projectRoot: The package being audited.
    /// - Returns: Absolute directories of local dependencies, or empty when there are none
    ///   — which is the ordinary case, and not an error.
    static func localDependencies(projectRoot: URL) -> [URL] {
        let state = projectRoot.appendingPathComponent(".build/workspace-state.json")

        // Two failures were being discarded under one justification that covered only the
        // first. A package that has never been built has no workspace state — ordinary, and
        // handled below. But `JSONSerialization` can only fail on a file that *exists*, and a
        // malformed workspace state silently narrows the set of targets this checker examines.
        // Reporting fewer findings because a file could not be parsed, while still reporting
        // success, is the failure mode a coverage note exists to prevent.
        // Absence is the ordinary case — a package that has never been built, or that has no
        // path dependencies — so it is answered before any error handling rather than by a
        // catch that would have to stay silent to express it.
        guard FileManager.default.fileExists(atPath: state.path) else { return [] }

        let data: Data
        do {
            data = try Data(contentsOf: state)
        } catch {
            Self.logger.warning(
                "Could not read \(state.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public). Local dependency targets will not be audited."
            )
            return []
        }

        let parsed: Any
        do {
            parsed = try JSONSerialization.jsonObject(with: data)
        } catch {
            Self.logger.warning(
                "Malformed \(state.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public). Local dependency targets will not be audited."
            )
            return []
        }

        guard let root = parsed as? [String: Any],
              let object = root["object"] as? [String: Any],
              let dependencies = object["dependencies"] as? [[String: Any]] else {
            Self.logger.warning(
                "\(state.lastPathComponent, privacy: .public) has no 'object.dependencies' array. Local dependency targets will not be audited."
            )
            return []
        }

        var found: [URL] = []
        for dependency in dependencies {
            guard let reference = dependency["packageRef"] as? [String: Any],
                  let kind = reference["kind"] as? String,
                  kind == "fileSystem" || kind == "local",
                  let location = reference["location"] as? String else { continue }
            found.append(URL(fileURLWithPath: location))
        }
        return found
    }

    /// Modulemaps SwiftPM generated for C targets that do not ship one.
    ///
    /// Separate from ``headerSearchPaths(projectRoot:configuration:)`` because they need a
    /// different flag: a generated modulemap names its umbrella header by absolute path and
    /// lives nowhere near it, so a header search path cannot find it and
    /// `-fmodule-map-file=` must name it outright.
    ///
    /// Both layouts are accepted, for the same reason
    /// ``ArticleDiscovery/moduleSearchPath(projectRoot:moduleName:configuration:)`` accepts
    /// both: which one is on disk is a property of the SwiftPM version, not of the project.
    ///
    /// - Returns: Absolute paths of every generated modulemap, or an empty array when the
    ///   package has none — which is the ordinary case for a package with no C dependencies.
    static func generatedModuleMaps(projectRoot: URL) -> [String] {
        let manager = FileManager.default
        var found: [String] = []

        // Swift Build: one directory of `<Target>.modulemap`.
        let generated = projectRoot.appendingPathComponent(
            ".build/out/Intermediates.noindex/GeneratedModuleMaps", isDirectory: true)
        found += directoryContents(manager, at: generated)
            .filter { $0.pathExtension == "modulemap" }
            .map(\.path)

        // Classic llbuild: `<Target>.build/module.modulemap` beside the products.
        let debug = projectRoot.appendingPathComponent(".build/debug", isDirectory: true)
        for directory in directoryContents(manager, at: debug) {
            guard directory.pathExtension == "build" else { continue }
            let modulemap = directory.appendingPathComponent("module.modulemap")
            // SAFETY: CLI tool checks the project's own build tree for a generated modulemap
            if manager.fileExists(atPath: modulemap.path) {
                found.append(modulemap.path)
            }
        }

        return found.sorted()
    }

    /// A digest of the whole configuration, so any knob change invalidates the cache.
    static func configurationSalt(_ configuration: Configuration) -> String {
        CheckerFingerprint.canonicalSalt(configuration) ?? ""
    }

    /// Paths of the built module's artefacts, whichever SwiftPM layout produced them.
    static func builtModuleFiles(searchPath: String, moduleName: String) -> [String] {
        let base = URL(fileURLWithPath: searchPath)
        let manager = FileManager.default
        var found: [String] = []
        for directory in [base, base.appendingPathComponent("Modules", isDirectory: true)] {
            for suffix in ["swiftmodule", "swiftinterface", "swiftdoc"] {
                let candidate = directory.appendingPathComponent("\(moduleName).\(suffix)")
                // SAFETY: CLI tool hashes the project's own built module as a cache input
                if manager.fileExists(atPath: candidate.path) {
                    found.append(candidate.path)
                }
            }
        }
        return found
    }

    /// Runs the check against the current directory.
    public func check(configuration: Configuration) async throws -> CheckResult {
        try await check(
            projectRoot: configuration.resolvedProjectRoot,
            configuration: configuration)
    }

    /// Runs the check against a given project root.
    ///
    /// - Parameters:
    ///   - projectRoot: The package root.
    ///   - configuration: The gate configuration.
    /// - Returns: A result carrying one diagnostic per finding plus, always, a coverage note
    ///   per article — fences *found* reported separately from fences *checked*, because a
    ///   gate that under-reports its own coverage is indistinguishable from one that passes.
    public func check(projectRoot: URL, configuration: Configuration) async throws -> CheckResult {
        let start = ContinuousClock.now

        let catalogues = ArticleDiscovery.catalogues(projectRoot: projectRoot, configuration: configuration)
        guard !catalogues.isEmpty else {
            return CheckResult(
                checkerId: id,
                status: .skipped,
                diagnostics: [
                    Diagnostic(
                        severity: .note,
                        message: "No .docc catalogue found; nothing to compile.",
                        ruleId: "doc-code-skip")
                ],
                duration: ContinuousClock.now - start)
        }

        var diagnostics: [Diagnostic] = []
        var audited = 0
        var totalExempt = 0

        for catalogue in catalogues {
            // Without the module every article fails with `no such module` — a wall of
            // findings about this checker's own environment, indistinguishable at a glance
            // from findings about the documentation. `resolve` says what actually happened.
            let environment = DocCatalogueEnvironment.resolve(
                projectRoot: projectRoot, catalogue: catalogue,
                configuration: configuration, checkerId: id)
            diagnostics += environment.notes
            guard let options = environment.options else { continue }

            let verdicts = await audit(catalogue.articles, options: options)
            // An article stopped by a toolchain mismatch was not audited: counting it would
            // let a run that examined nothing report `.passed` beside its warnings.
            audited += verdicts.filter { !ToolchainMismatch.matches($0.barrier) }.count
            for verdict in verdicts {
                totalExempt += verdict.fencesExempt
                diagnostics += Self.diagnostics(for: verdict)
            }

            if configuration.docCode.tutorials {
                let (tutorialDiagnostics, count) = Self.auditTutorials(in: catalogue, options: options, configuration: configuration)
                diagnostics += tutorialDiagnostics
                audited += count
            } else {
                diagnostics.append(
                    Diagnostic(
                        severity: .note,
                        message: "Tutorials were not examined for \(catalogue.moduleName): docCode.tutorials is off.",
                        ruleId: "doc-code.tutorial-coverage"))
            }
        }

        if let ceiling = configuration.docCode.exemptionCeiling, totalExempt > ceiling {
            diagnostics.append(
                Diagnostic(
                    severity: .warning,
                    message: """
                        \(totalExempt) blocks are marked <!-- docs:illustrative -->, above the \
                        configured ceiling of \(ceiling). Every exemption is a hypothesis about \
                        the document; a cluster of them sharing one construct is usually a fact \
                        about the tool instead.
                        """,
                    ruleId: "doc-code.exemptions"))
        }

        diagnostics = ToolchainMismatch.collapse(diagnostics)
        let failed = diagnostics.contains { $0.severity == .error }
        Self.logger.info("doc-code audited \(audited, privacy: .public) articles")

        // Nothing was compiled, so there is nothing to pass. Reporting `.passed` here would
        // be the worst available answer: a green check that means only that the module was
        // never built.
        let status: CheckResult.Status = failed ? .failed : (audited == 0 ? .skipped : .passed)

        return CheckResult(
            checkerId: id,
            status: status,
            diagnostics: diagnostics,
            duration: ContinuousClock.now - start)
    }

    /// Audits the tutorials of a module's catalogues, and says what was left unreferenced.
    ///
    /// - Returns: The diagnostics, and how many tutorials were audited (so a run that examined nothing is still reported as such).
    static func auditTutorials(
        in catalogue: Catalogue, options: DocCodeAuditOptions, configuration: Configuration
    ) -> (diagnostics: [Diagnostic], audited: Int) {
        var diagnostics: [Diagnostic] = []
        var audited = 0
        for directory in catalogue.directories {
            let tutorials = TutorialDiscovery.tutorials(under: directory, excluding: configuration.excludePatterns)
            for tutorial in tutorials {
                do {
                    let verdict = try TutorialAuditor.audit(tutorial: tutorial, catalogue: directory, options: options)
                    diagnostics += Self.diagnostics(for: verdict)
                    audited += 1
                } catch {
                    logger.error("A tutorial could not be read: \(error.localizedDescription, privacy: .public)")
                    diagnostics.append(
                        Diagnostic(
                            severity: .error,
                            message: "The tutorial could not be read, so its code was not checked: \(error.localizedDescription)",
                            filePath: tutorial.path,
                            ruleId: "doc-code.tutorial-unreadable"))
                }
            }
            if !tutorials.isEmpty {
                for leftover in TutorialAuditor.unreferencedResources(in: directory, tutorials: tutorials) {
                    diagnostics.append(
                        Diagnostic(
                            severity: .warning,
                            message: "No @Code in this catalogue's tutorials names this file, so nothing shows it and nothing checks it.",
                            filePath: leftover.path,
                            ruleId: "doc-code.tutorial-unreferenced-resource",
                            suggestedFix: "Reference it from a step, or delete it."))
                }
            }
        }
        return (diagnostics, audited)
    }

    /// The diagnostics for one tutorial: its coverage first and always, then each problem.
    ///
    /// - Parameters:
    ///   - verdict: The tutorial's verdict.
    ///   - compiler: Names the compiler, asked only when a toolchain mismatch is reported,
    ///     because answering spawns it.
    static func diagnostics(
        for verdict: TutorialVerdict,
        compiler: () -> String = { Toolchain.compilerDescription() }
    ) -> [Diagnostic] {
        var diagnostics = [
            Diagnostic(
                severity: .note,
                message: "\(verdict.directives) @Code directive(s), \(verdict.filesChecked) code file(s) compiled.",
                filePath: verdict.tutorialPath,
                ruleId: "doc-code.tutorial-coverage")
        ]
        if let barrier = verdict.barrier, ToolchainMismatch.matches(barrier) {
            // A tooling fact: the located copy of the barrier is not a problem with the step.
            diagnostics.append(ToolchainMismatch.diagnostic(
                barrier: barrier, checkerId: "doc-code", compiler: compiler()))
            return diagnostics + Self.problemDiagnostics(
                for: verdict, excluding: barrier)
        }
        if let barrier = verdict.barrier {
            diagnostics.append(
                Diagnostic(
                    severity: .error,
                    message: "Compilation of the tutorial's code stopped at a barrier: \(barrier). Nothing behind it was checked.",
                    filePath: verdict.tutorialPath,
                    ruleId: "doc-code.tutorial-barrier",
                    suggestedFix: "Resolve the import; a tutorial whose code cannot be loaded has not been checked."))
        }
        return diagnostics + Self.problemDiagnostics(for: verdict, excluding: nil)
    }

    /// One error per problem in `verdict`, leaving out a build failure whose message is
    /// `excluded` — the located copy of a barrier already reported as something else.
    private static func problemDiagnostics(
        for verdict: TutorialVerdict, excluding excluded: String?
    ) -> [Diagnostic] {
        var diagnostics: [Diagnostic] = []
        for problem in verdict.problems
        where !(problem.kind == .doesNotBuild && problem.message == excluded) {
            let rule: String
            let message: String
            switch problem.kind {
            case .missingResource:
                rule = "doc-code.tutorial-missing-resource"
                message = problem.message
            case .doesNotBuild:
                rule = "doc-code.tutorial-does-not-build"
                message = "\(problem.file ?? "the code file"), line \(problem.fileLine ?? 0): \(problem.message)"
            case .previousMismatch:
                rule = "doc-code.tutorial-previous-mismatch"
                message = problem.message
            case .unparseable:
                rule = "doc-code.tutorial-unparseable"
                message = problem.message
            }
            diagnostics.append(
                Diagnostic(
                    severity: .error, message: message, filePath: verdict.tutorialPath, lineNumber: problem.line, ruleId: rule,
                    suggestedFix: "Fix the code file or the @Code that names it; do not exempt it."))
        }
        return diagnostics
    }

    /// Audits articles concurrently, bounded by the machine's processor count.
    ///
    /// Sorted by path afterwards rather than gathered in order: completion order is a
    /// property of the machine, and a report whose findings move between runs is one nobody
    /// can diff.
    private func audit(_ articles: [URL], options: DocCodeAuditOptions) async -> [ArticleVerdict] {
        let sendableOptions = options
        let verdicts = await BoundedConcurrency.map(articles) {
            Self.auditSafely($0, options: sendableOptions)
        }
        return verdicts.sorted { $0.articlePath < $1.articlePath }
    }

    /// Audits one article, turning an unreadable file into a dropped article rather than a
    /// failed run — the rest of the catalogue is still worth checking.
    private static func auditSafely(_ article: URL, options: DocCodeAuditOptions) -> ArticleVerdict? {
        do {
            return try ArticleAuditor.audit(article: article, options: options)
        } catch {
            logger.warning("Could not audit \(article.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    // MARK: - Reporting

    /// Turns one article's verdict into diagnostics.
    ///
    /// Errors are grouped by root cause rather than listed one per site. One article
    /// reported 63 errors and had five root causes, one of which — a single missing setup
    /// block defining `q1` — accounted for 52 of them. The raw count ranked it as the third
    /// worst article in the catalogue when it was about an hour's work, and the headline is
    /// what people plan from.
    ///
    /// A barrier that is a compiler-version mismatch is reported as the tooling fact it is
    /// — see ``ToolchainMismatch`` — and its located copy is not reported against the
    /// `import` line.
    ///
    /// - Parameters:
    ///   - verdict: The article's verdict.
    ///   - compiler: Names the compiler, asked only when a toolchain mismatch is reported,
    ///     because answering spawns it.
    static func diagnostics(
        for verdict: ArticleVerdict,
        compiler: () -> String = { Toolchain.compilerDescription() }
    ) -> [Diagnostic] {
        var diagnostics: [Diagnostic] = []
        let path = verdict.articlePath

        // Coverage first, and always — pass or fail. Derived from the verdict rather
        // than restated from its fields, so a barriered article cannot report the
        // fences it handed to an aborted compile as fences it checked.
        diagnostics.append(
            Diagnostic(
                severity: .note,
                message: verdict.coverage.summary,
                filePath: path,
                ruleId: "doc-code.coverage"))

        if let barrier = verdict.barrier, ToolchainMismatch.matches(barrier) {
            diagnostics.append(ToolchainMismatch.diagnostic(
                barrier: barrier, checkerId: "doc-code", compiler: compiler()))
            return diagnostics + compileDiagnostics(for: verdict, excluding: barrier)
        }

        if let barrier = verdict.barrier {
            diagnostics.append(
                Diagnostic(
                    severity: .error,
                    message: """
                        Compilation stopped at a barrier: \(barrier). Every error behind it is \
                        invisible, so this article's error count means nothing until the \
                        barrier is resolved.
                        """,
                    filePath: path,
                    ruleId: "doc-code.barrier",
                    suggestedFix: """
                        Resolve the import rather than exempting past it. An exemption at a \
                        barrier does not hide one block — it hides everything behind it.
                        """))
        }

        for collision in verdict.collisions {
            let sites = collision.articleLines.map(String.init).joined(separator: ", ")
            diagnostics.append(
                Diagnostic(
                    severity: .error,
                    message: """
                        '\(collision.name)' is declared \(collision.articleLines.count)× at file \
                        scope (\(collision.kind), lines \(sites)). The article is one program, so \
                        these are the same binding.
                        """,
                    filePath: path,
                    lineNumber: collision.articleLines.first,
                    ruleId: "doc-code.collision",
                    suggestedFix: """
                        Rename all but the first — take the suffix from the nearest enclosing \
                        heading, and check the candidate against the module's own symbols. Do \
                        not mark the block illustrative; a name reused for two different things \
                        confuses a reader too.
                        """))
        }

        diagnostics += compileDiagnostics(for: verdict)
        return diagnostics
    }

    /// Compile errors, with `cannot find X in scope` clustered by symbol.
    ///
    /// - Parameters:
    ///   - verdict: The article's verdict.
    ///   - excluded: A message to leave out — the located copy of a barrier already
    ///     reported as something other than a compile error — or `nil`.
    static func compileDiagnostics(
        for verdict: ArticleVerdict, excluding excluded: String? = nil
    ) -> [Diagnostic] {
        let path = verdict.articlePath
        var undefined: [String: [Int]] = [:]
        var others: [ArticleVerdict.CompileError] = []

        for error in verdict.compileErrors where error.message != excluded {
            if let symbol = Self.undefinedSymbol(in: error.message) {
                undefined[symbol, default: []].append(error.articleLine)
            } else {
                others.append(error)
            }
        }

        var diagnostics: [Diagnostic] = []
        for (symbol, lines) in undefined.sorted(by: { $0.value.count > $1.value.count }) {
            diagnostics.append(
                Diagnostic(
                    severity: .error,
                    message: """
                        Nothing in this article defines '\(symbol)' — \(lines.count) \
                        site\(lines.count == 1 ? "" : "s").
                        """,
                    filePath: path,
                    lineNumber: lines.min(),
                    ruleId: "doc-code.undefined-symbol",
                    suggestedFix: """
                        Add the setup block that defines it, or repoint the reference. Do not \
                        satisfy it with the nearest type-compatible symbol already in scope: \
                        that compiles and prints a wrong number.
                        """))
        }

        for error in others {
            // Downstream noise once a root symbol is unresolved — every instance measured so
            // far has been a shadow of an undefined statement rather than a defect of its own.
            if !undefined.isEmpty, error.message.contains("could not be inferred") { continue }
            diagnostics.append(
                Diagnostic(
                    severity: .error,
                    message: error.message,
                    filePath: path,
                    lineNumber: error.articleLine,
                    ruleId: "doc-code.compile-error",
                    suggestedFix: """
                        Fix the code, or mark the block <!-- docs:illustrative --> if it is \
                        genuinely a fragment rather than an example.
                        """))
        }

        return diagnostics
    }

    /// The symbol named by a `cannot find 'X' in scope` diagnostic.
    static func undefinedSymbol(in message: String) -> String? {
        guard message.hasPrefix("cannot find ") else { return nil }
        guard let open = message.firstIndex(of: "'") else { return nil }
        let rest = message[message.index(after: open)...]
        guard let close = rest.firstIndex(of: "'") else { return nil }
        return String(rest[rest.startIndex..<close])
    }
}
