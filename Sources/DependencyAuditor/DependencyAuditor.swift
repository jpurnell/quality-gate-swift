import Foundation
import IndexStoreInfra
import QualityGateLogging
import QualityGateCore
import SwiftParser
import SwiftSyntax

// MARK: - Package.resolved Models

/// Represents the decoded contents of a `Package.resolved` file (v2/v3 format).
struct PackageResolved: Sendable, Codable {
    /// The array of pinned dependencies.
    let pins: [ResolvedPin]
    /// The format version of the resolved file.
    let version: Int? // LIVE: Codable synthesized decode
}

/// A single pinned dependency in `Package.resolved`.
struct ResolvedPin: Sendable, Codable {
    /// The lowercased package identity (e.g. `"swift-syntax"`).
    let identity: String
    /// The kind of source control (e.g. `"remoteSourceControl"`).
    let kind: String? // LIVE: Codable synthesized decode
    /// The repository URL.
    let location: String // LIVE: Codable synthesized decode
    /// The resolved state — version, branch, or bare revision.
    let state: PinState
}

/// The resolution state of a single dependency pin.
struct PinState: Sendable, Codable {
    /// If the pin tracks a branch, the branch name; otherwise `nil`.
    let branch: String?
    /// The pinned Git revision hash.
    let revision: String? // LIVE: Codable synthesized decode
    /// If the pin tracks a version tag, the semantic version string; otherwise `nil`.
    let version: String? // LIVE: Codable synthesized decode
}

// MARK: - DependencyAuditor

/// Audits SPM dependency hygiene without touching the network.
///
/// Checks that `Package.resolved` is present and in sync with `Package.swift`,
/// flags branch-pinned dependencies, and detects active `swift package edit` overrides.
///
/// ## Rules
///
/// | Rule ID | What it flags | Severity |
/// |---|---|---|
/// | `dep-unresolved` | `Package.resolved` missing or out of sync | error |
/// | `dep-branch-pin` | Dependency pinned to a branch instead of version | warning |
/// | `dep-local-override` | `swift package edit` overrides active | warning |
///
/// ## Usage
///
/// ```swift
/// import QualityGateCore
///
/// let config = Configuration()
/// let auditor = DependencyAuditor()
/// let result = try await auditor.check(configuration: config)
/// ```
public struct DependencyAuditor: QualityChecker, Sendable {

    private static let logger = Logger(subsystem: "com.quality-gate", category: "DependencyAuditor")

    /// Unique identifier for this checker.
    public let id = "dependency-audit"

    /// Human-readable name for display.
    public let name = "Dependency Auditor"

    /// One sentence: what this checker finds. The README's description column.
    public let summary = "Package.resolved sync, branch pins, local overrides, hallucinated import detection via AST-parsed manifests"

    /// The README section this checker is documented under.
    public let category = CheckerCategory.projectHealth

    /// What this checker's findings are about — see `CheckerKind`.
    public let kind = CheckerKind.code

    /// What this checker leaves behind — see `CheckerEffect`.
    public let effect = CheckerEffect.readOnly

    /// Analyses source without running it — safe to point at a stranger's package.
    public let executesProjectCode = false
    /// Creates a new DependencyAuditor instance.
    public init() {}

    /// Declares this checker cacheable on the source tree it reads.
    ///
    /// Syntactic analysis over the sources, with no clock, corpus, network or out-of-tree path
    /// among its inputs — so the same tree under the same gate binary yields the same verdict.
    /// `gateIdentityHash` folds in the binary's identity and the toolchain, so a rebuild or a
    /// compiler change invalidates every entry.
    ///
    /// `wholeSourceAndDocs` rather than `wholeSource`: it is the wider set, and over-including
    /// an input costs a cache miss while under-including one serves a stale pass.
    public func cacheInputs(configuration: Configuration) -> CacheInputs? {
        SourceCacheInputs.wholeSourceAndDocs(
            projectRoot: configuration.resolvedProjectRoot,
            configuration: configuration
        )
    }

