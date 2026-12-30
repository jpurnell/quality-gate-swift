import Foundation
import QualityGateLogging
import QualityGateCore

/// Checks release readiness by scanning for changelog entries, README markers, and source TODOs.
///
/// Detected rules:
/// - `release-changelog`: No CHANGELOG.md found, or no entry matching the current version.
/// - `release-todo-readme`: README.md contains TODO, FIXME, HACK, XXX, PLACEHOLDER, or custom markers.
/// - `release-todo-sources`: Source files contain TODO/FIXME without issue references (when configured).
/// - `release-untagged-version` (error): The latest CHANGELOG version has no matching git tag,
///   so consumers cannot resolve the release. Enforces the corrected invariant — the *documented*
///   version must be tagged, not merely that the current tag is documented.
/// - `release-unresolvable-dependency` (error): A README-advertised `from:`/`.exact` dependency
///   version has no matching git tag.
///
/// This auditor is file-based and does not require SwiftSyntax.
public struct ReleaseReadinessAuditor: QualityChecker, Sendable {

    private static let logger = Logger(subsystem: "com.quality-gate", category: "ReleaseReadinessAuditor")

    /// Unique identifier used to tag diagnostics from this checker.
    public let id = "release-readiness"

    /// Human-readable display name for reports.
    public let name = "Release Readiness Auditor"

    /// One sentence: what this checker finds. The README's description column.
    public let summary = "CHANGELOG entries, README placeholders, pending-work markers"

    /// The README section this checker is documented under.
    public let category = CheckerCategory.projectHealth

    /// What this checker's findings are about — see `CheckerKind`.
    public let kind = CheckerKind.convention

    /// What this checker leaves behind — see `CheckerEffect`.
    public let effect = CheckerEffect.readOnly

    /// Analyses source without running it — safe to point at a stranger's package.
    public let executesProjectCode = false
    /// The refs git is about to push, when this run is a `pre-push` boundary.
    ///
    /// `nil` on an ordinary run, which is what keeps the tag rules advisory there. Injected
    /// rather than read inside `check` so the auditor stays a pure function of its inputs and
    /// the boundary behaviour is testable without a terminal, a hook, or a remote.
    public let pushedRefs: [PushedRef]?

    /// The clock, passed in so the age of a soak is judged against a time the caller chose.
    private let now: @Sendable () -> Date

    /// Creates a new release readiness auditor.
    ///
    /// - Parameters:
    ///   - pushedRefs: The refs being pushed, or `nil` outside a push boundary.
    ///   - now: The clock, for judging the age of a soak.
    public init(pushedRefs: [PushedRef]? = nil, now: @escaping @Sendable () -> Date = { Date() }) {
        self.pushedRefs = pushedRefs
        self.now = now
    }

    /// Runs all release readiness rules.
    ///
    /// - Parameter configuration: Gate-wide configuration including release readiness settings.
    /// - Returns: The check result with status and diagnostics.
    public func check(configuration: Configuration) async throws -> CheckResult {
        let startTime = ContinuousClock.now
        let config = configuration.releaseReadiness
        let fileManager = FileManager.default
        let projectRoot = configuration.resolvedProjectRoot.path

        var diagnostics: [Diagnostic] = []

        // 1. Detect version from git tags
        let version = detectVersion(projectRoot: projectRoot)

        // 1b. Gather git tags once for parity checks (empty when not a git repo).
        let tags = gitTags(in: projectRoot)

        // 2. Check CHANGELOG
        diagnostics += changelogDiagnostics(projectRoot: projectRoot, config: config, version: version, tags: tags)

        // 2b. The soak a release requires, enforced where the tag is pushed. Silent for a package that has not opted in.
        diagnostics += SoakReleaseCheck.diagnostics(
            repository: projectRoot, pushedRefs: pushedRefs, soak: configuration.soak, now: now())

        // 3. Check README for markers
        diagnostics += readmeDiagnostics(projectRoot: projectRoot, config: config, tags: tags)

        // 4. Check source TODOs (only when requireIssueReference is true)
        if config.requireIssueReference {
            let sourcesPath = (projectRoot as NSString).appendingPathComponent("Sources")
            // SECURITY: CLI tool reads local project Sources directory
            if fileManager.fileExists(atPath: sourcesPath) {
                let sourceDiags = scanSourceDirectory(
                    at: sourcesPath,
                    requireIssueReference: config.requireIssueReference,
                    excludePatterns: configuration.excludePatterns
                )
                diagnostics.append(contentsOf: sourceDiags)
            }
        }

        let duration = ContinuousClock.now - startTime

        let hasError = diagnostics.contains { $0.severity == .error }
        let hasWarning = diagnostics.contains { $0.severity == .warning }
        let status: CheckResult.Status
        if hasError {
            status = .failed
        } else if hasWarning {
            status = .warning
        } else {
            status = .passed
        }

        return CheckResult(
            checkerId: id,
            status: status,
            diagnostics: diagnostics,
            duration: duration
        )
    }

