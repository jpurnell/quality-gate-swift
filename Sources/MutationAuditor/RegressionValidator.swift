import Foundation
import QualityGateCore

/// Phase 1a: does a fix commit's test fail against the source it fixed?
///
/// For each `fix:` commit, the tests it added or changed are placed on its **parent's** source in a scratch clone and
/// only their suites are run. They must fail there; if they pass, the "regression test" does not reproduce the bug it
/// claims to guard. One build and a few suites per commit, and no equivalent-mutant question: the fix changed
/// behaviour by definition (proposal §8a).
public struct RegressionValidator: Sendable {
    /// The verdict on one commit.
    public enum Verdict: String, Sendable, Codable {
        /// The tests fail on the parent's source, as a regression test should.
        case reproduced
        /// The tests pass on the parent's source: they do not show the bug.
        case notReproduced = "not-reproduced"
        /// No changed test file compiles against the parent's source (it uses API the fix added).
        case unbuildable
        /// The commit changes no test.
        case noTest = "no-test"
        /// The tests compiled but no test ran under the filter, so nothing was learned.
        case noSuite = "no-suite"
        /// The parent could not be prepared or built at all.
        case notAnalyzed = "not-analyzed"
    }

    /// One test file's outcome within a commit.
    public struct FileOutcome: Sendable, Codable, Equatable {
        /// The test file.
        public let path: String
        /// Its verdict.
        public let verdict: Verdict
        /// The suites the filter named.
        public let suites: [String]
    }

    /// One commit's result.
    public struct CommitResult: Sendable, Codable, Equatable {
        /// The commit.
        public let sha: String
        /// Its subject line.
        public let subject: String
        /// The overall verdict.
        public let verdict: Verdict
        /// Per test file.
        public let files: [FileOutcome]
        /// Why, for `notAnalyzed`, `unbuildable` and `noSuite`.
        public let detail: String?
        /// Seconds spent.
        public let seconds: Double
    }

    let root: String
    let shell: any MutationShell
    let swift: String
    let clock: @Sendable () -> Double

    /// Creates a validator for the repository at `root`.
    public init(root: String, shell: any MutationShell = LiveShell(), swift: String = SwiftExecutable.path(),
                clock: @escaping @Sendable () -> Double = { ProcessInfo.processInfo.systemUptime }) {
        self.root = root
        self.shell = shell
        self.swift = swift
        self.clock = clock
    }

