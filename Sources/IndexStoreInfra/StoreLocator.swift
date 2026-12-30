import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import QualityGateLogging
import QualityGateCore

/// Locates and ensures freshness of compiler index stores for Swift projects.
///
/// Supports SwiftPM (auto-build), Xcode (DerivedData lookup), and
/// xcworkspace project types. Plain directories return `nil`.
public enum StoreLocator {
    private static let logger = Logger(subsystem: "com.quality-gate", category: "StoreLocator")

    /// Errors thrown during index-store location or build operations.
    public enum Error: LocalizedError {
        case buildFailed(String)
        /// No fresh index store exists and `--no-index-build` (`QG_NO_INDEX_BUILD`) forbids
        /// building one. Index-backed checkers catch this and degrade to AST-only analysis.
        case indexBuildSkipped
        /// A human-readable description of the failure.
        public var errorDescription: String? {
            switch self {
            case .buildFailed(let s):
                return "swift build (index-store) failed: \(s)"
            case .indexBuildSkipped:
                return "no fresh index store and --no-index-build set; skipping index-backed analysis"
            }
        }
    }

    /// A located index store, plus whether we believe it is stale relative
    /// to the current source tree.
    public struct LocatedStore: Sendable {
        /// File-system URL of the discovered index store directory.
        public var url: URL
        /// Whether the store is outdated relative to current sources.
        public var isStale: Bool
        /// The measurement backing `isStale`, when one could be taken.
        ///
        /// Nil only for stores built through the legacy `init(url:isStale:)`, where the caller
        /// asserted a verdict instead of measuring one. A checker that wants to report *why*
        /// a store is stale — the two timestamps a barrier must carry — reads this.
        public var measurement: IndexFreshnessMeasurement?

        /// Creates a located store with an asserted staleness flag and no measurement.
        public init(url: URL, isStale: Bool) {
            self.url = url
            self.isStale = isStale
            self.measurement = nil
        }

        /// Creates a located store whose staleness is derived from a measurement.
        ///
        /// - Parameters:
        ///   - url: The store directory.
        ///   - measurement: The comparison of index units against sources. Only
        ///     `.measured` can make a store stale: an index that could not be dated is
        ///     unmeasured, which is a different statement from current.
        public init(url: URL, measurement: IndexFreshnessMeasurement) {
            self.url = url
            self.measurement = measurement
            switch measurement {
            case .measured(let freshness): self.isStale = freshness.isStale
            case .noIndexUnits, .noSources: self.isStale = false
            }
        }
    }

    /// Locate an index store appropriate to a `ProjectKind`.
    ///
    /// - Parameters:
    ///   - projectKind: The detected project layout.
    ///   - excludePatterns: Patterns whose files must not count toward the source timestamp,
    ///     so an excluded file cannot make an index look stale.
    ///   - traits: The package traits the run builds with — `Configuration.traits`. A SwiftPM
    ///     store is built with them and is not reused when it was built with others.
    /// - Returns: The located store, or nil when the layout has none.
    public static func locate(
        projectKind: ProjectKind,
        excludePatterns: [String] = [],
        traits: [String] = []
    ) throws -> LocatedStore? {
        switch projectKind {
        case .swiftPM(let packageRoot):
            let url = try ensureFresh(packageRoot: packageRoot, traits: traits)
            // Measured, not asserted. `ensureFresh` cannot guarantee what this claims:
            // `needsRebuild` stats the top-level store directory, whose mtime does not move
            // when a unit nested under `v5/units` is rewritten — on this repository that
            // directory sat eight days behind the units inside it.
            return located(store: url, projectRoot: packageRoot, excludePatterns: excludePatterns)

        case .xcode(let projectFile, let root):
            return locateXcode(file: projectFile, root: root, excludePatterns: excludePatterns)

        case .xcworkspace(let workspaceFile, let root):
            return locateXcode(file: workspaceFile, root: root, excludePatterns: excludePatterns)

        case .plain:
            return nil
        }
    }

    /// Builds a `LocatedStore` by measuring `store` against the sources under `projectRoot`.
    ///
    /// The whole project tree is walked, not a named list of target directories. SwiftPM
    /// target paths are configurable, so `Sources`/`Tests` is a guess about a layout rather
    /// than a fact about one — and a guess that is wrong in the *fresh* direction fails
    /// silently, which is the failure this whole type exists to remove. `SourceWalker` already
    /// owns this project's single definition of what is not source (`.build`, `.git`,
    /// `DerivedData`, Xcode containers, and the rest), so dependency checkouts and build
    /// products stay out without a second skip list being invented here.
    ///
    /// Test sources are in scope, and must be: `unreachable` roots every symbol in a test
    /// target because the test runner is the implicit entry point, so adding or deleting a
    /// test is precisely the edit that changes reachability. Measuring against product code
    /// alone would leave that edit unable to invalidate the index it changes the meaning of.
    ///
    /// - Parameters:
    ///   - store: The index store directory, as returned by the locator — never a fixed path,
    ///     since a package can hold several stores of differing ages and only the one actually
    ///     read says anything about the answer.
    ///   - projectRoot: The project root to walk.
    ///   - excludePatterns: Patterns excluded from the source timestamp.
    /// - Returns: A store carrying its measurement.
    static func located(
        store: URL,
        projectRoot: URL,
        excludePatterns: [String]
    ) -> LocatedStore {
        LocatedStore(
            url: store,
            measurement: IndexFreshness.measure(
                storeURL: store,
                sourceRoots: [projectRoot],
                excludePatterns: excludePatterns
            )
        )
    }

