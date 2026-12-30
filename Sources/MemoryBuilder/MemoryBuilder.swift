import Foundation
import QualityGateLogging
import QualityGateCore

/// Generates and updates `.claude/memory/` files by analyzing project state.
///
/// MemoryBuilder extracts project profile, architecture, conventions, active work,
/// ADR summaries, and environment info from the codebase and writes them as
/// tagged memory files that Claude Code loads at session start.
public struct MemoryBuilder: QualityChecker, Sendable {
    private static let logger = Logger(subsystem: "com.quality-gate", category: "MemoryBuilder")

    /// Unique checker identifier used in diagnostics and CLI filtering.
    public let id = "memory-builder"
    /// Human-readable name shown in check results.
    public let name = "Memory Builder"

    /// One sentence: what this checker finds. The README's description column.
    public let summary = "Claude Code project memory generation and validation"

    /// The README section this checker is documented under.
    public let category = CheckerCategory.projectHealth

    /// What this checker's findings are about — see `CheckerKind`.
    /// excluded from survey profiles by its effect, not its kind
    public let kind = CheckerKind.convention

    /// What this checker leaves behind — see `CheckerEffect`.
    public let effect = CheckerEffect.writesOutsideTree

    /// Analyses source without running it — safe to point at a stranger's package.
    public let executesProjectCode = false
    /// Relative path to the development-guidelines directory.
    private let guidelinesPath: String

    /// Creates a MemoryBuilder targeting the given guidelines directory.
    /// - Parameter guidelinesPath: Relative path from project root to the development-guidelines directory.
    public init(guidelinesPath: String = "development-guidelines") {
        self.guidelinesPath = guidelinesPath
    }

    /// Runs all extractors, writes memory files, and validates the result.
    /// - Parameter configuration: The quality-gate configuration for this run.
    /// - Returns: A check result with diagnostics for each written or skipped file.
    public func check(configuration: Configuration) async throws -> CheckResult {
        let startTime = ContinuousClock.now
        let projectRoot = configuration.resolvedProjectRoot.path

        // Load global CLAUDE.md for deduplication
        let globalClaudeMD = loadGlobalClaudeMD()

        // Auto-detect memory output path
        let memoryDir = detectMemoryDir(projectRoot: projectRoot)
        var diagnostics: [Diagnostic] = []

        // Run all extractors
        let allEntries = await runExtractors(
            projectRoot: projectRoot, globalClaudeMD: globalClaudeMD, diagnostics: &diagnostics)

        // Write memory files
        if let memoryDir {
            try writeMemoryFiles(allEntries, to: memoryDir, projectRoot: projectRoot, diagnostics: &diagnostics)
        } else {
            diagnostics.append(Diagnostic(
                severity: .warning,
                message: "Could not detect .claude/ memory directory — skipping file writes",
                ruleId: "memory-builder.no-output-dir"
            ))
        }

        let duration = ContinuousClock.now - startTime
        let hasWarnings = diagnostics.contains { $0.severity == .warning }
        return CheckResult(
            checkerId: id,
            status: hasWarnings ? .warning : .passed,
            diagnostics: diagnostics,
            duration: duration
        )
    }

    // MARK: - Check phases

