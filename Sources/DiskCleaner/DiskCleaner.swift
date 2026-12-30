import Foundation
import QualityGateLogging
import QualityGateCore

/// What a cleanup run removed.
public struct CleanupSummary: Sendable, Equatable {
    /// Total bytes reclaimed across every artifact removed.
    public let totalBytesFreed: Int64
    /// Human-readable lines describing what was removed — or would be, when previewing.
    public let messages: [String]
    /// Non-fatal problems encountered (e.g. `git gc` failing).
    public let warnings: [String]
    /// Whether the run only previewed the work instead of performing it.
    public let wasDryRun: Bool

    /// Creates a summary.
    public init(totalBytesFreed: Int64, messages: [String], warnings: [String], wasDryRun: Bool) {
        self.totalBytesFreed = totalBytesFreed
        self.messages = messages
        self.warnings = warnings
        self.wasDryRun = wasDryRun
    }
}

/// Removes build artifacts and optionally compacts git history.
///
/// Removes `.build/` (SwiftPM artifacts) and any `.docc-build/` directories, and can run
/// `git gc` to compress history.
///
/// ## Deliberately not a `QualityChecker`
///
/// Checkers observe and report; this mutates the tree — and it deletes the very `.build/`
/// directory, index store included, that nine index-backed auditors read. While it wore
/// the checker protocol it once produced a fabricated 61-error run by wiping the tree its
/// peers depended on. Safety then rested on a hardcoded denylist that any future
/// destructive checker would have had to remember to join; keeping mutation off the
/// protocol makes the separation structural instead of remembered.
///
/// Reached via `quality-gate clean`.
///
/// ## Usage
///
/// ```swift
/// let summary = DiskCleaner().clean(dryRun: false, runGitGC: true)
/// print(summary.totalBytesFreed)
/// ```
public struct DiskCleaner: Sendable {
    private static let logger = Logger(subsystem: "com.quality-gate", category: "DiskCleaner")

    /// Creates a new DiskCleaner instance.
    public init() {}

    /// Whether an invocation asked for a preview rather than a deletion.
    ///
    /// `--dry-run` is declared on the *root* `quality-gate` command, and ArgumentParser
    /// resolves parent options before the subcommand's own — so a `--dry-run` flag
    /// declared on `clean` is silently shadowed and never set. That failure mode is
    /// catastrophic here: the user types the word "dry-run" and watches the build tree
    /// disappear. It happened once during development, costing a 20 GB rebuild.
    ///
    /// So the preview flag is spelled `--preview`, and `--dry-run` is honored by
    /// inspecting the raw arguments. Both spellings preview; neither deletes.
    ///
    /// - Parameters:
    ///   - previewFlag: The parsed `--preview` flag.
    ///   - arguments: The raw process arguments.
    /// - Returns: `true` when the run must not delete anything.
    public static func wantsPreview(previewFlag: Bool, arguments: [String]) -> Bool {
        previewFlag || arguments.contains("--dry-run")
    }

    /// Removes build artifacts under the current directory.
    ///
    /// - Parameters:
    ///   - dryRun: When `true`, reports what would be removed and deletes nothing.
    ///   - gcRequested: When `true`, also runs `git gc --aggressive --prune=now` in a git
    ///     repository. Never runs during a dry run — gc rewrites the object store, which
    ///     is precisely what a preview must not do.
    /// - Returns: A summary of what was, or would be, reclaimed.
    public func clean(dryRun: Bool = false, runGitGC gcRequested: Bool = false) -> CleanupSummary {
        clean(at: FileManager.default.currentDirectoryPath, dryRun: dryRun, runGitGC: gcRequested)
    }

