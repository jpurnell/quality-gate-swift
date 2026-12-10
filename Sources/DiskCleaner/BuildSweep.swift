import Foundation
import QualityGateCore
import QualityGateLogging

/// Whether a command that previews by default has been told to delete.
public enum CleanupFlags {
    /// `--apply` was given, and neither `--dry-run` nor `--preview` appears anywhere.
    ///
    /// The raw arguments are read because a parent command's flag of the same name binds
    /// first and never reaches the subcommand.
    public static func shouldApply(apply: Bool, arguments: [String]) -> Bool {
        apply && !arguments.contains("--dry-run") && !arguments.contains("--preview")
    }
}

/// Finds build output under some roots and removes what nobody has used lately.
///
/// ```swift
/// func reclaim(under root: String, now: Date) -> [CleanupItem] {
///     BuildSweep(options: .init(roots: [root]), now: now).plan()
/// }
/// ```
public struct BuildSweep: Sendable {
    private static let logger = Logger(subsystem: "com.quality-gate", category: "BuildSweep")

    /// Directories that are never entered while looking for source changes or for more output.
    private static let outputNames: Set<String> = [".build", "node_modules", ".docc-build"]
    private static let skippedNames = outputNames.union([".git", "DerivedData", ".quality-gate"])

    /// What to sweep, and how hard.
    public struct Options: Sendable, Equatable {
        /// Directories to search.
        public var roots: [String]
        /// Output of a project unchanged for this long is removed.
        public var idleDays: Double
        /// When set, the oldest output is also removed while the total exceeds this.
        public var ceilingBytes: Int64?
        /// A directory whose children are each build output, such as Xcode's DerivedData.
        public var derivedData: String?

        /// Creates sweep options.
        public init(roots: [String], idleDays: Double = 3, ceilingBytes: Int64? = nil, derivedData: String? = nil) {
            self.roots = roots
            self.idleDays = idleDays
            self.ceilingBytes = ceilingBytes
            self.derivedData = derivedData
        }
    }

    /// One planned item and what happened to it.
    public struct Result: Sendable, Equatable {
        /// The item that was planned for removal.
        public let item: CleanupItem
        /// What the remover did.
        public let outcome: Remover.Outcome
    }

    private struct Candidate {
        let path: String
        let project: String
        let bytes: Int64
        let newest: Date
    }

    private let options: Options
    private let probe: any UsageProbe
    private let now: Date

    /// Creates a sweep. The time is passed in, so a plan is a function of its inputs.
    public init(options: Options, probe: any UsageProbe = SystemUsageProbe(), now: Date) {
        self.options = options
        self.probe = probe
        self.now = now
    }

    /// Every piece of build output found, with what would be done to it. Deletes nothing.
    public func plan() -> [CleanupItem] {
        let candidates = discover().sorted { ($0.newest, $0.path) < ($1.newest, $1.path) }
        let snapshot = probe.snapshot()
        var remaining = candidates.reduce(Int64(0)) { $0 + $1.bytes }
        return candidates.map { candidate in
            let decision = decide(candidate, snapshot: snapshot, remaining: remaining)
            if case .remove = decision { remaining -= candidate.bytes }
            return CleanupItem(kind: .buildOutput, path: candidate.path, bytes: candidate.bytes, decision: decision)
        }
    }

    /// Removes what `items` marked for removal, checking use again before each one.
    public func apply(_ items: [CleanupItem]) -> [Result] {
        let remover = Remover()
        return items.compactMap { item in
            guard case .remove = item.decision else { return nil }
            let project = (item.path as NSString).deletingLastPathComponent
            guard let snapshot = probe.snapshot() else { return Result(item: item, outcome: .kept(.probeFailed)) }
            if snapshot.uses(inUseScope(item.path, project: project)) {
                return Result(item: item, outcome: .kept(.inUse))
            }
            guard let config = cleanConfig(of: project) else {
                return Result(item: item, outcome: .kept(.unreadableConfig))
            }
            return Result(item: item, outcome: remover.remove(item.path, project: project, preserve: config.preserve))
        }
    }

    // MARK: - Planning