    // MARK: - Default Markers

    /// The default set of markers scanned in README files.
    static let defaultMarkers = ["TODO", "FIXME", "HACK", "XXX", "PLACEHOLDER"]

    // MARK: - Changelog Checking

    /// The CHANGELOG's own findings and, when it names a latest version, the release-tag
    /// invariant's.
    private func changelogDiagnostics(
        projectRoot: String, config: ReleaseReadinessAuditorConfig, version: String?, tags: [String]
    ) -> [Diagnostic] {
        let changelogFullPath = (projectRoot as NSString).appendingPathComponent(config.changelogPath)
        // SECURITY: CLI tool reads local project file — path derived from validated project root
        guard FileManager.default.fileExists(atPath: changelogFullPath) else {
            return [Diagnostic(
                severity: .warning,
                message: "No CHANGELOG found at \(config.changelogPath)",
                filePath: changelogFullPath,
                ruleId: "release-changelog"
            )]
        }
        var diagnostics: [Diagnostic] = []
        do {
            let content = try String(contentsOfFile: changelogFullPath, encoding: .utf8)
            diagnostics.append(
                contentsOf: Self.checkChangelog(content: content, version: version)
            )
            // The invariant, split into the three questions it used to conflate: is the
            // version tagged, does the tag contain what it claims, and is the tag actually
            // going to the remote. See `ReleaseTagInvariant`.
            if config.checkVersionTagParity, let latest = Self.parseLatestChangelogVersion(content: content) {
                diagnostics += tagInvariantDiagnostics(
                    latest: latest, tags: tags, changelogPath: config.changelogPath, projectRoot: projectRoot)
            }
        // logging: the error becomes a reported warning diagnostic — translated, not lost
        } catch {
            diagnostics.append(Diagnostic(
                severity: .warning,
                message: "Could not read CHANGELOG at \(config.changelogPath): \(error.localizedDescription)",
                filePath: changelogFullPath,
                ruleId: "release-changelog"
            ))
        }
        return diagnostics
    }

    /// Whether `latest` is tagged, whether the tag holds what it claims, and whether it is
    /// going to the remote.
    private func tagInvariantDiagnostics(
        latest: String, tags: [String], changelogPath: String, projectRoot: String
    ) -> [Diagnostic] {
        var diagnostics = ReleaseTagInvariant.parity(
            version: latest, tags: tags, isBoundary: pushedRefs != nil)

        if let tag = ReleaseTagInvariant.matchingTag(for: latest, in: tags) {
            let publishing = pushedRefs?.contains {
                !$0.isDeletion && $0.tagName == tag
            } ?? false
            diagnostics += ReleaseTagInvariant.identity(
                version: latest, tag: tag,
                changelogAtTag: changelog(at: tag, path: changelogPath, in: projectRoot),
                isPublishing: publishing)
        }

        diagnostics += ReleaseTagInvariant.boundary(
            version: latest, tags: tags, pushedRefs: pushedRefs,
            remoteHasTag: { remoteHasTag($0, in: projectRoot) })
        return diagnostics
    }

