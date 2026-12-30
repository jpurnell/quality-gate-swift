import ArgumentParser
import Foundation
import SwiftDeterminism
import ProcessKernel
import QualityGateLogging
import QualityGateCore
import CorpusKit
import IJSAggregator
import IJSDashboardCore
import IJSDashboardCLI

struct Dashboard: AsyncParsableCommand {
    private static let logger = Logger(subsystem: "com.quality-gate", category: "Dashboard")

    static let configuration = CommandConfiguration(
        commandName: "dashboard",
        abstract: "View quality gate trends and project health."
    )

    @Option(name: .long, help: "Path to the IJS corpus directory (overrides .quality-gate.yml)")
    var corpusPath: String?

    @Option(name: .long, help: "Show detail for a specific project")
    var project: String?

    @Option(name: .long, help: "Output format (terminal, json)")
    var outputFormat: String = "terminal"

    @Flag(name: .long, help: "Show one-shot portfolio summary (non-interactive)")
    var summary: Bool = false

    @Flag(name: .long, help: "Export HTML report to pulse directory")
    var exportHtml: Bool = false

    @Option(name: .long, help: "Output path for HTML report (default: pulse directory)")
    var output: String?

    @Option(name: .long, help: "ISO week label to display (e.g. 2026-W20). Defaults to latest.")
    var week: String?

    @Option(name: .shortAndLong, help: "Path to configuration file")
    var config: String = ".quality-gate.yml"

