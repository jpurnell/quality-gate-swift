import Foundation
import QualityGateLogging

/// Extracts module architecture from Package.swift dependency graph.
public struct ArchitectureExtractor: MemoryExtractor, Sendable {
    private static let logger = Logger(subsystem: "com.quality-gate", category: "ArchitectureExtractor")
    /// Unique identifier for this extractor.
    public let id = "architecture"

    /// Creates a new architecture extractor.
    public init() {}

    /// Parses Package.swift targets and their dependencies to build a module graph.
    public func extract(
        projectRoot: String,
        guidelinesPath: String,
        globalClaudeMD: String?
    ) async throws -> [MemoryEntry] {
        let packagePath = (projectRoot as NSString).appendingPathComponent("Package.swift")
        guard FileManager.default.fileExists(atPath: packagePath) else { return [] } // SAFETY: reads Package.swift from project root

        let source = try String(contentsOfFile: packagePath, encoding: .utf8)
        let targets = parseTargetsWithDeps(from: source)

        guard !targets.isEmpty else { return [] }

        var lines: [String] = []
        lines.append("**Module dependency graph:**\n")
        for target in targets.sorted(by: { $0.name < $1.name }) {
            if target.deps.isEmpty {
                lines.append("- **\(target.name)** (no internal deps)")
            } else {
                lines.append("- **\(target.name)** → \(target.deps.joined(separator: ", "))")
            }
        }

        return [
            MemoryEntry(
                filename: "project_architecture.md",
                name: "Module Architecture",
                description: "Module dependency graph (\(targets.count) targets)",
                type: "project",
                body: lines.joined(separator: "\n")
            )
        ]
    }

    // MARK: - Parsing

    private struct TargetInfo {
        let name: String
        let deps: [String]
    }

    /// Parse target declarations and their internal dependencies.
    private func parseTargetsWithDeps(from source: String) -> [TargetInfo] {
        var results: [TargetInfo] = []

        // Match .target(name: "X", dependencies: [...]) and .executableTarget(...)
        let targetPattern = #"\.(target|executableTarget|testTarget)\s*\(\s*name:\s*"([^"]+)"([^)]*)\)"#
        let regex: NSRegularExpression
        do {
            regex = try NSRegularExpression(pattern: targetPattern, options: .dotMatchesLineSeparators)
        } catch {
            Self.logger.warning("Failed to compile target regex: \(error.localizedDescription, privacy: .public)")
            return []
        }

        let nsSource = source as NSString
        let matches = regex.matches(in: source, range: NSRange(location: 0, length: nsSource.length))

        for match in matches {
            guard match.numberOfRanges >= 3 else { continue }
            let name = nsSource.substring(with: match.range(at: 2))

            // Extract internal dependencies (quoted strings in dependencies: [...])
            var deps: [String] = []
            if match.numberOfRanges >= 4 {
                // A dependency regex that does not compile skips the target.
                guard let found = internalDependencies(in: nsSource.substring(with: match.range(at: 3))) else { continue }
                deps = found
            }

            results.append(TargetInfo(name: name, deps: deps))
        }

        return results
    }

    /// The quoted names in the `dependencies: [...]` of a target's remaining arguments; empty when it has none, `nil`
    /// (logged) when the dependency pattern does not compile.
    private func internalDependencies(in rest: String) -> [String]? {
        guard let depsRange = rest.range(of: #"dependencies:\s*\["#, options: .regularExpression) else { return [] }
        let afterDeps = rest[depsRange.upperBound...]
        // Find simple string deps like "CoreModule"
        let depPattern = #""([^"]+)""#
        let depRegex: NSRegularExpression
        do {
            depRegex = try NSRegularExpression(pattern: depPattern)
        } catch {
            Self.logger.warning("Failed to compile dependency regex: \(error.localizedDescription, privacy: .public)")
            return nil
        }
        let nsRest = String(afterDeps) as NSString
        let depMatches = depRegex.matches(
            in: String(afterDeps),
            range: NSRange(location: 0, length: nsRest.length)
        )
        var deps: [String] = []
        for depMatch in depMatches {
            guard depMatch.numberOfRanges >= 2 else { continue }
            let dep = nsRest.substring(with: depMatch.range(at: 1))
            deps.append(dep)
        }
        return deps
    }
}