    private static func locateXcode(
        file: URL,
        root: URL,
        excludePatterns: [String]
    ) -> LocatedStore? {
        let name = file.deletingPathExtension().lastPathComponent
        guard let url = locateInDerivedData(
            projectName: name,
            projectPath: file,
            derivedDataRoot: defaultDerivedDataRoot()
        ) else { return nil }
        // Xcode's DerivedData store keeps its units at the same `v5/units` path, so the same
        // measurement applies. It previously used `isIndexStoreStale`, which compares against
        // the store directory and so cannot see a rewritten unit — the defect that made the
        // SwiftPM path's asserted freshness invisible for as long as it was.
        return located(store: url, projectRoot: root, excludePatterns: excludePatterns)
    }

    // MARK: - Xcode scheme parsing

    /// Parse the JSON output of `xcodebuild -list -json` and return the
    /// first scheme.
    public static func firstScheme(fromXcodebuildListJSON data: Data) throws -> String {
        struct Listing: Decodable {
            struct Container: Decodable { let schemes: [String] }
            let project: Container?
            let workspace: Container?
        }
        let listing = try JSONDecoder().decode(Listing.self, from: data)
        let schemes = listing.project?.schemes ?? listing.workspace?.schemes ?? []
        guard let first = schemes.first else {
            throw Error.buildFailed("xcodebuild -list reported no schemes")
        }
        return first
    }

    /// Configuration for the optional Xcode auto-build path.
    public struct XcodebuildOptions: Sendable {
        /// Optional Xcode scheme name; auto-detected from the project when nil.
        public var scheme: String?
        /// Build destination platform string (e.g. "generic/platform=macOS").
        public var destination: String
        /// Build configuration name, typically "Debug" or "Release".
        public var configuration: String
        /// Directory where xcodebuild writes its DerivedData output.
        public var derivedDataPath: URL

        /// Creates xcodebuild options with the given parameters.
        public init(
            scheme: String? = nil,
            destination: String = "generic/platform=macOS",
            configuration: String = "Debug",
            derivedDataPath: URL
        ) {
            self.scheme = scheme
            self.destination = destination
            self.configuration = configuration
            self.derivedDataPath = derivedDataPath
        }

        /// Returns default xcodebuild options using a `.build/xcode-derived` subdirectory under `rootURL`.
        public static func defaults(rootURL: URL) -> XcodebuildOptions {
            XcodebuildOptions(
                derivedDataPath: rootURL.appendingPathComponentUnstatted(".build/xcode-derived")
            )
        }
    }

    /// Drive `xcodebuild build` to produce a fresh index store.
    public static func runXcodebuild(
        projectKind: ProjectKind,
        options: XcodebuildOptions
    ) throws -> URL {
        let (flag, file): (String, URL)
        switch projectKind {
        case .xcode(let f, _):       (flag, file) = ("-project", f)
        case .xcworkspace(let f, _): (flag, file) = ("-workspace", f)
        case .swiftPM, .plain:
            throw Error.buildFailed("runXcodebuild called for non-Xcode project")
        }

        let scheme = try options.scheme ?? listFirstScheme(flag: flag, filePath: file)

        let result = try ProcessRunner.run(
            "/usr/bin/env",
            arguments: [
                "xcodebuild", "build",
                flag, file.path,
                "-scheme", scheme,
                "-configuration", options.configuration,
                "-destination", options.destination,
                "-derivedDataPath", options.derivedDataPath.path,
                "COMPILER_INDEX_STORE_ENABLE=YES",
            ],
            // xcodebuild resolves packages with git; a hook's GIT_DIR must not reach it.
            environment: ChildProcessEnvironment.forBuildTool,
            mergeStderr: true
        )
        if result.exitCode != 0 {
            let tail = result.stdout.suffix(2000)
            throw Error.buildFailed("xcodebuild build exited \(result.exitCode): \(tail)")
        }

        let store = options.derivedDataPath.appendingPathComponentUnstatted("Index.noindex/DataStore")
        guard FileManager.default.fileExists(atPath: store.path) else { // SAFETY: CLI tool checks local index store path
            throw Error.buildFailed("xcodebuild succeeded but no index store at \(store.path)")
        }
        return store
    }

    private static func listFirstScheme(flag: String, filePath: URL) throws -> String {
        let result = try ProcessRunner.run(
            "/usr/bin/env",
            arguments: ["xcodebuild", "-list", "-json", flag, filePath.path],
            // xcodebuild resolves packages with git; a hook's GIT_DIR must not reach it.
            environment: ChildProcessEnvironment.forBuildTool
        )
        if result.exitCode != 0 {
            throw Error.buildFailed("xcodebuild -list exited \(result.exitCode)")
        }
        guard let data = result.stdout.data(using: .utf8) else {
            throw Error.buildFailed("xcodebuild -list produced non-UTF-8 output")
        }
        return try firstScheme(fromXcodebuildListJSON: data)
    }

    // MARK: - DerivedData location