    private func syncCorpusFromRemote(at corpusPath: String) {
        let gitDir = "\(corpusPath)/.git"
        guard FileManager.default.fileExists(atPath: gitDir) else { return } // SAFETY: read-only existence check on configured path

        // `ProcessKernel.ProcessRunner`, qualified: CorpusKit 1.16.0 added a public type of the

        // same name, and this file sees both. The ambiguity was invisible while `IJSSensor`

        // re-exported CorpusKit — the compiler silently picked one. Naming the module is the

        // fix; the import is explicit now, so the conflict is too.

        func git(_ arguments: [String]) throws -> ProcessKernel.ProcessRunner.Output {
            try ProcessKernel.ProcessRunner.run(
                "/usr/bin/git", // SAFETY: hardcoded system path
                arguments: arguments,
                currentDirectory: corpusPath
            )
        }

        do {
            let fm = FileManager.default
            let rebaseMerge = "\(gitDir)/rebase-merge"
            let rebaseApply = "\(gitDir)/rebase-apply"
            // SAFETY: paths derived from configured corpus gitDir — no user-controlled traversal
            if fm.fileExists(atPath: rebaseMerge) || fm.fileExists(atPath: rebaseApply) {
                print("[dashboard] Recovering from interrupted rebase…")
                _ = try git(["rebase", "--abort"])
            }

            let status = try git(["status", "--porcelain"])
            if !status.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                _ = try git(["add", "-A"])
                let dateStr = ISO8601DateFormatter().string(from: Date())
                _ = try git(["commit", "-m", "telemetry: auto-commit \(dateStr)"])
            }

            let pull = try git(["pull", "--rebase", "--quiet"])
            if pull.exitCode != 0 {
                // Rebase conflict — abort and retry with merge, accepting remote for telemetry data
                _ = try git(["rebase", "--abort"])
                print("[dashboard] Rebase conflict detected — retrying with merge strategy")
                let mergePull = try git(["pull", "--no-rebase", "--strategy-option", "theirs", "--quiet"])
                if mergePull.exitCode != 0 {
                    print("[dashboard] Warning: corpus pull failed (exit \(mergePull.exitCode)) — using local data")
                    return
                }
            }

            let push = try git(["push", "--quiet"])
            if push.exitCode != 0 {
                print("[dashboard] Warning: corpus push failed (exit \(push.exitCode)) — local commit preserved")
            }
        } catch {
            Self.logger.warning("Corpus sync failed: \(error.localizedDescription, privacy: .public)")
            print("[dashboard] Warning: corpus sync failed (\(error.localizedDescription)) — using local data")
        }
    }

    private func isoWeekLabel(for date: Date) -> String {
        // This function's twin in PulseRefiner pinned UTC and this one did not, so the two
        // could label the same instant differently — the defect that motivated iso8601UTC.
        let calendar = Calendar.iso8601UTC
        let year = calendar.component(.yearForWeekOfYear, from: date)
        let week = calendar.component(.weekOfYear, from: date)
        let yearStr = "\(year)".padding(toLength: 4, withPad: "0", startingAt: 0)
        let weekStr = "\(week)".count < 2 ? "0\(week)" : "\(week)"
        return "\(yearStr)-W\(weekStr)"
    }

    /// The corpus manifest, or an empty one (logged) when it cannot be read.
    private static func loadManifest(from reader: CorpusReader) -> CorpusManifest {
        do {
            return try reader.loadManifest()
        } catch {
            Self.logger.warning("Failed to load corpus manifest: \(error.localizedDescription, privacy: .public)")
            return CorpusManifest()
        }
    }

    /// Prints one project's detail (or its JSON) for `--project`.
    private func printProjectDetail(
        _ projectID: String, allRuns: [String: [TimestampedRun]], manifest: CorpusManifest
    ) throws {
        let runs = allRuns[projectID] ?? []
        guard !runs.isEmpty else {
            print("[dashboard] No data found for project: \(projectID)")
            throw ExitCode(1)
        }
        let lifecycle = manifest.lifecycle(for: projectID)
        let projectSummary = ProjectSummary.compute(projectID: projectID, from: runs, lifecycle: lifecycle)
        let trends = TrendComputer.dailyPassRate(from: runs)

        if outputFormat == "json" {
            let portfolio = PortfolioSummary.compute(from: [projectSummary])
            print(DashboardRenderer.renderJSON(portfolio: portfolio, projects: [projectSummary]))
        } else {
            print(DashboardRenderer.renderProjectDetail(projectSummary, trends: trends))
        }
    }

    /// Where the HTML report goes when `--output` is not given: the pulse's own directory in
    /// the corpus, created if needed.
    private func defaultReportPath(pulse: InstitutionalPulse?, corpusPath effectiveCorpusPath: String) throws -> String {
        let pulseLabel = pulse?.label ?? pulse?.weekLabel ?? isoWeekLabel(for: Date())
        let pulseDir = "\(effectiveCorpusPath)/pulse/\(pulseLabel)"
        // The label can come from a pulse file in the corpus, not only from the date, so
        // a label of `../x` would write outside `pulse/`. Refused rather than trusted.
        guard RunEnvironment.path(
            URL(fileURLWithPath: pulseDir), isInside: URL(fileURLWithPath: "\(effectiveCorpusPath)/pulse")
        ), !pulseLabel.contains("/") else {
            throw ValidationError("Pulse label '\(pulseLabel)' is not a single directory name.")
        }
        let fm = FileManager.default
        if !fm.fileExists(atPath: pulseDir) { // SAFETY: pulseDir constructed from config corpus path + date-derived label
            try fm.createDirectory(atPath: pulseDir, withIntermediateDirectories: true) // SAFETY: creates subdirectory within configured corpus
        }
        return "\(pulseDir)/REPORT_\(pulseLabel).html" // SAFETY: child of configured corpus path
    }

    /// The configuration at `--config`, or the defaults (logged) when it cannot be read.
    private func loadConfiguration() -> Configuration {
        do {
            return try Configuration.load(from: config)
        } catch {
            Self.logger.warning("Failed to load configuration from \(config, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return Configuration()
        }
    }

    func run() async throws {
        let configuration = loadConfiguration()

        let effectiveCorpusPath = try ConfiguredCorpus.path(
            flag: corpusPath, configuration: configuration, tag: "dashboard")
        guard let effectiveCorpusPath else {
            print("[dashboard] Error: No corpus path configured.")
            print("[dashboard] Set consistency.corpusPath in .quality-gate.yml or use --corpus-path.")
            throw ExitCode(1)
        }

        syncCorpusFromRemote(at: effectiveCorpusPath)

        let reader = CorpusReader(corpusPath: effectiveCorpusPath)
        // Each project's history without its findings, and the findings for its present state
        // only. `loadAll()` held every run of every project, diagnostics included — 3 GB of
        // corpus to print a table of pass rates.
        var histories = CorpusHistories()
        do {
            try histories.refresh(from: reader)
        } catch {
            print("[dashboard] Error: Failed to read corpus: \(error.localizedDescription)")
            throw ExitCode(1)
        }

        let allRuns = histories.runs

        let manifest = Self.loadManifest(from: reader)

        if let projectID = project {
            try printProjectDetail(projectID, allRuns: allRuns, manifest: manifest)
            return
        }

        let projects = allRuns.map { (projectID, runs) in
            let lifecycle = manifest.lifecycle(for: projectID)
            return ProjectSummary.compute(projectID: projectID, from: runs, lifecycle: lifecycle)
        }.sorted { $0.projectID < $1.projectID }

        let portfolio = PortfolioSummary.compute(from: projects)

        let pulse: InstitutionalPulse?
        if let week {
            pulse = reader.loadPulse(label: week)
        } else {
            pulse = reader.loadLatestPulse()
        }
        let sunsetIDs = projects.filter { $0.lifecycle == .sunset }.map(\.projectID)

        if exportHtml {
            let html = HTMLReportRenderer.render(portfolio: portfolio, projects: projects, pulse: pulse, sunsetProjectIDs: sunsetIDs)
            let outputPath = try output ?? defaultReportPath(pulse: pulse, corpusPath: effectiveCorpusPath)
            try Data(html.utf8).write(to: URL(fileURLWithPath: outputPath)) // SAFETY: writes to configured corpus or user-specified path
            print("[dashboard] HTML report written to \(outputPath)")
            return
        }

        if outputFormat == "json" {
            print(DashboardRenderer.renderJSON(portfolio: portfolio, projects: projects))
        } else if summary {
            print(DashboardRenderer.renderPortfolio(portfolio, projects: projects, pulse: pulse))
        } else {
            // The `--native` flag lived here and called IJSDashboardUI.launch.
            // That single optional call was the only thing linking SwiftUI into
            // this binary, and with it three private BusinessMath packages and a
            // hard requirement on Xcode. The native window now ships as its own
            // executable in the dashboard-package package; the terminal,
            // JSON, and HTML renderers below are what CI and the pulse use.
            DashboardApp.run(portfolio: portfolio, projects: projects, allRuns: allRuns, histories: histories, corpusReader: reader, pulse: pulse, manifest: manifest, corpusPath: effectiveCorpusPath, initialWeek: week)
        }
    }
}