    /// Run the dependency audit.
    ///
    /// Inspects `Package.resolved` and `Package.swift` in the current working
    /// directory to detect unresolved dependencies, branch pins, and local overrides.
    ///
    /// - Parameter configuration: Project-specific configuration.
    /// - Returns: The check result with status and diagnostics.
    public func check(configuration: Configuration) async throws -> CheckResult {
        let clock = ContinuousClock()
        let start = clock.now

        let projectRoot = configuration.resolvedProjectRoot.path
        let packageSwiftPath = projectRoot + "/Package.swift"
        let hasRootManifest = FileManager.default.fileExists(atPath: packageSwiftPath) // SAFETY: CLI reads Package.swift from cwd

        var diagnostics: [Diagnostic] = []
        let packageSwiftContent = hasRootManifest ? Self.readManifest(at: packageSwiftPath) : ""
        var pins: [ResolvedPin] = []

        // --- SPM-specific rules (require root Package.swift) ---
        if hasRootManifest {
            let resolvedPath = projectRoot + "/Package.resolved"
            let resolvedExists = FileManager.default.fileExists(atPath: resolvedPath) // SAFETY: reads local project file
            // The dependencies the configured build can reach, not every one the manifest
            // names. SwiftPM does not resolve a dependency that only a disabled trait uses, so
            // SwiftKeychain's committed Package.resolved correctly held two pins for three
            // declared dependencies — and was reported "out of sync" for it.
            let packageSwiftURLs = Self.reachableDependencyURLs(
                in: ManifestParser.parse(source: packageSwiftContent),
                configuredTraits: configuration.traits)

            if resolvedExists, let resolvedPins = Self.readResolvedPins(at: resolvedPath) {
                pins = resolvedPins
            }
            let resolvedPinCount = pins.count

            let unresolvedDiagnostics = Self.checkUnresolved(
                resolvedExists: resolvedExists,
                resolvedPinCount: resolvedPinCount,
                packageSwiftDependencyCount: packageSwiftURLs.count
            )
            diagnostics.append(contentsOf: unresolvedDiagnostics)

            // --- dep-branch-pin ---
            let branchDiagnostics = Self.checkBranchPins(
                pins: pins,
                config: configuration.dependencyAudit
            )
            diagnostics.append(contentsOf: branchDiagnostics)

            // --- dep-local-override ---
            let overrideDiagnostics = Self.checkLocalOverrides(projectRoot: projectRoot)
            diagnostics.append(contentsOf: overrideDiagnostics)
        }

        // --- dep-hallucinated-import (works with or without root Package.swift) ---
        let importDiagnostics = Self.runHallucinatedImportCheck(
            projectRoot: projectRoot,
            packageSwiftContent: packageSwiftContent,
            pins: pins,
            config: configuration.dependencyAudit
        )
        diagnostics.append(contentsOf: importDiagnostics)

        let duration = start.duration(to: clock.now)

        // If no root manifest AND no subdirectory manifests found, skip entirely
        if !hasRootManifest && diagnostics.isEmpty {
            let manifests = Self.discoverPackageManifests(in: projectRoot)
            if manifests.isEmpty {
                return CheckResult(
                    checkerId: id,
                    status: .skipped,
                    diagnostics: [
                        Diagnostic(
                            severity: .note,
                            message: "No Package.swift found; skipping dependency audit.",
                            ruleId: "dep-skip"
                        )
                    ],
                    duration: duration
                )
            }
        }

        let status = Self.computeStatus(from: diagnostics)

        return CheckResult(
            checkerId: id,
            status: status,
            diagnostics: diagnostics,
            duration: duration
        )
    }

    // MARK: - Internal Helpers

    /// The root manifest's text, or empty (logged) when it cannot be read.
    private static func readManifest(at path: String) -> String {
        do {
            return try String(contentsOfFile: path, encoding: .utf8)
        } catch {
            logger.warning("Failed to read Package.swift: \(error.localizedDescription, privacy: .public)")
            return ""
        }
    }

