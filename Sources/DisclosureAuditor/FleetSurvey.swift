import Foundation
import QualityGateCore
import QualityGateLogging

/// A read-only survey of every repository in a set of directories: the dry run.
public enum FleetSurvey {

    private static let logger = Logger(subsystem: "com.quality-gate", category: "DisclosureFleet")

    /// The repositories under `roots`: each immediate child with a `.git` directory.
    public static func repositories(under roots: [String]) -> [String] {
        var found: [String] = []
        for root in roots {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? [] // silent: an unlistable root contributes no repositories, and the report states the roots it was given
            for name in names.sorted() {
                var isDirectory: ObjCBool = false
                let git = root + "/" + name + "/.git"
                if FileManager.default.fileExists(atPath: git, isDirectory: &isDirectory), isDirectory.boolValue {
                    found.append(root + "/" + name)
                }
            }
        }
        return found
    }

    /// The tier for an analysis.
    ///
    /// **B** is "an ordinary commit fixes it", which is true only when every commit carrying a finding is one no remote
    /// has seen (it can still be rewritten in place) or when history carries nothing and only the tree does. A repository
    /// with no remote has no knowable "unpushed", so its history is treated as published.
    public static func tier(for analysis: FlipReadinessAnalyzer.Analysis) -> FixTier {
        if analysis.unassessable != nil { return .unassessed }
        let r = analysis.readiness
        if r.tree.isEmpty && r.history.isEmpty { return r.verdict == .flippable ? .flippable : .unassessed }
        guard let history = analysis.history else { return .unassessed }
        let carrying = history.commitsByClass.values.flatMap { $0 }
        if carrying.isEmpty { return .treeEdit }
        guard let unpushed = analysis.unpushed else { return .historyRewrite }
        return carrying.allSatisfy(unpushed.contains) ? .treeEdit : .historyRewrite
    }

    /// Surveys the repositories. Sequential, and nothing is written.
    public static func survey(
        repositories: [String], machine: any MachineIdentity,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        progress: ((String) -> Void)? = nil
    ) -> [FleetEntry] {
        let names = repositories.map { URL(fileURLWithPath: $0).lastPathComponent }
        let manifests: [String: String] = Dictionary(uniqueKeysWithValues: repositories.map { path in
            (URL(fileURLWithPath: path).lastPathComponent,
             (try? String(contentsOfFile: path + "/Package.swift", encoding: .utf8)) ?? "") // silent: no Package.swift means it names no dependency
        })
        func dependents(of name: String) -> Int {
            names.filter { other in
                other != name && (manifests[other].map { $0.contains("/\(name).git") || $0.contains("/\(name)\"") || $0.contains("../\(name)\"") } ?? false)
            }.count
        }
        var entries: [FleetEntry] = []
        for path in repositories {
            let repository = GitRepository(root: path)
            progress?(repository.name)
            let configuration: DisclosureConfig
            do {
                let file = path + "/.quality-gate.yml"
                configuration = FileManager.default.fileExists(atPath: file) ? try Configuration.load(from: file).disclosure : .default
            } catch {
                Self.logger.error("configuration of \(repository.name, privacy: .public) could not be loaded: \(error.localizedDescription, privacy: .public)")
                entries.append(FleetEntry(
                    repository: repository.name, enforcement: "unreadable", tier: .unassessed,
                    reason: "its .quality-gate.yml could not be loaded", tree: ClassCounts(), history: ClassCounts(),
                    firstIntroduced: [:], dependents: dependents(of: repository.name)))
                continue
            }
            let analysis = FlipReadinessAnalyzer.analyze(
                repository: repository, configuration: configuration, machine: machine, environment: environment)
            let tier = tier(for: analysis)
            var reason = analysis.unassessable
            if tier == .unassessed, reason == nil {
                reason = analysis.readiness.sourcesAbsent.sorted(by: { $0.key < $1.key }).map { "\($0.key): \($0.value)" }.joined(separator: "; ")
            }
            entries.append(FleetEntry(
                repository: repository.name, enforcement: configuration.enforcement.rawValue, tier: tier, reason: reason,
                tree: analysis.readiness.tree, history: analysis.readiness.history,
                firstIntroduced: analysis.readiness.firstIntroduced, dependents: dependents(of: repository.name)))
        }
        let order: [FixTier: Int] = [.historyRewrite: 0, .treeEdit: 1, .unassessed: 2, .flippable: 3]
        return entries.sorted {
            let (a, b) = (order[$0.tier] ?? 9, order[$1.tier] ?? 9)
            if a != b { return a < b }
            if $0.dependents != $1.dependents { return $0.dependents > $1.dependents }
            return $0.repository < $1.repository
        }
    }

    /// The markdown report. Class, count, first-introducing commit; never a match.
    public static func render(_ entries: [FleetEntry], generated: String, seconds: Double) -> String {
        var out = ["# Disclosure fleet survey — \(generated)", ""]
        out.append("\(entries.count) repositories, \(seconds.formatted(.number.precision(.fractionLength(0)))) s, nothing modified.")
        let byTier = Dictionary(grouping: entries, by: \.tier)
        out.append("Tiers — A (history rewrite): \(byTier[.historyRewrite]?.count ?? 0), B (tree edit): \(byTier[.treeEdit]?.count ?? 0), "
                   + "C (flippable): \(byTier[.flippable]?.count ?? 0), X (cannot assess): \(byTier[.unassessed]?.count ?? 0).")
        out += ["", "| Repository | Tier | Enforcement | Tree | History (commits) | Dependents |", "|---|---|---|---|---|---|"]
        func cell(_ c: ClassCounts) -> String {
            c.isEmpty ? "—" : DisclosureClass.allCases.filter { c[$0] > 0 }.map { "\($0.rawValue) \(c[$0])" }.joined(separator: ", ")
        }
        for e in entries {
            out.append("| \(e.repository) | \(e.tier.rawValue) | \(e.enforcement) | \(cell(e.tree)) | \(cell(e.history)) | \(e.dependents) |")
        }
        let unassessed = entries.filter { $0.tier == .unassessed }
        if !unassessed.isEmpty {
            out += ["", "## Not assessed (never counted as clean)", ""]
            for e in unassessed { out.append("- \(e.repository): \(e.reason ?? "unknown")") }
        }
        let introduced = entries.filter { !$0.firstIntroduced.isEmpty }
        if !introduced.isEmpty {
            out += ["", "## First commit introducing each class", ""]
            for e in introduced {
                out.append("- \(e.repository): " + e.firstIntroduced.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", "))
            }
        }
        return out.joined(separator: "\n") + "\n"
    }
}