    /// The README's markers and, when configured, whether every dependency version it
    /// advertises resolves to a tag.
    private func readmeDiagnostics(
        projectRoot: String, config: ReleaseReadinessAuditorConfig, tags: [String]
    ) -> [Diagnostic] {
        let allMarkers = Self.defaultMarkers + config.additionalMarkers
        let readmeFullPath = (projectRoot as NSString).appendingPathComponent(config.readmePath)
        // SECURITY: CLI tool reads local project file — path derived from validated project root
        guard FileManager.default.fileExists(atPath: readmeFullPath) else {
            return [Diagnostic(
                severity: .warning,
                message: "No README found at \(config.readmePath)",
                filePath: readmeFullPath,
                ruleId: "release-todo-readme"
            )]
        }
        var diagnostics: [Diagnostic] = []
        do {
            let content = try String(contentsOfFile: readmeFullPath, encoding: .utf8)
            diagnostics.append(
                contentsOf: Self.checkReadme(
                    content: content,
                    markers: allMarkers,
                    filePath: readmeFullPath
                )
            )
            // Every dependency version the README advertises must resolve to a tag.
            if config.checkDependencyResolvability {
                let advertised = Self.parseReadmeDependencyVersions(content: content)
                diagnostics.append(
                    contentsOf: Self.checkDependencyVersionsResolvable(
                        readmeVersions: advertised,
                        tags: tags,
                        isBoundary: pushedRefs != nil,
                        filePath: readmeFullPath
                    )
                )
            }
        } catch {
            Self.logger.warning("Could not read README at \(config.readmePath, privacy: .public): \(error.localizedDescription, privacy: .public)")
            diagnostics.append(Diagnostic(
                severity: .warning,
                message: "Could not read README at \(config.readmePath): \(error.localizedDescription)",
                filePath: readmeFullPath,
                ruleId: "release-todo-readme"
            ))
        }
        return diagnostics
    }

    /// Checks changelog content for a matching version entry.
    ///
    /// - Parameters:
    ///   - content: The full text of the CHANGELOG file.
    ///   - version: The version string to look for, or nil if version could not be detected.
    /// - Returns: An array of diagnostics. Empty if the version is found or version is nil.
    static func checkChangelog(content: String, version: String?) -> [Diagnostic] {
        guard let version else {
            // Cannot verify without a version; skip silently
            return []
        }

        let lines = content.lines
        let versionFound = lines.contains { line in
            line.contains(version)
        }

        guard versionFound else {
            return [
                Diagnostic(
                    severity: .warning,
                    message: "CHANGELOG has no entry for version \(version)",
                    ruleId: "release-changelog"
                )
            ]
        }

        return []
    }

    // MARK: - README Checking

    /// Checks README content for marker patterns like TODO, FIXME, etc.
    ///
    /// - Parameters:
    ///   - content: The full text of the README file.
    ///   - markers: The list of marker strings to search for (case-insensitive).
    ///   - filePath: The file path for diagnostic reporting.
    /// - Returns: An array of diagnostics, one per line containing a marker.
    static func checkReadme(
        content: String,
        markers: [String],
        filePath: String
    ) -> [Diagnostic] {
        guard !markers.isEmpty else { return [] }

        let lines = content.lines
        var diagnostics: [Diagnostic] = []
        let markerPatterns: [(String, Regex<AnyRegexOutput>)] = markers.compactMap { marker in
            let escaped = NSRegularExpression.escapedPattern(for: marker)
            do {
                let pattern = try Regex("(?i)\\b\(escaped)\\b")
                return (marker.uppercased(), pattern)
            } catch {
                logger.warning("Failed to compile regex for marker '\(marker, privacy: .public)': \(error.localizedDescription, privacy: .public)")
                return nil
            }
        }

        for (index, line) in lines.enumerated() {
            for (markerName, pattern) in markerPatterns {
                if line.contains(pattern) {
                    diagnostics.append(Diagnostic(
                        severity: .warning,
                        message: "README contains '\(markerName)' marker",
                        filePath: filePath,
                        lineNumber: index + 1,
                        ruleId: "release-todo-readme"
                    ))
                    break // One diagnostic per line, even if multiple markers match
                }
            }
        }

        return diagnostics
    }

    // MARK: - Source TODO Checking

    /// Checks source file content for TODO/FIXME comments without issue references.
    ///
    /// When `requireIssueReference` is true, flags bare `TODO` and `FIXME` markers
    /// that lack a parenthesized reference such as `TODO(#123)` or `FIXME(JIRA-456)`.
    ///
    /// - Parameters:
    ///   - content: The full text of a Swift source file.
    ///   - filePath: The file path for diagnostic reporting.
    ///   - requireIssueReference: Whether to require issue references on TODOs.
    /// - Returns: An array of diagnostics for bare TODO/FIXME comments.
    static func checkSourceTodos(
        content: String,
        filePath: String,
        requireIssueReference: Bool
    ) -> [Diagnostic] {
        guard requireIssueReference else { return [] }

        let lines = content.lines
        var diagnostics: [Diagnostic] = []

        // Pattern: TODO or FIXME followed immediately by ( means it has a reference
        // We flag lines with TODO/FIXME that do NOT have a parenthesized reference
        let todoPattern = #/(?i)\b(TODO|FIXME)\b/#
        let refPattern = #/(?i)\b(TODO|FIXME)\s*\(/#

        for (index, line) in lines.enumerated() {
            guard line.contains(todoPattern) else { continue }

            // If the line has TODO(...) or FIXME(...), it has a reference
            if line.contains(refPattern) {
                continue
            }

            diagnostics.append(Diagnostic(
                severity: .warning,
                message: "TODO/FIXME without issue reference",
                filePath: filePath,
                lineNumber: index + 1,
                ruleId: "release-todo-sources"
            ))
        }

        return diagnostics
    }