    private func decide(_ candidate: Candidate, snapshot: UsageSnapshot?, remaining: Int64) -> Decision {
        let age = now.timeIntervalSince(candidate.newest)
        let reason: RemovalReason
        if age >= options.idleDays * 86_400 {
            reason = .idle
        } else if let ceiling = options.ceilingBytes, remaining > ceiling, age >= 3_600 {
            reason = .overCeiling
        } else {
            return .keep(.recent)
        }
        guard let config = cleanConfig(of: candidate.project) else { return .keep(.unreadableConfig) }
        if config.keepBuild { return .keep(.configuredKeep) }
        guard let snapshot else { return .keep(.probeFailed) }
        if snapshot.uses(inUseScope(candidate.path, project: candidate.project)) { return .keep(.inUse) }
        if Remover().holdsTrackedFiles(candidate.path) { return .keep(.trackedFiles) }
        return .remove(reason)
    }

    /// For derived data the item itself is what a process would be using; elsewhere, its project.
    private func inUseScope(_ path: String, project: String) -> String {
        guard let derived = options.derivedData, project == resolved(derived) else { return project }
        return path
    }

    private func cleanConfig(of project: String) -> CleanConfig? {
        do {
            return try Configuration.load(from: project + "/.quality-gate.yml").clean
        } catch {
            Self.logger.warning("Unreadable configuration in \(project, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    // MARK: - Discovery

    private func discover() -> [Candidate] {
        var seen: Set<String> = []
        var found: [Candidate] = []
        for root in options.roots.map(resolved) {
            QuickWalk.walk(root) { name, path, isDirectory in
                guard isDirectory else { return false }
                guard Self.skippedNames.contains(name) else { return true }
                let project = (path as NSString).deletingLastPathComponent
                guard isOutput(name, at: path, project: project), seen.insert(path).inserted else { return false }
                let output = measure(path)
                found.append(Candidate(
                    path: path, project: project, bytes: output.bytes,
                    newest: max(output.newest, newestSource(in: project))))
                return false
            }
        }
        if let derived = options.derivedData.map(resolved) {
            for entry in FileTreeWalker(root: derived) where entry.level == 1 && entry.isDirectory {
                guard seen.insert(entry.path).inserted else { continue }
                let output = measure(entry.path)
                found.append(Candidate(path: entry.path, project: derived, bytes: output.bytes, newest: output.newest))
            }
        }
        return found
    }

    private func resolved(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }

    private func isOutput(_ name: String, at path: String, project: String) -> Bool {
        let manager = FileManager.default
        switch name {
        case ".build":
            return manager.fileExists(atPath: project + "/Package.swift") // SAFETY: read-only marker probe
                || manager.fileExists(atPath: path + "/CACHEDIR.TAG") // SAFETY: read-only marker probe
        case "node_modules":
            return manager.fileExists(atPath: project + "/package.json") // SAFETY: read-only marker probe
        case ".docc-build":
            return true
        default:
            return false
        }
    }

    /// Size of everything below `path`, and when it was last used. The gate's own entries are
    /// sized but do not date it, and nor does `path` itself once one of them has touched it.
    private func measure(_ path: String) -> (bytes: Int64, newest: Date) {
        var bytes: Int64 = 0
        var newest = Date.distantPast
        var sawBookkeeping = false
        let prefix = path.count + 1
        QuickWalk.walk(path) { name, child, _ in
            guard let facts = FileFacts(path: child) else { return true }
            bytes += facts.bytes
            let top = String(child.dropFirst(prefix).prefix { $0 != "/" })
            if GateArtifacts.isGateWritten(top) || name == ".DS_Store" {
                sawBookkeeping = true
            } else {
                newest = max(newest, facts.modified)
            }
            return true
        }
        if !sawBookkeeping, let own = FileFacts(path: path) { newest = max(newest, own.modified) }
        return (bytes, newest)
    }

    private func newestSource(in project: String) -> Date {
        var newest = Date.distantPast
        QuickWalk.walk(project) { name, path, isDirectory in
            if isDirectory { return !Self.skippedNames.contains(name) }
            if name != ".DS_Store", let facts = FileFacts(path: path) { newest = max(newest, facts.modified) }
            return false
        }
        return newest
    }
}