    /// Whether a subject line is a conventional fix: `fix:`, `fix(scope):`, `fix!:`.
    public static func isFix(_ subject: String) -> Bool {
        subject.contains(/^fix(\([^)]*\))?!?:/)
    }

    /// The `fix:` commits in `range` (`A..B`, or one commit), oldest first.
    public func fixCommits(in range: String) -> [(sha: String, subject: String)] {
        let arguments = range.contains("..") ? [range] : ["-1", range]
        let log = shell.run("/usr/bin/git", ["log", "--reverse", "--format=%H%x1f%s"] + arguments, in: root, timeout: 120)
        guard log.exitCode == 0 else { return [] }
        return ContainedPath.lines(log.log).compactMap { line in
            let parts = line.split(separator: "\u{1F}", maxSplits: 1).map(String.init)
            guard parts.count == 2, parts[0].count == 40, Self.isFix(parts[1]) else { return nil }
            return (parts[0], parts[1])
        }
    }

    /// Suites a test file declares: types whose name contains `Test`, or, in a file with no type at all, its free
    /// `@Test` functions by name.
    public static func suites(in source: String) -> [String] {
        var names: Set<String> = []
        // A type keyword anywhere on a line: attributes (`@Suite("…", .serialized)`, `@MainActor`) and modifiers
        // may precede it. One alternation and one name, so there is no nested repetition to backtrack through.
        let types = source.matches(of: /\b(?:struct|class|enum|actor)\s+([A-Za-z_][A-Za-z0-9_]*)/)
        for match in types {
            let name = String(match.output.1)
            if name.contains("Test") { names.insert(name) }
        }
        if types.isEmpty {
            for match in source.matches(of: /(?m)^@Test[^\n]*\n\s*func\s+([A-Za-z_][A-Za-z0-9_]*)/) {
                names.insert(String(match.output.1))
            }
        }
        return names.sorted()
    }

    /// Validates each `fix:` commit in `range`.
    public func validate(range: String) -> [CommitResult] {
        fixCommits(in: range).map { validate(sha: $0.sha, subject: $0.subject) }
    }

    /// Validates one commit against its first parent.
    public func validate(sha: String, subject: String) -> CommitResult {
        let started = clock()
        func result(_ verdict: Verdict, files: [FileOutcome] = [], detail: String? = nil) -> CommitResult {
            CommitResult(sha: sha, subject: subject, verdict: verdict, files: files, detail: detail,
                         seconds: ((clock() - started) * 10).rounded() / 10)
        }
        let parentLog = shell.run("/usr/bin/git", ["rev-parse", "\(sha)^1"], in: root, timeout: 60)
        guard parentLog.exitCode == 0, let parent = ContainedPath.lines(parentLog.log).first else {
            return result(.notAnalyzed, detail: "the commit has no parent to compare against")
        }
        let diff = shell.run("/usr/bin/git", ["diff", "--name-only", "--diff-filter=AM", parent, sha, "--", "Tests"],
                             in: root, timeout: 120)
        let tests = ContainedPath.lines(diff.log).filter { $0.hasSuffix(".swift") }
        guard diff.exitCode == 0, !tests.isEmpty else { return result(.noTest) }

        let staging = ScratchClone(root: root, name: "regress-staging")
        let clone = ScratchClone(root: root, name: "regress")
        guard materialise(parent, into: staging.path) else {
            return result(.notAnalyzed, detail: "the parent \(parent.prefix(10)) could not be extracted")
        }
        do {
            try clone.sync(files: SourceTree.walk(root: staging.path), from: staging.path)
        } catch {
            return result(.notAnalyzed, detail: "the scratch clone could not be synced: \(error.localizedDescription)")
        }
        var fixVersions: [String: String] = [:]
        for test in tests {
            let show = shell.run("/usr/bin/git", ["show", "\(sha):\(test)"], in: root, timeout: 60)
            if show.exitCode == 0 { fixVersions[test] = show.log }
        }
        let describe = shell.run(swift, ["package", "describe", "--type", "json"], in: clone.path, timeout: 600)
        let body = describe.log[(describe.log.firstIndex(of: "{") ?? describe.log.endIndex)...]
        guard describe.exitCode == 0,
              let targets = try? PackageTargets(describeJSON: Data(body.utf8)) // silent: reported as not analyzed
        else { return result(.notAnalyzed, detail: "`swift package describe` failed on the parent") }

        // All changed tests together first; when they do not compile together, each on its own (proposal §16b.7).
        let together = attempt(files: tests, versions: fixVersions, clone: clone, staging: staging, targets: targets)
        if together.verdict != .unbuildable {
            restore(tests, clone: clone, staging: staging)
            return result(together.verdict,
                          files: tests.map { FileOutcome(path: $0, verdict: together.verdict, suites: together.suites) },
                          detail: together.detail)
        }
        var outcomes: [FileOutcome] = []
        if tests.count > 1 {
            for test in tests {
                let alone = attempt(files: [test], versions: fixVersions, clone: clone, staging: staging, targets: targets)
                outcomes.append(FileOutcome(path: test, verdict: alone.verdict, suites: alone.suites))
            }
        } else {
            outcomes = tests.map { FileOutcome(path: $0, verdict: .unbuildable, suites: together.suites) }
        }
        restore(tests, clone: clone, staging: staging)
        return result(Self.combine(outcomes.map(\.verdict)), files: outcomes, detail: together.detail)
    }

    /// The commit's verdict from its files': a file that passes on the old source outweighs one that fails, because a
    /// test that does not show the bug is the finding this check exists for.
    static func combine(_ verdicts: [Verdict]) -> Verdict {
        for verdict in [Verdict.notReproduced, .reproduced, .noSuite] where verdicts.contains(verdict) { return verdict }
        return .unbuildable
    }

    struct Attempt {
        let verdict: Verdict
        let suites: [String]
        let detail: String?
    }

    /// Puts the fix's version of `files` in the clone (every other changed test stays at the parent's version),
    /// builds their test targets and runs their suites.
    func attempt(files: [String], versions: [String: String], clone: ScratchClone, staging: ScratchClone,
                 targets: PackageTargets) -> Attempt {
        restore(Array(versions.keys), clone: clone, staging: staging)
        let (suites, testTargets) = stage(files: files, versions: versions, clone: clone, targets: targets)
        guard !testTargets.isEmpty else {
            return Attempt(verdict: .noSuite, suites: suites, detail: "no test target contains the changed tests")
        }
        if let failed = buildFailure(testTargets: testTargets, clone: clone, suites: suites) { return failed }
        guard !suites.isEmpty else {
            return Attempt(verdict: .noSuite, suites: [], detail: "no suite or test function could be read from the changed tests")
        }
        let names = suites.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|")
        let filter = "^(" + testTargets.sorted().joined(separator: "|") + ")\\.(" + names + ")\\b"
        let test = shell.run(swift, ["test", "--skip-build", "--filter", filter], in: clone.path, timeout: MutationEngine.coldStepLimit)
        if test.timedOut { return Attempt(verdict: .reproduced, suites: suites, detail: "the tests hung on the parent's source") }
        guard TestOutput.testsRan(test.log) > 0 else {
            if test.exitCode == 0 { return Attempt(verdict: .noSuite, suites: suites, detail: "the filter ran no tests") }
            return Attempt(verdict: .reproduced, suites: suites, detail: nil)
        }
        return Attempt(verdict: test.exitCode == 0 ? .notReproduced : .reproduced, suites: suites, detail: nil)
    }

    /// Writes the fix's version of each of `files` into the clone; returns the suites they declare and their test targets.
    private func stage(files: [String], versions: [String: String], clone: ScratchClone,
                       targets: PackageTargets) -> (suites: [String], testTargets: Set<String>) {
        var suites: [String] = []
        var testTargets: Set<String> = []
        for file in files {
            guard let content = versions[file] else { continue }
            guard let destination = ContainedPath.join(clone.path, file) else { continue }
            try? FileManager.default.createDirectory(atPath: (destination as NSString).deletingLastPathComponent, withIntermediateDirectories: true) // silent: the write below fails visibly as a build failure
            try? clone.write(file, content) // silent: a file that could not be written fails to build, which is reported
            suites += Self.suites(in: content)
            if let owner = targets.testOwner(of: file) { testTargets.insert(owner.name) }
        }
        return (suites, testTargets)
    }

    /// Builds each test target in order; the first that fails gives an `.unbuildable` attempt.
    private func buildFailure(testTargets: Set<String>, clone: ScratchClone, suites: [String]) -> Attempt? {
        for target in testTargets.sorted() {
            let build = shell.run(swift, ["build", "--target", target], in: clone.path, timeout: MutationEngine.coldStepLimit)
            guard build.exitCode == 0, !build.timedOut else {
                let reason = TestOutput.hasCompileError(build.log)
                    ? "the tests do not compile against the parent's source (they likely use API the fix added); a test that drives the old entry point could show the old bug"
                    : "the build failed: \(ContainedPath.lines(build.log).suffix(2).joined(separator: " | "))"
                return Attempt(verdict: .unbuildable, suites: suites, detail: reason)
            }
        }
        return nil
    }

    /// Returns changed test files in the clone to the parent's version, or removes ones the fix added.
    func restore(_ files: [String], clone: ScratchClone, staging: ScratchClone) {
        for file in files {
            if let parentVersion = staging.read(file) {
                try? clone.write(file, parentVersion) // silent: a stale file is rewritten by the next sync
            } else {
                guard let target = ContainedPath.join(clone.path, file) else { continue }
                try? FileManager.default.removeItem(atPath: target) // silent: as above
            }
        }
    }

    /// Writes the tree of `commit` into `directory` with `git archive`, replacing what this validator put there before.
    func materialise(_ commit: String, into directory: String) -> Bool {
        let manager = FileManager.default
        try? manager.removeItem(atPath: directory) // silent: this validator's own staging directory; a failure shows as the archive step failing
        guard (try? manager.createDirectory(atPath: directory, withIntermediateDirectories: true)) != nil else { return false } // silent: reported by the false return
        guard let archive = ContainedPath.join((directory as NSString).deletingLastPathComponent, "regress-\(commit.prefix(12)).tar") else { return false }
        defer { try? manager.removeItem(atPath: archive) } // silent: the archive is ours and temporary
        let made = shell.run("/usr/bin/git", ["archive", "--format=tar", "-o", archive, commit], in: root, timeout: 600)
        guard made.exitCode == 0 else { return false }
        return shell.run("/usr/bin/tar", ["-xf", archive, "-C", directory], in: root, timeout: 600).exitCode == 0
    }
}