    // MARK: - Version / Tag Parity

    /// Normalizes a version string by trimming whitespace, stripping a monorepo
    /// `Project@` tag prefix, and stripping a leading `v`/`V`.
    ///
    /// Handles the monorepo tag convention (`GameApp@v0.1.0`) alongside plain
    /// (`v1.2.0`) and bare (`1.0.0`) forms so all three normalize to the same bare
    /// semver — the CHANGELOG parser already extracts a bare semver, so the tag
    /// side must reduce to one too for parity to match.
    ///
    /// - Parameter raw: A version or tag string such as `"GameApp@v0.1.0"`,
    ///   `"v1.2.0"`, or `" 1.0.0 "`.
    /// - Returns: The bare semver string, e.g. `"1.2.0"`.
    /// A SemVer version with its optional pre-release identifier.
    ///
    /// `1.0.0`, `1.0.0-alpha.1`, `3.0.0-rc.2`. The suffix is `-` followed by dot-separated
    /// alphanumerics, and it deliberately does **not** cross whitespace: a CHANGELOG heading
    /// reads `## [1.0.0] - 2026-09-21`, and a looser pattern reads the date as the version.
    /// Computed rather than stored: `Regex` is not `Sendable`, and a shared static of one
    /// is a global with mutable state as far as strict concurrency is concerned.
    static var semverWithPreRelease: Regex<(Substring, Substring)> {
        #/v?(\d+\.\d+(?:\.\d+)?(?:-[0-9A-Za-z.-]+)?)/#
    }