    /// Removes build artifacts of the project at `root`.
    ///
    /// Files git tracks and the project's `clean.preserve` paths are left. A configuration
    /// that cannot be read removes nothing: it may be the thing that protects something.
    ///
    /// - Parameters:
    ///   - root: The project directory.
    ///   - dryRun: When `true`, reports what would be removed and deletes nothing.
    ///   - gcRequested: When `true`, also compacts git history, unless previewing.
    /// - Returns: A summary of what was, or would be, reclaimed.
    public func clean(at root: String, dryRun: Bool = false, runGitGC gcRequested: Bool = false) -> CleanupSummary {
        let fileManager = FileManager.default
        var messages: [String] = []
        var warnings: [String] = []
        var totalBytesFreed: Int64 = 0

        let preserve: [String]
        do {
            preserve = try Configuration.load(from: (root as NSString).appendingPathComponent(".quality-gate.yml")).clean.preserve
        } catch {
            Self.logger.warning("Unreadable configuration: \(error.localizedDescription, privacy: .public)")
            return CleanupSummary(
                totalBytesFreed: 0, messages: ["Nothing was removed"],
                warnings: ["Could not read .quality-gate.yml: \(error.localizedDescription)"], wasDryRun: dryRun)
        }

        let buildPath = (root as NSString).appendingPathComponent(".build")
        let targets = [buildPath] + findDirectories(named: ".docc-build", in: root)
        for target in targets where fileManager.fileExists(atPath: target) { // SAFETY: path derived from the project root
            let name = target.replacingOccurrences(of: root + "/", with: "")
            guard let freed = reclaim(
                target, named: name, root: root, preserve: preserve, dryRun: dryRun,
                messages: &messages, warnings: &warnings)
            else { continue }
            totalBytesFreed += freed
            messages.append("\(dryRun ? "Would remove" : "Removed") \(name)/ (\(formatBytes(freed)))")
        }

        // Run git gc only when asked, and never while previewing.
        let gitPath = (root as NSString).appendingPathComponent(".git")
        if gcRequested, !dryRun, fileManager.fileExists(atPath: gitPath) { // SAFETY: checks .git in the project directory
            totalBytesFreed += collectGarbage(in: root, gitPath: gitPath, messages: &messages, warnings: &warnings)
        }

        if totalBytesFreed > 0 {
            messages.insert(
                "Total disk space \(dryRun ? "recoverable" : "freed"): \(formatBytes(totalBytesFreed))",
                at: 0)
        } else {
            messages.append("No build artifacts to clean")
        }

        return CleanupSummary(
            totalBytesFreed: totalBytesFreed,
            messages: messages,
            warnings: warnings,
            wasDryRun: dryRun)
    }

    // MARK: - Private Implementation

    /// Removes one build directory, or measures what removing it would free.
    ///
    /// - Returns: The bytes freed (or recoverable), or `nil` when the directory is kept.
    private func reclaim(
        _ target: String, named name: String, root: String, preserve: [String], dryRun: Bool,
        messages: inout [String], warnings: inout [String]
    ) -> Int64? {
        let before = directorySize(at: target)
        guard !dryRun else {
            if Remover().holdsTrackedFiles(target) {
                messages.append("Would keep \(name)/: git tracks files in it")
                return nil
            }
            let spared = preserve.map { (root as NSString).appendingPathComponent($0) }
                .filter { $0 == target || $0.hasPrefix(target + "/") }
            return spared.reduce(before) { $0 - directorySize(at: $1) }
        }
        switch Remover().remove(target, project: root, preserve: preserve) {
        case .removed:
            return before - directorySize(at: target)
        case .kept(let reason):
            messages.append("Kept \(name)/ (\(reason.rawValue))")
            return nil
        case .failed(let why):
            warnings.append("Could not remove \(name)/: \(why)")
            return before - directorySize(at: target)
        }
    }

    /// Runs `git gc` and reports what it freed; zero when it freed nothing or failed.
    private func collectGarbage(
        in root: String, gitPath: String, messages: inout [String], warnings: inout [String]
    ) -> Int64 {
        let gitSizeBefore = directorySize(at: gitPath)

        let gcResult = runGitGC(in: root)
        if gcResult.success {
            let freed = gitSizeBefore - directorySize(at: gitPath)
            if freed > 0 {
                messages.append("Git gc freed \(formatBytes(freed))")
                return freed
            }
        } else if let error = gcResult.error {
            warnings.append("Git gc failed: \(error)")
        }
        return 0
    }

    private func findDirectories(named name: String, in path: String) -> [String] {
        var results: [String] = []

        let walker = FileTreeWalker(root: path, options: [.skipsHiddenFiles]) // SAFETY: scans project tree for .docc-build dirs
        while let entry = walker.next() {
            if entry.name == name, entry.isDirectory {
                results.append(entry.path)
                walker.skipDescendants()
            }
        }

        return results
    }

    private func directorySize(at path: String) -> Int64 {
        var size: Int64 = 0

        for entry in FileTreeWalker(root: path) {
            let url = entry.url
            do {
                if let fileSize = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                    size += Int64(fileSize)
                }
            } catch {
                Self.logger.warning("Could not read file size for \(url.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }

        return size
    }

    private func runGitGC(in root: String) -> (success: Bool, error: String?) {
        // SAFETY: runs git gc to reclaim disk space
        do {
            let result = try Git().run(["gc", "--aggressive", "--prune=now"], in: root, timeout: 600)

            if result.exitCode == 0 {
                return (true, nil)
            } else {
                let errorString = result.stderr.isEmpty ? "Unknown error" : result.stderr
                return (false, errorString.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        } catch {
            Self.logger.warning("Git gc failed: \(error.localizedDescription, privacy: .public)")
            return (false, error.localizedDescription)
        }
    }

    private func formatBytes(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }
}
