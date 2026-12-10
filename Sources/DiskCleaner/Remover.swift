import Foundation
import QualityGateCore
import QualityGateLogging

/// The only code in a cleanup that deletes. It looks again before it does.
public struct Remover: Sendable {
    private static let logger = Logger(subsystem: "com.quality-gate", category: "Remover")

    /// What happened to one directory.
    public enum Outcome: Sendable, Equatable {
        /// Gone, apart from anything preserved.
        case removed
        /// Left alone.
        case kept(KeepReason)
        /// Removal was tried and something remains.
        case failed(String)
    }

    private let git: Git

    /// Creates a remover.
    ///
    /// - Parameter environment: The environment git is run in, less its repository variables.
    public init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        git = Git(environment: environment)
    }

    /// Removes a build directory, unless git tracks something in it.
    ///
    /// - Parameters:
    ///   - directory: The directory to remove.
    ///   - project: The project it belongs to; `preserve` paths are relative to this.
    ///   - preserve: Relative paths that survive.
    public func remove(_ directory: String, project: String, preserve: [String]) -> Outcome {
        let preserved = preserve.map { URL(fileURLWithPath: project).appendingPathComponent($0).standardized.path }
        let target = URL(fileURLWithPath: directory).standardized.path
        if preserved.contains(where: { target == $0 || target.hasPrefix($0 + "/") }) {
            return .kept(.preserved)
        }
        if holdsTrackedFiles(target) { return .kept(.trackedFiles) }
        do {
            try delete(target, sparing: preserved.filter { $0.hasPrefix(target + "/") })
            return .removed
        } catch {
            Self.logger.warning("Could not remove \(target, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return .failed(error.localizedDescription)
        }
    }

    /// Whether git tracks anything at or below `directory`.
    ///
    /// A directory outside any repository tracks nothing. If git cannot answer, the answer is
    /// taken to be yes.
    public func holdsTrackedFiles(_ directory: String) -> Bool {
        do {
            let result = try git.run(["ls-files", "--", "."], in: directory, timeout: 120)
            if result.exitCode == 0 { return !result.stdout.isEmpty }
            return !result.stderr.contains("not a git repository")
        } catch {
            Self.logger.warning("Could not ask git about \(directory, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return true
        }
    }

    /// Removes `path`, stepping into any directory that holds something to spare.
    ///
    // Recursion terminates: each call descends one level of a finite tree.
    private func delete(_ path: String, sparing: [String]) throws {
        let manager = FileManager.default
        guard !sparing.isEmpty else {
            try manager.removeItem(atPath: path) // SAFETY: build output the caller identified, nothing tracked or preserved
            return
        }
        for name in try manager.contentsOfDirectory(atPath: path) { // SAFETY: enumerates the same build directory
            let child = path + "/" + name
            if sparing.contains(child) { continue }
            try delete(child, sparing: sparing.filter { $0.hasPrefix(child + "/") })
        }
    }
}