    static func normalizeVersion(_ raw: String) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Drop a monorepo scope prefix like `Project@` (keep only what follows the last `@`).
        if let lastAt = trimmed.lastIndex(of: "@") {
            trimmed = String(trimmed[trimmed.index(after: lastAt)...])
        }
        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            return String(trimmed.dropFirst())
        }
        return trimmed
    }

    /// Extracts the topmost *released* version from a CHANGELOG, skipping an `Unreleased` heading.
    ///
    /// Recognizes headings like `## 2.0.1`, `## [1.4.0] - 2026-06-07`, and `## v3.1.0`.
    ///
    /// - Parameter content: The full text of the CHANGELOG.
    /// - Returns: The latest released version (normalized), or nil if only an
    ///   `Unreleased` section (or no version heading) is present.
    public static func parseLatestChangelogVersion(content: String) -> String? {
        let headingPattern = #/^\s*#{1,6}\s+(.*)$/#
        // **The pre-release identifier is part of the version.** Dropping it here while the
        // tag side keeps it made the two disagree about the same release: `## [1.0.0-alpha.1]`
        // read as `1.0.0`, the tag `v1.0.0-alpha.1` normalised to `1.0.0-alpha.1`, and the tag
        // set never contained what the CHANGELOG asked for — so a documented pre-release was
        // reported untagged however it was tagged. Two projects hit it at once.
        //
        // The suffix stops at whitespace, which is what keeps `## [1.0.0] - 2026-09-21` from
        // reading the date as part of the version.
        let semverPattern = Self.semverWithPreRelease
        for line in content.lines {
            guard let heading = line.firstMatch(of: headingPattern) else { continue }
            let text = String(heading.1)
            if text.lowercased().contains("unreleased") { continue }
            if let semver = text.firstMatch(of: semverPattern) {
                return String(semver.1)
            }
        }
        return nil
    }

    /// Extracts dependency versions a README advertises for consumers to resolve against.
    ///
    /// Recognizes `from: "X.Y.Z"` and `.exact("X.Y.Z")` (the latter also covers
    /// `upToNextMajor(from: "X.Y.Z")` via its `from:` clause).
    ///
    /// - Parameter content: The full text of the README.
    /// - Returns: The advertised version strings (normalized, de-duplicated, order-preserving).
    static func parseReadmeDependencyVersions(content: String) -> [String] {
        // Quoted, so the suffix cannot run past the closing quote — see `semverWithPreRelease`.
        let fromPattern = #/from:\s*"(\d+\.\d+(?:\.\d+)?(?:-[0-9A-Za-z.-]+)?)"/#
        let exactPattern = #/\.exact\(\s*"(\d+\.\d+(?:\.\d+)?(?:-[0-9A-Za-z.-]+)?)"\s*\)/#
        var found: [String] = []
        var seen: Set<String> = []
        func collect(_ version: Substring) {
            let normalized = normalizeVersion(String(version))
            if seen.insert(normalized).inserted {
                found.append(normalized)
            }
        }
        for match in content.matches(of: fromPattern) { collect(match.1) }
        for match in content.matches(of: exactPattern) { collect(match.1) }
        return found
    }

    /// Verifies every README-advertised dependency version resolves to an existing tag.
    ///
    /// Severity follows the same rule as ``ReleaseTagInvariant/parity(version:tags:isBoundary:)``,
    /// and for the same reason: a release commit bumps the README's `from:` pin and the
    /// CHANGELOG heading together, so the tag has to name a commit that does not exist until
    /// that commit is made. Blocking at commit time asks for the tag first and the commit
    /// first at once, and a rule satisfiable only by inverting the project's own order is how
    /// `--no-verify` gets its first exception. The harm this rule names needs a consumer, and
    /// a consumer needs a push.
    ///
    /// - Parameters:
    ///   - readmeVersions: Versions advertised in the README (from `parseReadmeDependencyVersions`).
    ///   - tags: The project's git tags.
    ///   - isBoundary: Whether this run is a push boundary, which is what earns the error.
    ///   - filePath: Optional path used for diagnostic reporting.
    /// - Returns: One diagnostic per advertised version with no matching tag — `.error` at a
    ///   push boundary, `.note` elsewhere.
    static func checkDependencyVersionsResolvable(
        readmeVersions: [String],
        tags: [String],
        isBoundary: Bool,
        filePath: String? = nil
    ) -> [Diagnostic] {
        let normalizedTags = Set(tags.map(normalizeVersion))
        return readmeVersions.compactMap { version in
            guard !normalizedTags.contains(normalizeVersion(version)) else { return nil }
            return Diagnostic(
                severity: isBoundary ? .error : .note,
                message: isBoundary
                    ? "README advertises dependency version \(version) but no matching git tag exists — consumers following the README cannot resolve the package."
                    : "README advertises dependency version \(version) with no matching git tag yet. Tag it before pushing; this is a note because the tag names a commit that does not exist until you make it.",
                filePath: filePath,
                ruleId: "release-unresolvable-dependency",
                suggestedFix: "git tag -a v\(version) -m \"Version \(version)\" && git push --atomic origin HEAD v\(version)"
            )
        }
    }

    /// Reads `CHANGELOG.md` as of a tag, for the identity check.
    ///
    /// - Parameters:
    ///   - tag: The tag to read at.
    ///   - path: The changelog's path relative to the project root.
    ///   - directory: The project root.
    /// - Returns: The file's contents at that tag, or `nil` when it cannot be read — which the
    ///   caller treats as "no evidence", never as "mismatch".
    private func changelog(at tag: String, path: String, in directory: String) -> String? {
        // SECURITY: subprocess with hardcoded /usr/bin/git executable path
        do {
            let result = try ProcessRunner.run(
                "/usr/bin/git",
                arguments: ["show", "\(tag):\(path)"],
                currentDirectory: directory
            )
            guard result.exitCode == 0 else { return nil }
            return result.stdout
        } catch {
            Self.logger.notice("git show \(tag, privacy: .public):\(path, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Whether the remote already carries a tag.
    ///
    /// The only place this checker touches the network, and it is reached only at a push
    /// boundary and only when the tag is absent from the refs being pushed — so the common
    /// case, `git push --atomic origin HEAD vX.Y.Z`, answers from the ref list for free.
    ///
    /// - Parameters:
    ///   - tag: The tag name.
    ///   - directory: The project root.
    /// - Returns: `true` when the remote has it. An unreachable remote answers `true`, because
    ///   refusing a push on evidence we could not gather would block work for a network fault.
    private func remoteHasTag(_ tag: String, in directory: String) -> Bool {
        // SECURITY: subprocess with hardcoded /usr/bin/git executable path
        do {
            let result = try ProcessRunner.run(
                "/usr/bin/git",
                arguments: ["ls-remote", "--tags", "origin", "refs/tags/\(tag)"],
                currentDirectory: directory
            )
            guard result.exitCode == 0 else { return true }
            return !result.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        } catch {
            Self.logger.notice("git ls-remote for \(tag, privacy: .public) failed; treating the remote as satisfied: \(error.localizedDescription, privacy: .public)")
            return true
        }
    }

    /// Lists the project's git tags. Returns an empty array when git is unavailable or not a repo.
    ///
    /// - Parameter directory: The project root directory path.
    /// - Returns: The tag names as reported by `git tag`, or an empty array.
    private func gitTags(in directory: String) -> [String] {
        // SECURITY: subprocess with hardcoded /usr/bin/git executable path
        do {
            let result = try ProcessRunner.run(
                "/usr/bin/git",
                arguments: ["tag"],
                currentDirectory: directory
            )
            guard result.exitCode == 0 else { return [] }
            return result.stdout
                .lines
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        } catch {
            Self.logger.warning("git tag failed in \(directory, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return []
        }
    }

    // MARK: - Private Helpers

    /// Attempts to detect the current project version from git tags.
    ///
    /// Falls back to scanning source files for `version:` patterns if git is unavailable.
    ///
    /// - Parameter projectRoot: The project root directory path.
    /// - Returns: A version string, or nil if detection fails.
    private func detectVersion(projectRoot: String) -> String? {
        // Try git describe first
        if let gitVersion = runGitDescribe(in: projectRoot) {
            return gitVersion
        }

        // Fallback: scan for version in source files
        return scanForVersionInSources(projectRoot: projectRoot)
    }

    /// Runs `git describe --tags --abbrev=0` to get the latest tag.
    ///
    /// - Parameter directory: The directory to run git in.
    /// - Returns: The tag string (trimmed), or nil on failure.
    private func runGitDescribe(in directory: String) -> String? {
        // SECURITY: subprocess with hardcoded /usr/bin/git executable path
        do {
            let result = try ProcessRunner.run(
                "/usr/bin/git",
                arguments: ["describe", "--tags", "--abbrev=0"],
                currentDirectory: directory
            )

            guard result.exitCode == 0 else { return nil }

            let trimmed = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            // Strip leading 'v' if present (e.g., v1.2.0 -> 1.2.0)
            if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
                return String(trimmed.dropFirst())
            }
            return trimmed.isEmpty ? nil : trimmed
        } catch {
            Self.logger.warning("git describe failed in \(directory, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Scans source files for a `version:` or `version =` pattern.
    ///
    /// Delegates to ``ReleasePreflight/declaredVersion(inProjectAt:)`` so the checker and the
    /// release preflight answer "what version does this project declare?" the same way. Two
    /// copies of this heuristic would drift, and the pair disagreeing about a project's version
    /// is the exact failure this rule exists to catch.
    ///
    /// - Parameter projectRoot: The project root directory path.
    /// - Returns: A version string if found, or nil.
    private func scanForVersionInSources(projectRoot: String) -> String? {
        ReleasePreflight.declaredVersion(inProjectAt: projectRoot)
    }

    /// Recursively scans the Sources directory for Swift files with bare TODOs.
    ///
    /// - Parameters:
    ///   - path: The absolute path to the Sources directory.
    ///   - requireIssueReference: Whether to require issue references.
    ///   - excludePatterns: Glob patterns to exclude.
    /// - Returns: An array of diagnostics from all scanned files.
    private func scanSourceDirectory(
        at path: String,
        requireIssueReference: Bool,
        excludePatterns: [String]
    ) -> [Diagnostic] {
        var diagnostics: [Diagnostic] = []

        for entry in FileTreeWalker(root: path) {
            let relativePath = entry.relativePath
            guard relativePath.hasSuffix(".swift") else { continue }

            // Skip excluded patterns
            let excluded = excludePatterns.contains { pattern in
                relativePath.contains(
                    pattern.replacingOccurrences(of: "**/", with: "")
                        .replacingOccurrences(of: "/**", with: "")
                )
            }
            if excluded { continue }

            let fullPath = entry.path
            do {
                let content = try String(contentsOfFile: fullPath, encoding: .utf8)
                diagnostics.append(
                    contentsOf: Self.checkSourceTodos(
                        content: content,
                        filePath: fullPath,
                        requireIssueReference: requireIssueReference
                    )
                )
            } catch {
                Self.logger.warning("Skipping unreadable source file during TODO scan \(fullPath, privacy: .public): \(error.localizedDescription, privacy: .public)")
                continue
            }
        }

        return diagnostics
    }
}