    /// Find a usable Xcode-emitted index store under `derivedDataRoot`.
    public static func locateInDerivedData(
        projectName: String,
        projectPath: URL,
        derivedDataRoot: URL
    ) -> URL? {
        let fm = FileManager.default
        let sanitized = projectName.replacingOccurrences(of: " ", with: "_")
        let entries: [String]
        do {
            entries = try fm.contentsOfDirectory(atPath: derivedDataRoot.path) // SAFETY: CLI tool scans local DerivedData
        } catch {
            logger.warning("Could not list DerivedData at \(derivedDataRoot.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return nil
        }
        var matches: [(URL, Date)] = []
        for entry in entries {
            guard let dash = entry.lastIndex(of: "-") else { continue }
            let prefix = String(entry[..<dash])
            guard prefix == sanitized else { continue }

            let entryDir = derivedDataRoot.appendingPathComponentUnstatted(entry)
            let store = entryDir.appendingPathComponentUnstatted("Index.noindex/DataStore")
            guard fm.fileExists(atPath: store.path) else { continue } // SAFETY: CLI tool checks local index store path

            let infoPlist = entryDir.appendingPathComponent("info.plist")
            if recordsOtherWorkspace(infoPlist: infoPlist, projectPath: projectPath) { continue }
            matches.append((store, storeModificationDate(store)))
        }
        return matches.max(by: { $0.1 < $1.1 })?.0
    }

    /// Whether a DerivedData entry's `info.plist` names a workspace other than `projectPath`.
    ///
    /// An unreadable or malformed plist names none, and is logged.
    private static func recordsOtherWorkspace(infoPlist: URL, projectPath: URL) -> Bool {
        do {
            let data = try Data(contentsOf: infoPlist)
            let plist: Any
            do {
                plist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
            } catch {
                logger.warning("Malformed plist at \(infoPlist.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
                plist = [:] as [String: Any]
            }
            guard let dict = plist as? [String: Any],
                  let ws = dict["WorkspacePath"] as? String else { return false }
            let canonicalWS = URL(fileURLWithPath: ws).resolvingSymlinksInPath().path
            let canonicalProj = projectPath.resolvingSymlinksInPath().path
            return canonicalWS != canonicalProj
        } catch {
            logger.warning("Could not read info.plist at \(infoPlist.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// The index store's modification date, or `distantPast` (logged) when it cannot be read.
    private static func storeModificationDate(_ store: URL) -> Date {
        do {
            let attrs = try FileManager.default.attributesOfItem(atPath: store.path) // SAFETY: CLI tool reads local index store attributes
            return (attrs[.modificationDate] as? Date) ?? .distantPast
        } catch {
            logger.warning("Could not read attributes for \(store.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return .distantPast
        }
    }

    // MARK: - Staleness checking

    /// Conservative staleness check: store is stale if any `.swift` file
    /// under `sourcesRoot` is newer than the store directory.
    public static func isIndexStoreStale(store: URL, sourcesRoot: URL) -> Bool {
        guard let storeMtime = mtime(of: store) else { return true }
        guard let newest = newestSwiftMtime(under: sourcesRoot) else { return false }
        return newest > storeMtime
    }

    /// Returns the standard Xcode DerivedData directory for the current user.
    public static func defaultDerivedDataRoot() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponentUnstatted("Library/Developer/Xcode/DerivedData")
    }

    // MARK: - Where the store lives

    /// The directory the gate builds its own index store into.
    ///
    /// The single definition of this path. Anything that needs to know where a store is —
    /// the locator, the freshness probe, `doctor` — asks here rather than composing the
    /// path itself. `Doctor` used to keep its own list of three, none of which this type
    /// has ever written to, and so reported "none found" against a store holding 2,572
    /// units that three checkers were querying in the same run.
    public static func indexBuildDirectory(packageRoot: URL) -> URL {
        packageRoot.appendingPathComponentUnstatted(".build/index-build")
    }

    /// The unit records inside an index store.
    ///
    /// `v5/units` is the layout every consumer needs — freshness is judged on it, unit
    /// counts are read from it — and it was being composed independently in three places.
    /// One of them measured store *age* on the store root instead, which reported a
    /// current store as 407 hours stale.
    public static func unitsDirectory(in store: URL) -> URL {
        store.appendingPathComponent("v5/units", isDirectory: true)
    }

    /// The index store the gate builds and owns for `packageRoot`.
    public static func managedStore(packageRoot: URL) -> URL {
        indexBuildDirectory(packageRoot: packageRoot).appendingPathComponentUnstatted("index-store")
    }

    /// The store an index-backed checker would query right now, or `nil` if there is none.
    ///
    /// Consults the same candidates as ``ensureFresh(packageRoot:traits:)``, in the same order —
    /// swiftbuild's own store first, then the managed one — and **never compiles**. A
    /// diagnostic must be able to ask where the store is without a full index build
    /// happening as a side effect of the question.
    ///
    /// Note that an existing store is not necessarily a *useful* one: a store can hold
    /// nothing but Clang module units because its build failed before reaching the
    /// package's own Swift code. Callers that care report unit counts, not mere existence.
    public static func locateExisting(packageRoot: URL) -> URL? {
        if let swiftbuildStore = freshSwiftbuildStore(packageRoot: packageRoot) {
            // Read-only: an incomplete store is reported as it is. Completing it means
            // compiling, which is `ensureFresh`'s job and not a diagnostic's.
            return swiftbuildStore
        }
        let managed = managedStore(packageRoot: packageRoot)
        // SAFETY: read-only existence check on a path inside the project directory
        return FileManager.default.fileExists(atPath: managed.path) ? managed : nil
    }

    /// True when the package declares tests that `store` does not cover.
    ///
    /// swiftbuild index-while-builds only what a *normal* `swift build` compiles, and that
    /// excludes test targets. The resulting store is fresh, useful, and still unable to
    /// answer a question about a test file — which is how eight of ten surviving self-call
    /// findings in a 22-package survey ended up in test suites, decided syntactically.
    ///
    /// Test modules are named by convention (`FooTests`), so their unit records carry it.
    /// A package with no `Tests` directory is never "missing" anything.
    static func storeMissesTestTargets(packageRoot: URL, store: URL) -> Bool {
        let fm = FileManager.default
        // SAFETY: read-only existence check inside the project directory
        guard fm.fileExists(atPath: packageRoot.appendingPathComponent("Tests").path) else {
            return false
        }
        // An unreadable units directory is treated as "not covered", so the enrichment is
        // retried rather than coverage being assumed that the store may not have.
        // Retrying is the safe direction, but an *unreadable* store retries on every run
        // forever while an absent one is enriched once. Both answer "not covered"; only
        // one of them is a loop, and it presents to the user as an unexplained slow gate.
        let entries: [String]
        do {
            entries = try fm.contentsOfDirectory(atPath: unitsDirectory(in: store).path)
        } catch {
            Self.logger.warning(
                "index store units are unreadable; treating tests as un-indexed and re-enriching on every run: \(error.localizedDescription, privacy: .public)")
            return true
        }
        return !entries.contains { $0.contains("Tests") }
    }

    /// Ask swiftbuild to index the test targets into its own store, in place.
    ///
    /// Deliberately *not* the dedicated `--build-system native` index build: that is a
    /// second full compile of the module graph, which is the cost fast path A exists to
    /// avoid. This is the ordinary build the developer would run anyway, with tests added,
    /// so an already-built package pays seconds rather than minutes.
    ///
    /// Best-effort. A package whose tests do not compile keeps the store it had; losing a
    /// working source index because a test target is broken would be a bad trade.
    ///
    /// - Returns: Whether the build succeeded, which is when the store can be said to have been
    ///   built with `traits`.
    @discardableResult
    private static func enrichSwiftbuildStore(packageRoot: URL, traits: [String]) -> Bool {
        // Enrichment is opportunistic: any failure leaves the existing store in place,
        // which is exactly the previous behaviour.
        // Keeping the working store is right; being unable to find out why the index never
        // covers tests is not. Debug, because a package whose tests do not build is a
        // legitimate everyday state.
        do {
            let result = try ProcessRunner.run(
                "/usr/bin/env",
                arguments: enrichmentArguments(packageRoot: packageRoot, traits: traits),
                // SwiftPM resolves packages with git; a hook's GIT_DIR must not reach it.
                environment: ChildProcessEnvironment.forBuildTool,
                mergeStderr: true)
            return result.exitCode == 0
        } catch {
            Self.logger.debug(
                "index enrichment could not build test targets; keeping the existing store: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// The ordinary, test-inclusive `swift build` that index-while-builds swiftbuild's store.
    ///
    /// With the run's traits: this build writes into the same `.build` as the `build` and
    /// `test` checkers, so a different trait set here would undo theirs, and the store would
    /// describe a package no other checker compiled.
    ///
    /// - Parameters:
    ///   - packageRoot: The package to build.
    ///   - traits: The configured package traits.
    /// - Returns: Arguments for `/usr/bin/env`, `swift` first.
    static func enrichmentArguments(packageRoot: URL, traits: [String]) -> [String] {
        ["swift", "build", "--build-tests", "--package-path", packageRoot.path]
            + PackageTraits.arguments(enabling: traits)
    }

    // MARK: - Which traits a store was built with

    /// Where the gate records the traits a store was last built with.
    ///
    /// One record per store, named after it (`.traits-out`, `.traits-index-store`), in the
    /// gate's own `.build/index-build`: swiftbuild's `.build/out` belongs to SwiftPM.
    static func indexTraitsMarker(for store: URL, packageRoot: URL) -> URL {
        indexBuildDirectory(packageRoot: packageRoot)
            .appendingPathComponentUnstatted(".traits-\(store.lastPathComponent)")
    }

    /// Whether `store` was built with exactly `traits`.
    ///
    /// Modification times say whether a store is older than the sources, and nothing about
    /// the build that wrote it. A store built without SwiftKeychain's `OAuth` stays newer than
    /// every source after the gate starts building with it, and would be read as current.
    ///
    /// No record reads as "no traits", which is what every store the gate built before this
    /// existed was built with — so a project that configures none sees no change at all.
    static func indexTraitsMatch(_ traits: [String], for store: URL, packageRoot: URL) -> Bool {
        let marker = indexTraitsMarker(for: store, packageRoot: packageRoot)
        let recorded = FileManager.default.contents(atPath: marker.path)
            .map { String(decoding: $0, as: UTF8.self) } ?? ""
        return recorded == traits.joined(separator: ",")
    }

    /// Records that `store` has just been built with `traits`.
    ///
    /// A failure to write is logged and costs one rebuild on the next run, which finds no
    /// matching record — the safe direction.
    static func recordIndexTraits(_ traits: [String], for store: URL, packageRoot: URL) {
        let marker = indexTraitsMarker(for: store, packageRoot: packageRoot)
        // Nothing to say, and nothing written into a project that never configured traits.
        if traits.isEmpty && !FileManager.default.fileExists(atPath: marker.path) { return }
        do {
            try FileManager.default.createDirectory(
                at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(traits.joined(separator: ",").utf8).write(to: marker)
        } catch {
            logger.warning("could not record the traits of the index store at \(store.path, privacy: .public); it will be rebuilt on the next run: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Ensure a fresh index store exists for `packageRoot`.
    ///
    /// Concurrent callers — e.g. two `quality-gate` runs in the same checkout — are
    /// serialized by an exclusive advisory file lock so that at most one `swift build`
    /// writes the index store at a time. Without this, two builds race to write the same
    /// store and a reader (or the builds themselves) can observe an empty/partial index —
    /// the flake that intermittently broke the cross-module index checkers.
    ///
    /// The lock is held for the whole decision, not only the build. A store a peer is still
    /// writing looks fresh early (its directory is newer than the sources, and a `*Tests` unit
    /// appears with the first test file), so an unlocked freshness check handed SwiftCLIKit's
    /// CI a census of 455 units where the finished build had 500, and `unreachable` reported a
    /// symbol whose only caller was in a module not yet indexed.
    ///
    /// - Parameters:
    ///   - packageRoot: The package whose store is wanted.
    ///   - traits: The package traits the run builds with. Defaulted so a caller with no
    ///     configuration keeps the behaviour it had; every checker passes its own.
    public static func ensureFresh(packageRoot: URL, traits: [String] = []) throws -> URL {
        try ensureFresh(
            packageRoot: packageRoot, traits: traits,
            noIndexBuild: ProcessInfo.processInfo.environment["QG_NO_INDEX_BUILD"] == "1")
    }

    /// ``ensureFresh(packageRoot:traits:)`` with `--no-index-build` decided by the caller.
    ///
    /// The environment is read in exactly one place, the public entry point. Its tests used to
    /// `setenv("QG_NO_INDEX_BUILD")` to reach this path, and that variable is process-wide:
    /// `IndexBuildLockTests`, running in parallel in another suite, then took the no-build path,
    /// skipped the lock, and failed the gate's own `test` checker intermittently.
    static func ensureFresh(packageRoot: URL, traits: [String], noIndexBuild: Bool) throws -> URL {
        let buildPath = indexBuildDirectory(packageRoot: packageRoot)
        // --no-index-build never builds and must not write into the project, not even a lock
        // file: a portfolio sweep reads stores as it finds them.
        if noIndexBuild {
            return try freshStore(packageRoot: packageRoot, buildPath: buildPath, traits: traits, noIndexBuild: true)
        }
        // SAFETY: CLI tool creates its local index-build directory to host the lock file
        try FileManager.default.createDirectory(at: buildPath, withIntermediateDirectories: true)
        return try withExclusiveLock(at: buildPath.appendingPathComponent(".index-build.lock")) {
            try freshStore(packageRoot: packageRoot, buildPath: buildPath, traits: traits, noIndexBuild: false)
        }
    }

    /// The body of ``ensureFresh(packageRoot:traits:)``, run while its caller holds the
    /// index-build lock, or under `--no-index-build`, which builds nothing.
    ///
    /// `noIndexBuild` is decided once, by ``ensureFresh(packageRoot:traits:)``, and handed in.
    static func freshStore(
        packageRoot: URL, buildPath: URL, traits: [String], noIndexBuild: Bool
    ) throws -> URL {
        // Fast path A — reuse swiftbuild's own index store. Swift 6.4+ SwiftPM (the
        // `swiftbuild`/XCBuild default) index-while-builds a queryable store to
        // `.build/out/v5` during the *normal* build, so when that store exists and is
        // current there is nothing to do: we skip the dedicated index compile entirely
        // (which would otherwise be a full second build of the whole module graph — the
        // double-compile that dominated gate wall-time). Native toolchains (< 6.4) do NOT
        // index without `-index-store-path`, so `.build/out` is absent there and we fall
        // through to the dedicated, locked index build below.
        if let reused = reusableSwiftbuildStore(packageRoot: packageRoot, traits: traits, noIndexBuild: noIndexBuild) {
            return reused
        }

        // On a toolchain whose ordinary build indexes, an absent store means no build has
        // run — not that a dedicated one is needed. Run the ordinary build, with tests so a
        // single pass covers both, and use what it produces. This is the second full compile
        // the old design paid on every 6.4+ project.
        if let produced = try ordinaryBuildStore(packageRoot: packageRoot, traits: traits, noIndexBuild: noIndexBuild) {
            return produced
        }

        let store = managedStore(packageRoot: packageRoot)

        // Checked under the lock: a peer that held it first may have just produced a fresh
        // store, in which case this caller skips a redundant build.
        guard needsRebuild(packageRoot: packageRoot, store: store, traits: traits) else { return store }

        // --no-index-build: a compile would be required here (no swiftbuild store, no fresh
        // dedicated store), but the caller forbade building — e.g. a portfolio sweep that must
        // not rebuild every project. Signal "unavailable"; index checkers degrade to AST-only.
        if noIndexBuild {
            throw Error.indexBuildSkipped
        }

        try build(packageRoot: packageRoot, buildPath: buildPath, store: store, traits: traits)
        return store
    }

    /// Fast path A of `freshStore(packageRoot:buildPath:traits:noIndexBuild:)`: swiftbuild's own store, when it is
    /// current and indexes the configured traits (or can be rebuilt to), or `nil`.
    private static func reusableSwiftbuildStore(
        packageRoot: URL, traits: [String], noIndexBuild: Bool
    ) -> URL? {
        guard let swiftbuildStore = freshSwiftbuildStore(packageRoot: packageRoot) else { return nil }
        if indexTraitsMatch(traits, for: swiftbuildStore, packageRoot: packageRoot) {
            // Fresh, but swiftbuild indexes only what an ordinary build compiles, which
            // excludes tests. Completing it costs an incremental build of the test targets;
            // leaving it costs every finding in every test file. Conditional, because
            // running it against a store that already has them is wasted time.
            if storeMissesTestTargets(packageRoot: packageRoot, store: swiftbuildStore) {
                logger.info("index store lacks test targets; building tests to complete it")
                enrichSwiftbuildStore(packageRoot: packageRoot, traits: traits)
            }
            return swiftbuildStore
        }
        // Current by its dates and built with other traits, so it indexes a different
        // package. Usually the `build` checker has already rebuilt it with the run's traits
        // and this costs a no-op build; the record is what lets the next run know that.
        // Under --no-index-build nothing is built, and the store is not offered as current.
        guard !noIndexBuild else { return nil }
        logger.info("index store was built with other package traits; rebuilding it with the configured ones")
        if enrichSwiftbuildStore(packageRoot: packageRoot, traits: traits) {
            recordIndexTraits(traits, for: swiftbuildStore, packageRoot: packageRoot)
        }
        return swiftbuildStore
    }

    /// Fast path B of `freshStore(packageRoot:buildPath:traits:noIndexBuild:)`: on a toolchain whose ordinary build
    /// indexes, the store that build produces, or `nil` to fall through to a dedicated index build.
    private static func ordinaryBuildStore(
        packageRoot: URL, traits: [String], noIndexBuild: Bool
    ) throws -> URL? {
        guard let version = detectSwiftVersion(),
              toolchainIndexesDuringOrdinaryBuild(major: version.major, minor: version.minor) else { return nil }
        if noIndexBuild {
            throw Error.indexBuildSkipped
        }
        let built = enrichSwiftbuildStore(packageRoot: packageRoot, traits: traits)
        if let produced = freshSwiftbuildStore(packageRoot: packageRoot) {
            if built { recordIndexTraits(traits, for: produced, packageRoot: packageRoot) }
            return produced
        }
        // Fall through to the dedicated build rather than giving up here.
        //
        // This threw, reasoning that a dedicated build's `-index-store-path` is ignored by
        // a toolchain that indexes during the ordinary build, so trying would produce
        // nothing. That holds where the ordinary build *does* index. On Linux 6.4 it does
        // not: `swift build` leaves no store at `.build/out`, the throw fired, and the
        // cross-module pass was skipped for every index-backed checker — seven tests on
        // that leg, while the same tests pass on 6.2, which never takes this branch.
        //
        // The premise was a property of the platform the predicate was written on, applied
        // to a version number. Trying and reporting the outcome costs one build on a
        // toolchain where the fast path already failed; assuming costs the entire
        // cross-module analysis on a platform nobody checked.
        Self.logger.info("the ordinary build produced no index store at \(swiftbuildStorePath(packageRoot: packageRoot).path, privacy: .public); falling back to a dedicated index build")
        return nil
    }

    /// Runs `body` while holding an exclusive, blocking advisory lock on `lockURL`.
    ///
    /// Uses `flock(2)`, so the lock is honored **across processes** — two `quality-gate`
    /// invocations in one checkout serialize their index builds instead of racing.
    static func withExclusiveLock<Result>(at lockURL: URL, _ body: () throws -> Result) throws -> Result {
        // SAFETY: CLI tool opens its local lock file
        let descriptor = open(lockURL.path, O_CREAT | O_RDWR, 0o644)
        guard descriptor >= 0 else {
            throw Error.buildFailed("could not open index-build lock at \(lockURL.path)")
        }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX) == 0 else {
            throw Error.buildFailed("could not acquire index-build lock")
        }
        defer { _ = flock(descriptor, LOCK_UN) }
        return try body()
    }

    // MARK: - Private helpers

    /// Returns swiftbuild's own index store (`.build/out`) when it exists and is current
    /// relative to `Sources`, else `nil`.
    ///
    /// Swift 6.4+ SwiftPM emits `.build/out/v5/{units,records}` as a side effect of a normal
    /// `swift build` — a full, queryable index store. Reusing it lets `ensureFresh` skip a
    /// redundant second compile. Returns `nil` when the store is absent (native toolchains,
    /// which do not index without `-index-store-path`) or stale (a source is newer than the
    /// store's records), so the caller falls back to the dedicated index build.
    /// Where swiftbuild index-while-builds during an ordinary build.
    static func swiftbuildStorePath(packageRoot: URL) -> URL {
        packageRoot.appendingPathComponentUnstatted(".build/out")
    }

    static func freshSwiftbuildStore(packageRoot: URL) -> URL? {
        let store = swiftbuildStorePath(packageRoot: packageRoot)
        let units = unitsDirectory(in: store)
        let fm = FileManager.default
        // Must exist and be a non-empty index-while-building store.
        // Absence is the documented no-store case. A store that exists and will not
        // enumerate is not: it triggers the dedicated index build on every run, paying
        // minutes each time for a store that is already there.
        guard fm.fileExists(atPath: units.path) else { return nil } // SAFETY: read-only probe of the project's own build directory
        let entries: [String]
        do {
            entries = try fm.contentsOfDirectory(atPath: units.path)
        } catch {
            Self.logger.warning(
                "swiftbuild index store exists but will not enumerate; falling back to a dedicated index build on every run: \(error.localizedDescription, privacy: .public)")
            return nil
        }
        guard !entries.isEmpty else { return nil }
        // Must be current: no source file newer than the store's unit records.
        guard let storeMtime = mtime(of: units) else { return nil }
        // Package root, not an assumed `Sources/`. SwiftyJSON and Alamofire keep their code
        // in `Source/`, which made `newestSwiftMtime` return nil, skipped this guard entirely,
        // and left the store "fresh" forever.
        if let newest = newestSwiftMtime(under: packageRoot), newest > storeMtime {
            return nil
        }
        return store
    }

    static func needsRebuild(packageRoot: URL, store: URL, traits: [String]) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: store.path) else { return true } // SAFETY: CLI tool checks local index store path
        // Before any date: a store built with other traits is a store of another package, however
        // recent. Checked first because the date checks below can answer "current" early.
        guard indexTraitsMatch(traits, for: store, packageRoot: packageRoot) else { return true }
        guard let storeMtime = mtime(of: store) else { return true }
        // Same layout assumption as above, with a worse failure: the old `else { return false }`
        // meant "never rebuild" for any package that keeps its code outside `Sources/`.
        guard let newestSource = newestSwiftMtime(under: packageRoot) else { return false }
        if newestSource > storeMtime { return true }
        // Newer than the sources answers "is it current?", not "does it cover the tests?". A
        // library-only store handed to `unreachable` made it refuse to run (BusinessMathExcel
        // nightly, 2026-10-22). The attempt marker keeps a package whose tests never reach the
        // index from being rebuilt on every run: once tried, the answer stands until a source
        // changes, which makes the store stale and re-asks.
        return storeMissesTestTargets(packageRoot: packageRoot, store: store)
            && !testCoverageAttempted(packageRoot: packageRoot)
    }

    /// Where a test-inclusive index build leaves its "tried, and still no tests" record.
    static func testCoverageMarker(packageRoot: URL) -> URL {
        indexBuildDirectory(packageRoot: packageRoot).appendingPathComponentUnstatted(".test-coverage-attempted")
    }

    /// Whether a test-inclusive build has already been tried for the current store.
    static func testCoverageAttempted(packageRoot: URL) -> Bool {
        // SAFETY: read-only existence probe of the gate's own marker inside .build
        FileManager.default.fileExists(atPath: testCoverageMarker(packageRoot: packageRoot).path)
    }

    /// Records that a test-inclusive build ran and the store still holds no test units.
    ///
    /// The reason is the file's content, so a reader of `.build` can tell a test target that
    /// did not compile from one that compiled and was not indexed.
    static func recordTestCoverageAttempt(packageRoot: URL, reason: String) {
        let marker = testCoverageMarker(packageRoot: packageRoot)
        do {
            try FileManager.default.createDirectory(
                at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(reason.utf8).write(to: marker)
        } catch {
            logger.warning("could not record the test-coverage attempt at \(marker.path, privacy: .public); the store will be rebuilt on the next run: \(error.localizedDescription, privacy: .public)")
        }
    }

    private static func clearTestCoverageAttempt(packageRoot: URL) {
        let marker = testCoverageMarker(packageRoot: packageRoot)
        guard testCoverageAttempted(packageRoot: packageRoot) else { return }
        do {
            try FileManager.default.removeItem(at: marker)
        } catch {
            logger.warning("could not clear the test-coverage marker at \(marker.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Returns the modification date of the file at `url`, or nil if unavailable.
    public static func mtime(of url: URL) -> Date? {
        do {
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path) // SAFETY: CLI tool reads local file attributes
            return attrs[.modificationDate] as? Date
        } catch {
            logger.warning("Could not read file attributes for \(url.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Returns the most recent modification date among all `.swift` files under `root`.
    public static func newestSwiftMtime(under root: URL) -> Date? {
        let fm = FileManager.default
        let walker = FileTreeWalker(root: root.path) // SAFETY: CLI tool enumerates local source directory
        var newest: Date?
        // Skipped for the same reason `SourceWalker` skips them: `.build` holds the store's
        // own artifacts and every dependency's sources, so counting it would compare a store
        // against files no checker reads — and against itself.
        let skipped: Set<String> = [".build", ".git", ".swiftpm", ".bundle"]
        while let entry = walker.next() {
            let rel = entry.relativePath
            if let first = rel.split(separator: "/").first, skipped.contains(String(first)) {
                walker.skipDescendants()
                continue
            }
            guard rel.hasSuffix(".swift") else { continue }
            let p = root.appendingPathComponent(rel).path
            do {
                let attrs = try fm.attributesOfItem(atPath: p) // SAFETY: CLI tool reads local source file attributes
                if let m = attrs[.modificationDate] as? Date {
                    if newest.map({ m > $0 }) ?? true { newest = m }
                }
            } catch {
                logger.warning("Skipping unreadable file attributes for \(p, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
        return newest
    }

    /// The `swift build` invocation that produces an index store.
    ///
    /// Extracted so the shape can be asserted without running a compiler.
    static func buildArguments(
        packageRoot: URL,
        buildPath: URL,
        store: URL,
        includeTests: Bool,
        traits: [String]
    ) -> [String] {
        // No `--build-system` flag. This dedicated build now runs only where the ordinary
        // build produces no index store — below 6.4 — and `native` is already the default
        // there. Forcing it on 6.4+ worked around swiftbuild ignoring `-index-store-path`,
        // which is true and was never the whole story: swiftbuild index-while-builds to
        // `.build/out`, and that store is queryable. The flag also warned about its own
        // removal on every run.
        var arguments = ["swift", "build"]
        // Test targets are not built by a plain `swift build`, so every symbol in a suite
        // was invisible to the index and every finding there was decided syntactically.
        // Across a 22-package survey that accounted for eight of the ten surviving
        // self-call findings — one of them a confirmed false positive the index resolves
        // correctly — and sixteen of the thirty-four unresolved notes. A test that recurses
        // without a base case hangs a run exactly as thoroughly as a tool does.
        if includeTests {
            arguments.append("--build-tests")
        }
        arguments += [
            "--package-path", packageRoot.path,
            "--build-path", buildPath.path,
            "-Xswiftc", "-index-store-path",
            "-Xswiftc", store.path,
        ]
        // A separate build directory, so traits here cannot disturb `build`'s products — but
        // the store must index the package the other checkers compiled, traits included.
        arguments += PackageTraits.arguments(enabling: traits)
        return arguments
    }

    /// Why the most recent test-inclusive index build was abandoned, when one was.
    ///
    /// Process-wide because the build it describes is: one index store per run, written by
    /// whichever checker reached it first, and read by every index-backed checker after.
    /// Guarded by a lock rather than declared `nonisolated(unsafe)`, because a checker run is
    /// concurrent and a torn read here would be a wrong explanation rather than a missing one.
    // Justification: the one mutable property is reached only under `lock`, never directly
    public final class TestBuildFailureBox: @unchecked Sendable {
        private var reason: String?
        private let lock = NSLock()

        func record(_ value: String) {
            lock.lock(); defer { lock.unlock() }
            reason = value
        }

        func clear() {
            lock.lock(); defer { lock.unlock() }
            reason = nil
        }

        /// The recorded reason, or `nil` when the last index build included its tests.
        public var value: String? {
            lock.lock(); defer { lock.unlock() }
            return reason
        }
    }

    /// The reason the last test-inclusive index build was abandoned, for checkers to report.
    public static let lastTestBuildFailure = TestBuildFailureBox()

    private static func build(packageRoot: URL, buildPath: URL, store: URL, traits: [String]) throws {
        // Index the tests when they compile; fall back to sources alone when they do not.
        // A package whose test target is broken must not lose its *entire* index over it —
        // that would trade partial coverage for none, which is strictly worse than the
        // behaviour this replaces.
        clearTestCoverageAttempt(packageRoot: packageRoot)
        defer {
            // Whichever way the build went, if the store still cannot answer for tests, say
            // so once so `needsRebuild` does not retry it forever.
            if storeMissesTestTargets(packageRoot: packageRoot, store: store) {
                recordTestCoverageAttempt(
                    packageRoot: packageRoot,
                    reason: lastTestBuildFailure.value ?? "the test-inclusive build produced no unit named *Tests*")
            }
        }
        do {
            try runIndexBuild(
                packageRoot: packageRoot, buildPath: buildPath, store: store, includeTests: true, traits: traits)
            lastTestBuildFailure.clear()
        } catch {
            // Recorded, not only logged. This fallback is the reason a symbol only a test calls
            // can read as unreachable, and for as long as the reason lived in `logger.info` it
            // reached no report: on a CI runner the index came out at 182 units where a local
            // one had 453, and nothing anywhere said why. A checker that degrades silently is
            // indistinguishable from one that found nothing.
            logger.info("index build with --build-tests failed; retrying without test targets")
            lastTestBuildFailure.record(error.localizedDescription)
            try runIndexBuild(
                packageRoot: packageRoot, buildPath: buildPath, store: store, includeTests: false, traits: traits)
        }
        // Reached only when one of the builds succeeded, both with `traits`.
        recordIndexTraits(traits, for: store, packageRoot: packageRoot)
    }

    private static func runIndexBuild(
        packageRoot: URL,
        buildPath: URL,
        store: URL,
        includeTests: Bool,
        traits: [String]
    ) throws {
        let arguments = buildArguments(
            packageRoot: packageRoot, buildPath: buildPath, store: store, includeTests: includeTests,
            traits: traits)
        let result = try ProcessRunner.run(
            "/usr/bin/env",
            arguments: arguments,
            // SwiftPM resolves packages with git; a hook's GIT_DIR must not reach it.
            environment: ChildProcessEnvironment.forBuildTool,
            mergeStderr: true
        )
        if result.exitCode != 0 {
            let isSigningOnly = !result.stdout.contains(": error:")
                && (result.stdout.contains("Code Signing subsystem")
                    || result.stdout.contains("codesign failed"))
            if !isSigningOnly {
                throw Error.buildFailed(result.stdout)
            }
        }
    }

    /// Parses `(major, minor)` from `swift --version` output, or nil if unrecognized.
    ///
    /// Handles the common shapes: `Apple Swift version 6.4 (...)`,
    /// `Swift version 6.0.1 (...)`, and dev snapshots like `6.2-dev`.
    static func parseSwiftVersion(fromVersionOutput output: String) -> (major: Int, minor: Int)? {
        guard let match = output.firstMatch(of: #/[Ss]wift version (\d+)\.(\d+)/#) else { return nil }
        guard let major = Int(match.1), let minor = Int(match.2) else { return nil }
        return (major, minor)
    }

    /// Whether an ordinary `swift build` on this toolchain leaves a queryable index store.
    ///
    /// Swift 6.4 changed the default build system to `swiftbuild`, which ignores
    /// `-index-store-path` — and index-while-builds to `.build/out` regardless. So from 6.4
    /// the ordinary build *is* the index build, and a dedicated compile is needed only when
    /// no build has run. Older toolchains emit nothing without `-index-store-path`, and get
    /// the dedicated build.
    ///
    /// The boundary is unchanged; only the question is. This comment previously described
    /// the flag that used to be forced here, and outlived it by exactly one commit.
    static func toolchainIndexesDuringOrdinaryBuild(major: Int, minor: Int) -> Bool {
        (major, minor) >= (6, 4)
    }

    /// Detects the active Swift compiler version via `swift --version`.
    private static func detectSwiftVersion() -> (major: Int, minor: Int)? {
        // SAFETY: subprocess with hardcoded `/usr/bin/env swift --version`
        do {
            let result = try ProcessRunner.run(
                "/usr/bin/env",
                arguments: ["swift", "--version"],
                mergeStderr: true
            )
            guard result.exitCode == 0 else { return nil }
            return parseSwiftVersion(fromVersionOutput: result.stdout)
        } catch {
            logger.warning("Could not probe swift version, assuming default build system: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }
}
