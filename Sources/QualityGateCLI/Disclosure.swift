import ArgumentParser
import DisclosureAuditor
import Foundation
import QualityGateCore
import QualityGateLogging

/// `quality-gate disclosure` — could this repository be made public today?
///
/// Read-only. See `AnyRepositoryCouldGoPublicToday.md`. Reports classes, counts and places; never what matched.
struct Disclosure: AsyncParsableCommand {

    private static let logger = Logger(subsystem: "com.quality-gate", category: "DisclosureCommand")

    static let configuration = CommandConfiguration(
        commandName: "disclosure",
        abstract: "Ask whether a repository could be made public today, with its full history.",
        discussion: """
            With no flag, scans the tracked files at the configured level. --flip-readiness scans the tree and all of \
            history and exits 0 (flippable), 1 (not flippable) or 2 (could not tell: a source was absent and nothing was \
            found). --fleet surveys every repository under the given roots. Nothing here modifies a repository, and no \
            output quotes what it found.
            """)

    @Flag(name: .long, help: "Scan the tree and all of history; exit 0 flippable, 1 not, 2 could not tell.")
    var flipReadiness = false

    @Flag(name: .long, help: "Survey every repository under --root (default: the parent directory).")
    var fleet = false

    @Flag(name: .long, help: "Machine-readable output.")
    var json = false

    @Option(name: .long, help: "Write the fleet report (markdown) to this file.")
    var report: String?

    @Option(name: .long, parsing: .upToNextOption, help: "Directories of checkouts for --fleet.")
    var root: [String] = []

    @Option(name: .long, help: "Path to the configuration file.")
    var config: String = ".quality-gate.yml"

    func run() async throws {
        let configuration = try Configuration.load(from: config)
        let directory = FileManager.default.currentDirectoryPath
        if fleet { try runFleet(configuration: configuration, directory: directory); return }
        if flipReadiness { try runFlip(configuration: configuration, directory: directory); return }
        let result = try await DisclosureChecker().check(configuration: configuration)
        for d in result.diagnostics {
            let place = d.filePath.map { " \($0)" + (d.lineNumber.map { ":\($0)" } ?? "") } ?? ""
            print("\(d.severity.rawValue): \(d.ruleId ?? "disclosure")\(place) — \(d.message)")
        }
        if result.status == .failed { throw ExitCode(1) }
    }

    private func runFlip(configuration: Configuration, directory: String) throws {
        let repository = GitRepository(root: directory)
        let clock = ContinuousClock()
        let start = clock.now
        let analysis = FlipReadinessAnalyzer.analyze(
            repository: repository, configuration: configuration.disclosure, machine: LiveMachine())
        let elapsed = clock.now - start
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        if json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
            print(String(decoding: try encoder.encode(analysis.readiness), as: UTF8.self))
        } else {
            print(FlipReadinessAnalyzer.render(analysis, repository: repository.name, seconds: seconds))
        }
        let code = analysis.readiness.exitCode
        if code != 0 { throw ExitCode(code) }
    }

    private func runFleet(configuration: Configuration, directory: String) throws {
        var roots = root.isEmpty ? configuration.disclosure.fleetRoots : root
        if roots.isEmpty { roots = [URL(fileURLWithPath: directory).deletingLastPathComponent().path] }
        roots = roots.map { URL(fileURLWithPath: $0, relativeTo: URL(fileURLWithPath: directory)).standardizedFileURL.path }
        let repositories = FleetSurvey.repositories(under: roots)
        let clock = ContinuousClock()
        let start = clock.now
        let entries = FleetSurvey.survey(repositories: repositories, machine: LiveMachine()) { name in
            FileHandle.standardError.write(Data("surveying \(name)\n".utf8))
        }
        let elapsed = clock.now - start
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        let stamp = ISO8601DateFormatter().string(from: Date())
        if json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
            print(String(decoding: try encoder.encode(entries), as: UTF8.self))
        } else {
            print(FleetSurvey.render(entries, generated: stamp, seconds: seconds))
        }
        if let report {
            let text = FleetSurvey.render(entries, generated: stamp, seconds: seconds)
            let inside = repositories.first { report.hasPrefix($0 + "/") }
            guard inside == nil else {
                print("❌ Not written: \(report) is inside a surveyed repository, and a survey writes nothing there.")
                throw ExitCode(2)
            }
            do { try text.write(toFile: report, atomically: true, encoding: .utf8) } catch {
                Self.logger.error("report not written: \(error.localizedDescription, privacy: .public)")
                print("❌ Report not written: \(error.localizedDescription)")
                throw ExitCode(2)
            }
        }
    }
}
