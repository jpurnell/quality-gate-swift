import Foundation
import QualityGateCore
import QualityGateLogging
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// What running processes are doing, as far as a cleanup needs to know.
public struct UsageSnapshot: Sendable, Equatable {
    /// The working directory of every process that could be read.
    public let workingDirectories: [String]
    /// Every command line.
    public let commandLines: [String]

    /// Creates a snapshot.
    public init(workingDirectories: [String], commandLines: [String]) {
        self.workingDirectories = workingDirectories
        self.commandLines = commandLines
    }

    /// Whether a process works in `directory` or below it, or names something inside it.
    ///
    /// - Parameter directory: An absolute directory path, without a trailing slash.
    public func uses(_ directory: String) -> Bool {
        // The same directory has more than one name wherever a link is involved, and a missed
        // match here is a deletion under a running process.
        let real = Self.realPath(directory)
        let inside = real + "/"
        return workingDirectories.contains { cwd in
            let resolved = Self.realPath(cwd)
            return resolved == real || resolved.hasPrefix(inside)
        } || commandLines.contains { $0.contains(inside) || $0.contains(directory + "/") }
    }

    /// The path with every link resolved, or the path itself when it does not exist.
    private static func realPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}

/// Where a cleanup learns what is in use.
public protocol UsageProbe: Sendable {
    /// The current state, or `nil` when it cannot be determined. `nil` means keep everything.
    func snapshot() -> UsageSnapshot?
}

/// Asks the running system: `lsof` and `ps` on macOS, `/proc` on Linux.
public struct SystemUsageProbe: UsageProbe {
    private static let logger = Logger(subsystem: "com.quality-gate", category: "UsageProbe")

    /// Creates the probe.
    public init() {}

    /// Reads working directories and command lines.
    public func snapshot() -> UsageSnapshot? {
        #if os(Linux)
        return procSnapshot()
        #else
        do {
            // lsof exits 1 when some process could not be examined, with the rest listed.
            let directories = try ProcessRunner.run("/usr/sbin/lsof", arguments: ["-d", "cwd", "-Fn"], currentDirectory: "/", timeout: 60)
            let commands = try ProcessRunner.run("/bin/ps", arguments: ["-axww", "-o", "command="], currentDirectory: "/", timeout: 60)
            let paths = directories.stdout.split(whereSeparator: \.isNewline)
                .filter { $0.hasPrefix("n") }.map { String($0.dropFirst()) }
            guard !paths.isEmpty, commands.exitCode == 0 else { return nil }
            return UsageSnapshot(
                workingDirectories: paths,
                commandLines: commands.stdout.split(whereSeparator: \.isNewline).map(String.init))
        } catch {
            Self.logger.warning("Could not determine what is in use: \(error.localizedDescription, privacy: .public)")
            return nil
        }
        #endif
    }

    #if os(Linux)
    private func procSnapshot() -> UsageSnapshot? {
        let manager = FileManager.default
        var directories: [String] = []
        var commands: [String] = []
        do {
            for entry in try manager.contentsOfDirectory(atPath: "/proc") where Int(entry) != nil {
                // silent: another user's process cannot be read; it cannot be using our files to build
                if let cwd = try? manager.destinationOfSymbolicLink(atPath: "/proc/\(entry)/cwd") {
                    directories.append(cwd)
                }
                // silent: a process that exited between listing and reading is not in use
                if let raw = try? Data(contentsOf: URL(fileURLWithPath: "/proc/\(entry)/cmdline")) {
                    commands.append(String(decoding: raw.map { $0 == 0 ? 0x20 : $0 }, as: UTF8.self))
                }
            }
        } catch {
            Self.logger.warning("Could not read /proc: \(error.localizedDescription, privacy: .public)")
            return nil
        }
        return directories.isEmpty ? nil : UsageSnapshot(workingDirectories: directories, commandLines: commands)
    }
    #endif
}