    /// The pins of the `Package.resolved` at `path`, or `nil` when it cannot be read or parsed (a parse failure is
    /// logged).
    private static func readResolvedPins(at path: String) -> [ResolvedPin]? {
        guard let data = FileManager.default.contents(atPath: path), // SAFETY: reads local project file
              let json = String(data: data, encoding: .utf8) else { return nil }
        do {
            return try parsePackageResolved(json).pins
        } catch {
            logger.warning("Failed to parse Package.resolved: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Parses a `Package.resolved` JSON string into a ``PackageResolved`` model.
    ///
    /// Supports both v2 and v3 formats (both use the `"pins"` key).
    ///
    /// - Parameter json: The raw JSON content of `Package.resolved`.
    /// - Returns: The decoded resolved file model.
    /// - Throws: `DecodingError` if the JSON is malformed.
    static func parsePackageResolved(_ json: String) throws -> PackageResolved {
        let data = Data(json.utf8)
        let decoder = JSONDecoder()
        return try decoder.decode(PackageResolved.self, from: data)
    }

    /// The dependency URLs a build with `configuredTraits` resolves.
    ///
    /// A dependency is left out only when every target that uses it does so through
    /// `.product(…, package:, condition: .when(traits:))` and none of those traits is enabled.
    /// Anything else — an unconditional use, a use by bare product name, no use the parser can
    /// see — keeps it counted, because a dependency wrongly left out hides a real
    /// `Package.resolved` that is out of date, and one wrongly kept costs only this finding.
    ///
    /// Enabled traits follow SwiftPM: none configured means the package's defaults; named
    /// traits replace the defaults unless `defaults` is among them; each enabled trait enables
    /// the traits it lists in turn.
    ///
    /// - Parameters:
    ///   - manifest: The parsed `Package.swift`.
    ///   - configuredTraits: `Configuration.traits`.
    /// - Returns: The URLs of the dependencies that are resolved, in manifest order.
    static func reachableDependencyURLs(
        in manifest: ManifestParser.ManifestInfo, configuredTraits: [String]
    ) -> [String] {
        var pending = configuredTraits.isEmpty
            ? manifest.defaultTraits
            : configuredTraits.filter { $0 != "defaults" }
                + (configuredTraits.contains("defaults") ? manifest.defaultTraits : [])
        var enabled = Set<String>()
        while let trait = pending.popLast() {
            guard enabled.insert(trait).inserted else { continue }
            pending += manifest.traits[trait] ?? []
        }

        return manifest.dependencies.filter { dependency in
            let identities = Set([identity(ofURL: dependency.url), dependency.name?.lowercased()].compactMap { $0 })
            let uses = manifest.productReferences.filter { identities.contains($0.package.lowercased()) }
            guard !uses.isEmpty else { return true }
            return uses.contains { use in
                guard let traits = use.traits else { return true }
                return traits.contains { enabled.contains($0) }
            }
        }.map(\.url)
    }

    /// SwiftPM's identity for a URL dependency: its last path component, without `.git`,
    /// lowercased.
    private static func identity(ofURL url: String) -> String {
        var last = url.split(separator: "/").last.map(String.init) ?? url
        if last.hasSuffix(".git") { last.removeLast(4) }
        return last.lowercased()
    }

    /// Extracts explicit package `name:` parameters from dependency declarations via AST.
    ///
    /// Handles `.package(name: "RxSwift", ...)` which declares the package identity.
    ///
    /// - Parameter content: The raw text of `Package.swift`.
    /// - Returns: An array of declared package names.
    static func extractPackageDeclaredNames(from content: String) -> [String] { // LIVE: called from DependencyAuditorTests
        ManifestParser.parse(source: content).declaredNames
    }

    /// Extracts target `exclude:` paths from a `Package.swift` content string via AST.
    static func extractExcludePaths(from content: String) -> [String] { // LIVE: called from DependencyAuditorTests
        ManifestParser.parse(source: content).excludePaths
    }

    /// Checks whether `Package.resolved` exists and is in sync with `Package.swift`.
    ///
    /// When resolved is missing entirely, or has fewer pins than direct dependencies
    /// declared in `Package.swift`, an error diagnostic is produced.
    ///
    /// A package that declares no dependencies is exempt from the missing-file
    /// check: SPM does not write a `Package.resolved` in that case, so requiring
    /// one would be unsatisfiable.
    ///
    /// - Parameters:
    ///   - resolvedExists: Whether `Package.resolved` exists on disk.
    ///   - resolvedPinCount: Number of pins in `Package.resolved`.
    ///   - packageSwiftDependencyCount: Number of direct dependencies in `Package.swift`.
    /// - Returns: Diagnostics for any unresolved dependency issues.
    static func checkUnresolved(
        resolvedExists: Bool,
        resolvedPinCount: Int,
        packageSwiftDependencyCount: Int
    ) -> [Diagnostic] {
        guard resolvedExists else {
            // SPM writes no Package.resolved for a package with an empty
            // `dependencies:` array, so requiring one would be unsatisfiable and
            // would keep dependency-free packages permanently red.
            guard packageSwiftDependencyCount > 0 else { return [] }

            return [
                Diagnostic(
                    severity: .error,
                    message: "Package.resolved is missing — run `swift package resolve`",
                    filePath: "Package.resolved",
                    ruleId: "dep-unresolved"
                ),
            ]
        }

        // Resolved can have MORE pins than Package.swift (transitive dependencies),
        // but should never have FEWER than the direct dependency count.
        guard resolvedPinCount < packageSwiftDependencyCount else {
            return []
        }

        return [
            Diagnostic(
                severity: .error,
                message: "Package.resolved is out of sync with Package.swift "
                    + "(resolved has \(resolvedPinCount) pins, "
                    + "Package.swift declares \(packageSwiftDependencyCount) direct dependencies) "
                    + "— run `swift package resolve`",
                filePath: "Package.resolved",
                ruleId: "dep-unresolved"
            ),
        ]
    }

    /// Checks for dependencies pinned to a branch instead of a version tag.
    ///
    /// Branch pins are inherently unstable and can break reproducible builds.
    /// Identities listed in `config.allowBranchPins` are exempted.
    ///
    /// - Parameters:
    ///   - pins: The resolved dependency pins to inspect.
    ///   - config: The dependency auditor configuration.
    /// - Returns: Warning diagnostics for each non-allowlisted branch pin.
    static func checkBranchPins(
        pins: [ResolvedPin],
        config: DependencyAuditorConfig
    ) -> [Diagnostic] {
        var diagnostics: [Diagnostic] = []

        for pin in pins {
            guard let branch = pin.state.branch else { continue }
            guard !config.allowBranchPins.contains(pin.identity) else { continue }

            diagnostics.append(
                Diagnostic(
                    severity: .warning,
                    message: "'\(pin.identity)' is pinned to branch '\(branch)' instead of a version tag",
                    filePath: "Package.resolved",
                    ruleId: "dep-branch-pin"
                )
            )
        }

        return diagnostics
    }

    /// Checks for active `swift package edit` overrides.
    ///
    /// When a developer runs `swift package edit <dep>`, SPM creates workspace
    /// state that can accidentally be committed. This check looks for the
    /// `.swiftpm/xcode/package.xcworkspace` directory or workspace-state files
    /// that indicate active overrides.
    ///
    /// - Parameter projectRoot: The project root directory path.
    /// - Returns: Warning diagnostics if local overrides are detected.
    static func checkLocalOverrides(projectRoot: String) -> [Diagnostic] {
        let fm = FileManager.default // SAFETY: reads local project directory
        let workspaceStatePath = projectRoot + "/.swiftpm/workspace/state.json"
        // SECURITY: CLI tool reads local SPM workspace state — path derived from validated project root
        guard fm.fileExists(atPath: workspaceStatePath),
              // SECURITY: reads workspace state from validated local project path
              let data = fm.contents(atPath: workspaceStatePath),
              let json = String(data: data, encoding: .utf8) else {
            return []
        }

        // Check for "dependencies" entries with "state" containing "edited" or "local"
        // A simple heuristic: if the file contains "edited" in a meaningful context
        guard json.contains("\"edited\"") || json.contains("\"isEdited\" : true") else {
            return []
        }

        return [
            Diagnostic(
                severity: .warning,
                message: "`swift package edit` overrides are active — "
                    + "ensure these are intentional before committing",
                filePath: ".swiftpm/workspace/state.json",
                ruleId: "dep-local-override"
            ),
        ]
    }

    /// Orchestrates the hallucinated import check using filesystem discovery.
    static func runHallucinatedImportCheck(
        projectRoot: String,
        packageSwiftContent: String,
        pins: [ResolvedPin],
        config: DependencyAuditorConfig
    ) -> [Diagnostic] {
        var knownModules = systemFrameworks

        // Parse root manifest once via AST
        let rootInfo = ManifestParser.parse(source: packageSwiftContent)
        addManifestNames(rootInfo, into: &knownModules)

        // Parse all discovered sub-manifests once each (monorepo support)
        let manifestInfos = parseManifests(discoverPackageManifests(in: projectRoot), into: &knownModules)

        // Add package identities and derived names from Package.resolved
        for pin in pins {
            addPinDerivedNames(pin: pin, into: &knownModules)
        }

        // Also scan Package.resolved files in subdirectories (monorepo)
        addSubdirectoryPins(manifestInfos, into: &knownModules)

        // Scan .build/checkouts/ for dependency-vended products and targets
        addCheckoutModules(projectRoot: projectRoot, into: &knownModules)

        // Add user-configured additional modules
        knownModules.formUnion(config.additionalKnownModules)

        // Discover source files from each package's Sources/ and Tests/ directories,
        // respecting exclude: paths from the already-parsed manifests
        var sourceFiles: [(path: String, content: String)] = []

        // Build (root, excludePaths) pairs from parsed manifests
        var packageExcludes: [(root: String, excludePaths: [String])] = []
        if !packageSwiftContent.isEmpty {
            packageExcludes.append((root: projectRoot, excludePaths: rootInfo.excludePaths))
        }
        for (manifestPath, info) in manifestInfos {
            let packageDir = (manifestPath as NSString).deletingLastPathComponent
            if packageDir != projectRoot {
                packageExcludes.append((root: packageDir, excludePaths: info.excludePaths))
            }
        }

        for (packageRoot, excludePaths) in packageExcludes {
            for dir in ["Sources", "Tests"] {
                let dirPath = (packageRoot as NSString).appendingPathComponent(dir)
                sourceFiles += swiftSources(in: dirPath, excludePaths: excludePaths, projectRoot: projectRoot)
            }
        }

        return checkHallucinatedImports(sourceFiles: sourceFiles, knownModules: knownModules)
    }

    /// Adds a manifest's target, product, declared and URL-derived names.
    private static func addManifestNames(_ info: ManifestParser.ManifestInfo, into knownModules: inout Set<String>) {
        addModuleNames(info.targetNames, into: &knownModules)
        addModuleNames(info.productNames, into: &knownModules)
        addModuleNames(info.declaredNames, into: &knownModules)
        addURLDerivedNames(from: info.packageURLs, into: &knownModules)
    }

    /// Parses each readable manifest, adding its names; unreadable ones are logged and skipped.
    private static func parseManifests(
        _ manifests: [String], into knownModules: inout Set<String>
    ) -> [(path: String, info: ManifestParser.ManifestInfo)] {
        var manifestInfos: [(path: String, info: ManifestParser.ManifestInfo)] = []
        for manifestPath in manifests {
            let content: String
            do {
                content = try String(contentsOfFile: manifestPath, encoding: .utf8)
            } catch {
                logger.warning("Skipping unreadable manifest: \(manifestPath, privacy: .public): \(error.localizedDescription, privacy: .public)")
                continue
            }
            let info = ManifestParser.parse(source: content)
            manifestInfos.append((path: manifestPath, info: info))
            addManifestNames(info, into: &knownModules)
        }
        return manifestInfos
    }

    /// Adds the pins of the `Package.resolved` beside each sub-manifest.
    private static func addSubdirectoryPins(
        _ manifestInfos: [(path: String, info: ManifestParser.ManifestInfo)], into knownModules: inout Set<String>
    ) {
        let fm = FileManager.default
        for (manifestPath, _) in manifestInfos {
            let packageDir = (manifestPath as NSString).deletingLastPathComponent
            let resolvedPath = (packageDir as NSString).appendingPathComponent("Package.resolved")
            // SAFETY: CLI reads Package.resolved from discovered local package directories
            guard let data = fm.contents(atPath: resolvedPath),
                  let json = String(data: data, encoding: .utf8) else { continue }
            let resolvedPins = parseResolvedPins(from: json)
            for pin in resolvedPins {
                addPinDerivedNames(pin: pin, into: &knownModules)
            }
        }
    }

    /// Adds the products and targets of every dependency checked out under `.build/checkouts`.
    private static func addCheckoutModules(projectRoot: String, into knownModules: inout Set<String>) {
        let checkoutsDir = (projectRoot as NSString).appendingPathComponent(".build/checkouts")
        do {
            let checkoutEntries = try FileManager.default.contentsOfDirectory(atPath: checkoutsDir) // SAFETY: CLI tool reads local .build/checkouts
            for entry in checkoutEntries {
                let depManifest = (checkoutsDir as NSString)
                    .appendingPathComponent(entry)
                    .appending("/Package.swift")
                let content: String
                do {
                    content = try String(contentsOfFile: depManifest, encoding: .utf8)
                } catch {
                    logger.warning("Skipping unreadable checkout manifest: \(depManifest, privacy: .public): \(error.localizedDescription, privacy: .public)")
                    continue
                }
                let info = ManifestParser.parse(source: content)
                knownModules.formUnion(info.productNames)
                knownModules.formUnion(info.targetNames)
            }
        } catch {
            logger.warning("Could not list .build/checkouts directory: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// The readable `.swift` files under `dirPath` that no exclude path covers, with paths relative to the project root.
    private static func swiftSources(
        in dirPath: String, excludePaths: [String], projectRoot: String
    ) -> [(path: String, content: String)] {
        var sourceFiles: [(path: String, content: String)] = []
        for entry in FileTreeWalker(root: dirPath) {
            let relativePath = entry.relativePath
            guard relativePath.hasSuffix(".swift") else { continue }

            let shouldExclude = excludePaths.contains { excludePath in
                relativePath.hasPrefix(excludePath + "/") || relativePath == excludePath
            }
            guard !shouldExclude else { continue }

            let fullPath = (dirPath as NSString).appendingPathComponent(relativePath)
            let content: String
            do {
                content = try String(contentsOfFile: fullPath, encoding: .utf8)
            } catch {
                logger.warning("Skipping unreadable source file: \(fullPath, privacy: .public): \(error.localizedDescription, privacy: .public)")
                continue
            }
            let relativeToRoot = fullPath.hasPrefix(projectRoot)
                ? String(fullPath.dropFirst(projectRoot.count + 1))
                : fullPath
            sourceFiles.append((path: relativeToRoot, content: content))
        }
        return sourceFiles
    }

    /// Adds identity, PascalCase, and URL-derived names from a resolved pin.
    private static func addPinDerivedNames(pin: ResolvedPin, into modules: inout Set<String>) {
        modules.insert(pin.identity)
        let pascalCase = pin.identity
            .split(separator: "-")
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }
            .joined()
        modules.insert(pascalCase)
        // Derive from location URL (preserves original casing, e.g. "RxSwift")
        var urlName = (pin.location as NSString).lastPathComponent
        if urlName.hasSuffix(".git") {
            urlName = String(urlName.dropLast(4))
        }
        if !urlName.isEmpty {
            modules.insert(urlName)
            let urlPascal = urlName
                .split(separator: "-")
                .map { $0.prefix(1).uppercased() + $0.dropFirst() }
                .joined()
            modules.insert(urlPascal)
        }
    }

    /// Adds URL-derived module names from pre-extracted package URLs.
    private static func addURLDerivedNames(from urls: [String], into modules: inout Set<String>) {
        for url in urls {
            var name = (url as NSString).lastPathComponent
            if name.hasSuffix(".git") {
                name = String(name.dropLast(4))
            }
            modules.insert(name)
            let pascalCase = name
                .split(separator: "-")
                .map { $0.prefix(1).uppercased() + $0.dropFirst() }
                .joined()
            modules.insert(pascalCase)
        }
    }

    /// Parses resolved pins from JSON, handling both v1 and v2/v3 formats.
    static func parseResolvedPins(from json: String) -> [ResolvedPin] {
        do {
            let resolved = try parsePackageResolved(json)
            return resolved.pins
        } catch {
            logger.warning("v2/v3 Package.resolved decode failed, trying v1: \(error.localizedDescription, privacy: .public)")
        }
        // Try v1 format: {"object": {"pins": [...]}, "version": 1}
        if let v1 = parsePackageResolvedV1(json) {
            return v1
        }
        return []
    }

    /// Parses a v1 format Package.resolved into ResolvedPin array.
    static func parsePackageResolvedV1(_ json: String) -> [ResolvedPin]? {
        let data = Data(json.utf8)
        let obj: [String: Any]?
        do {
            obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        } catch {
            logger.warning("Failed to parse v1 Package.resolved JSON: \(error.localizedDescription, privacy: .public)")
            return nil
        }
        guard let obj,
              let objectDict = obj["object"] as? [String: Any],
              let pinsArray = objectDict["pins"] as? [[String: Any]] else {
            return nil
        }
        return pinsArray.compactMap { pinDict -> ResolvedPin? in
            guard let packageName = pinDict["package"] as? String,
                  let repositoryURL = pinDict["repositoryURL"] as? String,
                  let stateDict = pinDict["state"] as? [String: Any] else { return nil }
            let branch = stateDict["branch"] as? String
            let revision = stateDict["revision"] as? String
            let version = stateDict["version"] as? String
            return ResolvedPin(
                identity: packageName.lowercased(),
                kind: "remoteSourceControl",
                location: repositoryURL,
                state: PinState(branch: branch, revision: revision, version: version)
            )
        }
    }

    // MARK: - Hallucinated Import Detection

    /// A parsed import statement from a source file.
    public struct ImportStatement: Sendable {
        /// The root module name (e.g., "Foundation" from `import Foundation`).
        public let moduleName: String
        /// The 1-based line number in the source file.
        public let line: Int
        /// Whether this import is inside a `#if canImport(X)` guard for the same module.
        public let isCanImportGuarded: Bool
    }

    /// Known Apple/system frameworks and C modules that don't appear in Package.swift.
    public static let systemFrameworks: Set<String> = [
        // Runtime
        "Foundation", "Darwin", "Glibc", "WinSDK", "Dispatch", "ObjectiveC",
        "Swift", "_Concurrency", "_StringProcessing", "Synchronization",
        // UI
        "UIKit", "AppKit", "SwiftUI", "WatchKit", "TVUIKit",
        // Data
        "CoreData", "SwiftData", "CloudKit",
        // Combine / Observation
        "Combine", "Observation", "OpenCombine",
        // Media
        "AVFoundation", "AVKit", "AudioToolbox", "CoreAudio", "MediaPlayer",
        "CoreImage", "CoreGraphics", "CoreText", "QuartzCore", "ImageIO",
        "Metal", "MetalKit", "MetalPerformanceShaders", "ModelIO",
        "SceneKit", "SpriteKit", "GameplayKit", "GameController",
        // Connectivity
        "Network", "CoreBluetooth", "MultipeerConnectivity", "WatchConnectivity",
        // Location / Maps
        "CoreLocation", "MapKit",
        // Health / Motion
        "HealthKit", "CoreMotion", "CoreHaptics",
        // ML / Vision
        "CoreML", "Vision", "NaturalLanguage", "SoundAnalysis", "CreateML",
        // Security
        "CryptoKit", "Security", "LocalAuthentication", "AuthenticationServices",
        // System
        "os", "OSLog", "Accelerate", "simd", "Compression", "SystemConfiguration",
        // C system modules
        "zlib", "CommonCrypto", "CCommonCrypto", "SQLite3",
        // Notifications / Background
        "UserNotifications", "BackgroundTasks", "PushKit",
        // Store / Payments
        "StoreKit", "PassKit",
        // Contacts / Calendar / Photos
        "Contacts", "ContactsUI", "EventKit", "EventKitUI",
        "Photos", "PhotosUI",
        // Web / Safari
        "WebKit", "SafariServices", "LinkPresentation",
        // AR / Reality
        "ARKit", "RealityKit", "RealityFoundation",
        // Activities / Widgets / Intents
        "ActivityKit", "WidgetKit", "AppIntents", "Intents", "IntentsUI",
        // New frameworks
        "Charts", "TipKit", "Spatial", "GroupActivities",
        "RegexBuilder", "Collections", "Algorithms",
        // Testing
        "XCTest", "Testing",
        // SPM
        "PackageDescription", "PackagePlugin",
        // Misc
        "UniformTypeIdentifiers", "CoreServices", "CoreFoundation",
        "CoreTelephony", "CoreSpotlight", "FileProvider",
        "PDFKit", "PencilKit", "VisionKit",
        "NotificationCenter", "ScreenCaptureKit",
        "DeviceActivity", "FamilyControls", "ManagedSettings",
        "Accessibility", "SwiftUICore",
    ]

    /// A target or product name, plus the module name SwiftPM actually compiles it under.
    ///
    /// SwiftPM mangles a name that is not a valid Swift identifier: every character outside
    /// `[A-Za-z0-9_]` becomes `_`. So a target declared `mcp-server-app` is imported as
    /// `mcp_server_app`, and **a hyphenated target could never satisfy its own import** —
    /// `@testable import mcp_server_app` was reported as hallucinated in the package that
    /// declares it. Executable targets carry hyphens as a matter of course, because the target
    /// name is usually the binary name, so this was not an edge case.
    ///
    /// Both spellings are registered rather than only the mangled one: the manifest's own
    /// `dependencies: ["mcp-server-app"]` uses the declared name, and a consumer writing
    /// `import mcp_server_app` uses the mangled one. Neither is wrong and both appear in
    /// real source.
    static func moduleSpellings(of declaredName: String) -> [String] {
        let mangled = String(declaredName.map { character in
            character.isLetter || character.isNumber || character == "_" ? character : "_"
        })
        return mangled == declaredName ? [declaredName] : [declaredName, mangled]
    }

    /// Registers every name in `names` under both the declared and the SwiftPM-mangled spelling.
    static func addModuleNames(_ names: [String], into knownModules: inout Set<String>) {
        for name in names {
            knownModules.formUnion(moduleSpellings(of: name))
        }
    }

    /// Extracts target names from a `Package.swift` content string via AST.
    public static func extractTargetNames(from content: String) -> [String] {
        ManifestParser.parse(source: content).targetNames
    }

    /// Extracts product names (`.library`, `.executable`, `.plugin`, `.product`) from a `Package.swift` content string via AST.
    public static func extractProductNames(from content: String) -> [String] {
        ManifestParser.parse(source: content).productNames
    }

    /// Extracts import statements from a Swift source string via AST.
    public static func extractImports(from source: String) -> [ImportStatement] {
        let tree = Parser.parse(source: source)
        let converter = SourceLocationConverter(fileName: "", tree: tree)
        let visitor = ImportVisitor(converter: converter)
        visitor.walk(tree)
        return visitor.imports
    }

    /// Checks source files for imports of modules not in the known set.
    public static func checkHallucinatedImports(
        sourceFiles: [(path: String, content: String)],
        knownModules: Set<String>
    ) -> [Diagnostic] {
        var diagnostics: [Diagnostic] = []

        for (path, content) in sourceFiles {
            let imports = extractImports(from: content)
            for imp in imports {
                guard !imp.isCanImportGuarded else { continue }
                guard !knownModules.contains(imp.moduleName) else { continue }

                diagnostics.append(Diagnostic(
                    severity: .warning,
                    message: "Import '\(imp.moduleName)' not found in declared dependencies or system frameworks",
                    filePath: path,
                    lineNumber: imp.line,
                    ruleId: "dep-hallucinated-import"
                ))
            }
        }

        return diagnostics
    }

    /// Discovers all `Package.swift` files recursively, skipping build artifacts.
    static func discoverPackageManifests(in root: String) -> [String] {
        var results: [String] = []

        let skipDirs: Set<String> = [".build", "Packages", "checkouts", ".swiftpm", "DerivedData"]

        for entry in FileTreeWalker(root: root) {
            let relativePath = entry.relativePath
            let lastComponent = (relativePath as NSString).lastPathComponent

            // Skip directories that contain build artifacts
            let pathComponents = relativePath.components(separatedBy: "/")
            if pathComponents.contains(where: { skipDirs.contains($0) }) {
                continue
            }

            if lastComponent == "Package.swift" {
                results.append((root as NSString).appendingPathComponent(relativePath))
            }
        }

        return results
    }

    // MARK: - Status Computation

    /// Computes the overall check status from a set of diagnostics.
    ///
    /// - Parameter diagnostics: The collected diagnostics.
    /// - Returns: `.failed` if any errors, `.warning` if any warnings, `.passed` otherwise.
    static func computeStatus(from diagnostics: [Diagnostic]) -> CheckResult.Status {
        if diagnostics.contains(where: { $0.severity == .error }) {
            return .failed
        }
        if diagnostics.contains(where: { $0.severity == .warning }) {
            return .warning
        }
        return .passed
    }
}

// MARK: - AST-based Import Extraction

private final class ImportVisitor: SyntaxVisitor {
    let converter: SourceLocationConverter
    private(set) var imports: [DependencyAuditor.ImportStatement] = []
    private var canImportGuards: [String: [Int]] = [:]

    init(converter: SourceLocationConverter) {
        self.converter = converter
        super.init(viewMode: .sourceAccurate)
    }

    override func visit(_ node: IfConfigClauseSyntax) -> SyntaxVisitorContinueKind {
        if let condition = node.condition {
            for moduleName in findCanImportModules(in: Syntax(condition)) {
                let line = node.startLocation(converter: converter).line
                canImportGuards[moduleName, default: []].append(line)
            }
        }
        return .visitChildren
    }

    override func visit(_ node: ImportDeclSyntax) -> SyntaxVisitorContinueKind {
        guard let firstComponent = node.path.first else { return .skipChildren }
        let moduleName = firstComponent.name.text
        // SwiftParser recovers from malformed source by synthesising a missing token, so
        // `import . import` yields two imports whose module name is the empty string. An
        // empty name is not a module: downstream it is compared against the declared set,
        // where it matches nothing and reports a hallucinated import that was never written.
        guard !moduleName.isEmpty else { return .skipChildren }
        let line = node.startLocation(converter: converter).line

        let isGuarded = canImportGuards[moduleName]?.contains(where: { $0 < line }) ?? false

        imports.append(DependencyAuditor.ImportStatement(
            moduleName: moduleName,
            line: line,
            isCanImportGuarded: isGuarded
        ))
        return .skipChildren
    }

    private func findCanImportModules(in syntax: Syntax) -> [String] {
        var modules: [String] = []
        if let funcCall = syntax.as(FunctionCallExprSyntax.self),
           let callee = funcCall.calledExpression.as(DeclReferenceExprSyntax.self),
           callee.baseName.text == "canImport",
           let firstArg = funcCall.arguments.first {
            modules.append(firstArg.expression.trimmedDescription)
        }
        for child in syntax.children(viewMode: .sourceAccurate) {
            modules.append(contentsOf: findCanImportModules(in: child))
        }
        return modules
    }
}