    /// The global CLAUDE.md, for deduplication; `nil` (logged) when it cannot be read.
    private func loadGlobalClaudeMD() -> String? {
        let globalClaudePath = NSHomeDirectory() + "/.claude/CLAUDE.md"
        do {
            return try String(contentsOfFile: globalClaudePath, encoding: .utf8)
        } catch {
            Self.logger.warning("Could not read global CLAUDE.md at \(globalClaudePath, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Runs every extractor in order; a failing one is logged and reported as a warning.
    private func runExtractors(
        projectRoot: String, globalClaudeMD: String?, diagnostics: inout [Diagnostic]
    ) async -> [MemoryEntry] {
        let extractors: [any MemoryExtractor] = [
            ProjectProfileExtractor(),
            ArchitectureExtractor(),
            ConventionExtractor(),
            ActiveWorkExtractor(),
            ADRExtractor(),
            EnvironmentExtractor(),
        ]

        var allEntries: [MemoryEntry] = []
        for extractor in extractors {
            do {
                let entries = try await extractor.extract(
                    projectRoot: projectRoot,
                    guidelinesPath: guidelinesPath,
                    globalClaudeMD: globalClaudeMD
                )
                allEntries.append(contentsOf: entries)
            } catch {
                Self.logger.warning("Extractor '\(extractor.id, privacy: .public)' failed: \(error.localizedDescription, privacy: .public)")
                diagnostics.append(Diagnostic(
                    severity: .warning,
                    message: "Extractor '\(extractor.id)' failed: \(error.localizedDescription)",
                    ruleId: "memory-builder.\(extractor.id)-failed"
                ))
            }
        }
        return allEntries
    }

    /// Writes each generated entry (never overwriting a manually written file), merges the index, and validates.
    private func writeMemoryFiles(
        _ allEntries: [MemoryEntry], to memoryDir: String, projectRoot: String, diagnostics: inout [Diagnostic]
    ) throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: memoryDir) { // SAFETY: checks .claude/memory dir derived from project root
            try fm.createDirectory(atPath: memoryDir, withIntermediateDirectories: true) // SAFETY: creates .claude/memory output dir
        }

        for entry in allEntries {
            let filePath = (memoryDir as NSString).appendingPathComponent(entry.filename)

            // Only overwrite if the file is generated or doesn't exist
            if fm.fileExists(atPath: filePath) { // SAFETY: checks generated memory file in .claude/memory
                let existing = try String(contentsOfFile: filePath, encoding: .utf8)
                guard MemoryWriter.isGenerated(existing) else {
                    diagnostics.append(Diagnostic(
                        severity: .note,
                        message: "Skipped \(entry.filename) — manually written",
                        ruleId: "memory-builder.skip-manual"
                    ))
                    continue
                }
            }

            let rendered = MemoryWriter.render(entry)
            try rendered.write(toFile: filePath, atomically: true, encoding: .utf8)
            diagnostics.append(Diagnostic(
                severity: .note,
                message: "Updated \(entry.filename)",
                ruleId: "memory-builder.updated"
            ))
        }

        // Update MEMORY.md index
        let indexPath = (memoryDir as NSString).appendingPathComponent("MEMORY.md")
        let existingIndex: String
        do {
            existingIndex = try String(contentsOfFile: indexPath, encoding: .utf8)
        } catch {
            Self.logger.warning("Could not read existing MEMORY.md index at \(indexPath, privacy: .public): \(error.localizedDescription, privacy: .public)")
            existingIndex = ""
        }
        let newIndex = MemoryWriter.mergeIndex(existing: existingIndex, entries: allEntries)
        try newIndex.write(toFile: indexPath, atomically: true, encoding: .utf8)
        // Post-extraction validation
        let packagePath = (projectRoot as NSString).appendingPathComponent("Package.swift")
        let validationDiags = MemoryFileValidator.validate(
            memoryDir: memoryDir,
            projectRoot: projectRoot,
            packagePath: packagePath
        )
        diagnostics.append(contentsOf: validationDiags)
    }

    // MARK: - Path Detection

    /// Detect the .claude/projects/.../memory/ directory.
    ///
    /// Strategy: look for CLAUDE_PROJECT_DIR env var, then walk up from cwd
    /// to find a .claude/ directory with a projects/ subdirectory.
    private func detectMemoryDir(projectRoot: String) -> String? {
        // Try CLAUDE_PROJECT_DIR first
        if let envDir = ProcessInfo.processInfo.environment["CLAUDE_PROJECT_DIR"] {
            let memDir = (envDir as NSString).appendingPathComponent("memory")
            return memDir
        }

        // Fall back: construct the Claude project path from the project root
        // Claude uses ~/.claude/projects/<mangled-path>/memory/
        let home = NSHomeDirectory()
        let mangled = projectRoot.replacingOccurrences(of: "/", with: "-")
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        let memDir = "\(home)/.claude/projects/-\(mangled)/memory"
        return memDir
    }
}
