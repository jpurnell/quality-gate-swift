import ArgumentParser
import Foundation
import QualityGateLogging
import IJSAggregator
import QualityGateCore

/// Generate or update a corpus manifest from telemetry project directories.
struct GenerateManifest: AsyncParsableCommand {
    private static let logger = Logger(subsystem: "com.quality-gate", category: "GenerateManifest")

    static let configuration = CommandConfiguration(
        commandName: "generate-manifest",
        abstract: "Generate or update a corpus manifest.yml from telemetry project directories."
    )

    @Option(name: .long, help: "Path to the IJS corpus directory (must contain telemetry/)")
    var corpusPath: String

    @Flag(name: .shortAndLong, help: "Verbose output")
    var verbose: Bool = false

    func run() async throws {
        let fm = FileManager.default
        let telemetryDir = "\(corpusPath)/telemetry" // SAFETY: configured corpus path

        guard fm.fileExists(atPath: telemetryDir) else { // SAFETY: read-only check on configured path
            print("[generate-manifest] Error: No telemetry directory found at \(telemetryDir)")
            throw ExitCode(1)
        }

        // Discover project directories under telemetry/
        let projectDirs = try Self.projectDirectories(in: telemetryDir)

        guard !projectDirs.isEmpty else {
            print("[generate-manifest] Error: No project directories found in \(telemetryDir)")
            throw ExitCode(1)
        }

        if verbose {
            print("[generate-manifest] Found \(projectDirs.count) project(s): \(projectDirs.joined(separator: ", "))")
        }

        // Load existing manifest if present
        let manifestURL = URL(fileURLWithPath: "\(corpusPath)/manifest.yml")
        let existingManifest = loadExistingManifest(at: manifestURL)

        // Build the output YAML
        let yaml = buildManifestYAML(
            projects: projectDirs,
            existingManifest: existingManifest
        )

        // Write manifest
        do {
            try yaml.write(toFile: manifestURL.path, atomically: true, encoding: .utf8)
        } catch {
            print("[generate-manifest] Error: Cannot write manifest: \(error.localizedDescription)")
            throw ExitCode(1)
        }

        print("[generate-manifest] Wrote manifest to \(manifestURL.path)")
        print("[generate-manifest]   \(projectDirs.count) project(s)")
        let groupCount = existingManifest?.groups.count ?? 0
        print("[generate-manifest]   \(groupCount) group(s) preserved")
    }

    /// The project directories directly under `telemetryDir`, sorted; a child that resolves
    /// outside it is not one.
    private static func projectDirectories(in telemetryDir: String) throws -> [String] {
        let fm = FileManager.default
        do {
            return try fm.contentsOfDirectory(atPath: telemetryDir) // SAFETY: reads configured corpus
                .filter { name in
                    var isDir: ObjCBool = false
                    let childPath = URL(fileURLWithPath: telemetryDir)
                        .appendingPathComponent(name).standardized.path
                    guard RunEnvironment.path(
                        URL(fileURLWithPath: childPath), isInside: URL(fileURLWithPath: telemetryDir)
                    ) else { return false }
                    return fm.fileExists(
                        atPath: childPath,
                        isDirectory: &isDir
                    ) && isDir.boolValue
                }
                .sorted()
        } catch {
            print("[generate-manifest] Error: Cannot read telemetry directory: \(error.localizedDescription)")
            throw ExitCode(1)
        }
    }

    /// The manifest already at `manifestURL`, or `nil` when there is none or it cannot be parsed.
    private func loadExistingManifest(at manifestURL: URL) -> CorpusManifest? {
        guard FileManager.default.fileExists(atPath: manifestURL.path) else { // SAFETY: read-only check on configured path
            if verbose {
                print("[generate-manifest] No existing manifest found, creating new one")
            }
            return nil
        }
        do {
            let existingManifest = try CorpusManifest.load(from: manifestURL)
            if verbose {
                print("[generate-manifest] Loaded existing manifest with \(existingManifest.projects.count) project(s) and \(existingManifest.groups.count) group(s)")
            }
            return existingManifest
        } catch {
            Self.logger.warning("Cannot parse existing manifest, starting fresh: \(error.localizedDescription, privacy: .public)")
            print("[generate-manifest] Warning: Cannot parse existing manifest, starting fresh: \(error.localizedDescription)")
            return nil
        }
    }

    /// Builds a human-readable YAML string for the manifest.
    ///
    /// - Parameters:
    ///   - projects: Sorted list of project directory names.
    ///   - existingManifest: Previously loaded manifest to preserve entries and groups.
    /// - Returns: A YAML string ready to write to `manifest.yml`.
    func buildManifestYAML(projects: [String], existingManifest: CorpusManifest?) -> String {
        var lines: [String] = []
        lines.append("# Generated by quality-gate generate-manifest")
        lines.append("# Re-run to pick up new projects. Groups are preserved on regeneration.")
        lines.append("")
        lines.append("projects:")

        for project in projects.sorted() {
            lines.append(contentsOf: projectLines(project, entry: existingManifest?.projects[project]))
        }

        lines.append("")
        lines.append("groups:")
        lines.append(contentsOf: Self.groupLines(existingManifest?.groups ?? [:]))

        lines.append("")
        return lines.joined(separator: "\n")
    }

    /// The YAML lines for one project, keeping what its existing entry recorded.
    private func projectLines(_ project: String, entry: CorpusManifestEntry?) -> [String] {
        let lifecycle = entry?.lifecycle.rawValue ?? "active"
        let changedAt = entry?.changedAt ?? Date()
        var lines = [
            "  \(project):",
            "    lifecycle: \(lifecycle)",
            "    changedAt: \(iso8601String(changedAt))",
        ]
        if let reason = entry?.reason {
            lines.append("    reason: \"\(reason)\"")
        }
        if let tierOverride = entry?.tierOverride {
            lines.append("    tierOverride: \(tierOverride.rawValue)")
        }
        return lines
    }

    /// The YAML lines under `groups:` — the existing groups, or an example when there are none.
    private static func groupLines(_ existingGroups: [String: [String]]) -> [String] {
        guard !existingGroups.isEmpty else {
            return [
                "  # Add groups here. Example:",
                "  # MyProject:",
                "  #   - MyProject",
                "  #   - MyProjectUI",
                "  #   - MyProjectTests",
            ]
        }
        var lines: [String] = []
        for groupName in existingGroups.keys.sorted() {
            let members = existingGroups[groupName] ?? []
            lines.append("  \(groupName):")
            for member in members.sorted() {
                lines.append("    - \(member)")
            }
        }
        return lines
    }

    /// Formats a date as an ISO 8601 string.
    /// - Parameter date: The date to format.
    /// - Returns: An ISO 8601 formatted string.
    private func iso8601String(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }
}
