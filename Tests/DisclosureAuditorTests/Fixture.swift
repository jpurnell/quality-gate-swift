import Foundation
import ProcessKernel
@testable import DisclosureAuditor

/// A throwaway git repository for one test.
final class Fixture {
    let root: String
    private(set) var home: String

    init(name: String = "fixture") throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("disclosure-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: base.path, withIntermediateDirectories: true)
        home = base.appendingPathComponent("home").path
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        root = base.appendingPathComponent(name).path
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        try run(["init", "-q", "-b", "main"])
        try run(["config", "user.email", "tester@users.noreply.github.com"])
        try run(["config", "user.name", "Tester"])
        try run(["config", "commit.gpgsign", "false"])
        try run(["config", "core.hooksPath", "/dev/null"])
    }

    var parent: String { URL(fileURLWithPath: root).deletingLastPathComponent().path }

    deinit { try? FileManager.default.removeItem(atPath: parent) } // silent: a leftover temp directory is harmless

    @discardableResult
    func run(_ arguments: [String], email: String? = nil) throws -> String {
        var environment = ProcessInfo.processInfo.environment
        for key in environment.keys where key.hasPrefix("GIT_") { environment[key] = nil }
        if let email {
            environment["GIT_AUTHOR_EMAIL"] = email
            environment["GIT_COMMITTER_EMAIL"] = email
        }
        return try ProcessRunner.run("/usr/bin/git", arguments: ["-C", root] + arguments, environment: environment, timeout: 60).stdout
    }

    @discardableResult
    func runWithIndex(_ index: String, _ arguments: [String]) throws -> String {
        var environment = ProcessInfo.processInfo.environment
        for key in environment.keys where key.hasPrefix("GIT_") { environment[key] = nil }
        environment["GIT_INDEX_FILE"] = index
        return try ProcessRunner.run("/usr/bin/git", arguments: ["-C", root] + arguments, environment: environment, timeout: 60).stdout
    }

    func write(_ path: String, _ text: String) throws {
        let url = URL(fileURLWithPath: root).appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    func remove(_ path: String) throws { try run(["rm", "-q", "-r", "-f", path]) }

    @discardableResult
    func commit(_ message: String = "change", email: String? = nil) throws -> String {
        try run(["add", "-A"])
        try run(["commit", "-q", "-m", message, "--allow-empty"], email: email)
        return try run(["rev-parse", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A terms file outside the repository.
    func termsFile(_ terms: [String]) throws -> String {
        let path = parent + "/terms.txt"
        try terms.joined(separator: "\n").write(toFile: path, atomically: true, encoding: .utf8)
        return path
    }
}

/// A machine that says whatever a test tells it.
struct FakeMachine: MachineIdentity {
    var table: [DerivedSource: [String]] = [:]
    func values(for source: DerivedSource, repository: String) -> [String]? { table[source] }

    /// An owner called `testowner`, with a machine alias `build-box`, every source present.
    static let owner = FakeMachine(table: [
        .account: ["testowner", "/Users/testowner"], .hostnames: ["testbed" + ".local"], .sshHosts: ["build-box"],
        .interfaces: [], .gitIdentities: [],
    ])
    /// A machine that can consult nothing: what CI sees.
    static let blind = FakeMachine()
}
