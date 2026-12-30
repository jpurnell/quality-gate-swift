import Foundation
import ProcessKernel
import QualityGateLogging

private let verifierLogger = Logger(subsystem: "com.quality-gate", category: "ScrubVerifier")

/// The outcome of checking a scrub against the repository it came from.
public struct ScrubVerification: Equatable, Sendable {

    /// One check. The detail holds counts and never a path or a value.
    public struct Check: Equatable, Sendable {
        /// What was checked.
        public let name: String
        /// Whether it held.
        public let passed: Bool
        /// Counts that explain the result.
        public let detail: String
    }

    /// The checks, in the order they ran.
    public var checks: [Check]

    /// Whether every check held.
    public var passed: Bool { checks.allSatisfy(\.passed) }
}

/// Checks a scrubbed repository against the original, by recomputing rather than by trusting the rewriter's own report.
///
/// What it reads is git's objects: the original's trees and blobs, and the result's. It shares the plan's *rules* with the
/// transform (what a drop is, what a replacement is) but none of its *mechanics*: parsing, pruning, reparenting and the
/// import are all exercised, so a defect in any of them shows here. The rules themselves are the scan's job.
public enum ScrubVerifier {

    private struct Entry: Equatable {
        let mode: String
        let oid: String
    }

    /// Checks `destination` against `source`.
    ///
    /// - Parameters:
    ///   - source: The original repository.
    ///   - destination: The scrubbed repository.
    ///   - plan: The plan that was applied.
    ///   - report: What the transform said it did.
    /// - Returns: The checks that ran and whether each held.
    public static func verify(source: String, destination: String, plan: ScrubPlan, report: ScrubReport) -> ScrubVerification {
        let original = GitRepository(root: source)
        let result = GitRepository(root: destination)
        var checks: [ScrubVerification.Check] = []

        guard let originalRefs = refs(original), let resultRefs = refs(result) else {
            return ScrubVerification(checks: [.init(name: "refs readable", passed: false, detail: "git could not list refs")])
        }

        // Every branch survives; a tag may be gone only if the transform said so.
        let missingBranches = originalRefs.keys.filter { $0.hasPrefix("refs/heads/") && resultRefs[$0] == nil }
        let missingTags = originalRefs.keys.filter { $0.hasPrefix("refs/tags/") && resultRefs[$0] == nil }
        let extra = resultRefs.keys.filter { originalRefs[$0] == nil }
        checks.append(.init(
            name: "refs", passed: missingBranches.isEmpty && extra.isEmpty && missingTags.count == report.refsDropped,
            detail: "\(originalRefs.count) in the original, \(resultRefs.count) in the result; \(missingBranches.count) branches lost, "
                + "\(missingTags.count) tags lost (\(report.refsDropped) reported), \(extra.count) unexpected"))

        // Commit counts differ only by commits that became empty.
        checks.append(commitsCheck(original: original, result: result, report: report))

        // The tree at every ref is the original's minus exactly what the plan removes.
        checks.append(treesCheck(
            original: original, result: result, originalRefs: originalRefs, resultRefs: resultRefs, plan: plan))

        // Nothing the plan drops appears in any commit of the result.
        checks.append(droppedPathsCheck(result: result, plan: plan))
        return ScrubVerification(checks: checks)
    }

    /// Checks a companion extraction against the repository it came from.
    ///
    /// The tree at every ref must be the original's companion paths with the prefix removed, byte for byte (same objects);
    /// commit counts must differ only by the commits that touched nothing of the companion; and no path may appear in the
    /// result's history that is not a companion path of the original's.
    ///
    /// - Parameters:
    ///   - source: The original repository.
    ///   - destination: The extracted repository.
    ///   - plan: Names the companion paths.
    ///   - stripPrefix: The prefix removed from kept paths.
    ///   - report: What the transform said it did.
    /// - Returns: The checks that ran and whether each held.
    public static func verifyExtraction(
        source: String, destination: String, plan: ScrubPlan, stripPrefix: String, report: ScrubReport
    ) -> ScrubVerification {
        let original = GitRepository(root: source)
        let result = GitRepository(root: destination)
        guard let originalRefs = refs(original), let resultRefs = refs(result) else {
            return ScrubVerification(checks: [.init(name: "refs readable", passed: false, detail: "git could not list refs")])
        }
        func stripped(_ path: String) -> String { path.hasPrefix(stripPrefix) ? String(path.dropFirst(stripPrefix.count)) : path }
        var checks: [ScrubVerification.Check] = []

        let lost = originalRefs.keys.filter { resultRefs[$0] == nil }
        let extra = resultRefs.keys.filter { originalRefs[$0] == nil }
        // A branch whose every commit touched only code has nothing to carry; a tag may go with its commit.
        checks.append(.init(
            name: "refs", passed: extra.isEmpty,
            detail: "\(originalRefs.count) in the original, \(resultRefs.count) in the result, \(lost.count) without companion history, \(extra.count) unexpected"))

        let before = count(original)
        let after = count(result)
        checks.append(.init(
            name: "commits", passed: before != nil && after != nil && (before ?? 0) - (after ?? 0) == report.commitsPruned,
            detail: "\(before.map(String.init) ?? "?") before, \(after.map(String.init) ?? "?") after, \(report.commitsPruned) reported pruned"))

        var compared = 0
        var wrong = 0
        for (name, _) in originalRefs where resultRefs[name] != nil {
            guard let expected = tree(original, name), let actual = tree(result, name) else {
                wrong += 1
                continue
            }
            compared += 1
            let wanted = Dictionary(uniqueKeysWithValues: expected.filter { plan.shouldDrop(Array($0.key.utf8)) }.map { (stripped($0.key), $0.value) })
            if wanted != actual { wrong += 1 }
        }
        checks.append(.init(
            name: "trees", passed: wrong == 0,
            detail: "\(compared) refs compared, \(wrong) differ from the original's companion paths"))

        if let theirs = result.git(["-c", "core.quotePath=false", "log", "--branches", "--tags", "-m", "--name-only", "--format="]),
           let ours = original.git(["-c", "core.quotePath=false", "log", "--branches", "--tags", "-m", "--name-only", "--format="]) {
            let allowed = Set(ours.split(whereSeparator: \.isNewline).map(String.init).filter { plan.shouldDrop(Array($0.utf8)) }.map(stripped))
            let foreign = Set(theirs.split(whereSeparator: \.isNewline).map(String.init)).subtracting(allowed).count
            checks.append(.init(name: "only companion paths", passed: foreign == 0, detail: "\(foreign) paths in the result's history are not companion paths"))
        } else {
            checks.append(.init(name: "only companion paths", passed: false, detail: "git could not read history"))
        }
        return ScrubVerification(checks: checks)
    }

    // MARK: git

    /// Branch and tag names to the commit they point at.
    private static func commitsCheck(
        original: GitRepository, result: GitRepository, report: ScrubReport
    ) -> ScrubVerification.Check {
        let before = count(original)
        let after = count(result)
        return .init(
            name: "commits", passed: before != nil && after != nil && (before ?? 0) - (after ?? 0) == report.commitsPruned,
            detail: "\(before.map(String.init) ?? "?") before, \(after.map(String.init) ?? "?") after, \(report.commitsPruned) reported pruned")
    }

    private static func treesCheck(
        original: GitRepository, result: GitRepository, originalRefs: [String: String], resultRefs: [String: String],
        plan: ScrubPlan
    ) -> ScrubVerification.Check {
        var compared = 0
        var wrong = 0
        var unreadable = 0
        var rewritten: [String: String] = [:]   // an original blob's id to the id it must have in the result
        for (name, _) in originalRefs where resultRefs[name] != nil {
            guard let expected = tree(original, name), let actual = tree(result, name) else {
                unreadable += 1
                continue
            }
            compared += 1
            if !matches(expected: expected, actual: actual, original: original, result: result, plan: plan, memo: &rewritten) { wrong += 1 }
        }
        return .init(
            name: "trees", passed: wrong == 0 && unreadable == 0,
            detail: "\(compared) refs compared, \(wrong) differ from the original minus the plan, \(unreadable) unreadable")
    }

    private static func droppedPathsCheck(result: GitRepository, plan: ScrubPlan) -> ScrubVerification.Check {
        guard let names = result.git(["-c", "core.quotePath=false", "log", "--branches", "--tags", "-m", "--name-only", "--format="]) else {
            return .init(name: "dropped paths", passed: false, detail: "git could not read the result's history")
        }
        let leaked = names.split(whereSeparator: \.isNewline).filter { plan.shouldDrop(Array($0.utf8)) }.count
        return .init(name: "dropped paths", passed: leaked == 0, detail: "\(leaked) changes to a dropped path remain in the result's history")
    }

    private static func refs(_ repository: GitRepository) -> [String: String]? {
        guard let listing = repository.git(["for-each-ref", "--format=%(refname)", "refs/heads", "refs/tags"]) else { return nil }
        var out: [String: String] = [:]
        for name in listing.split(whereSeparator: \.isNewline).map(String.init) {
            guard let commit = repository.git(["rev-parse", "--verify", "-q", name + "^{commit}"]) else { return nil }
            out[name] = commit.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return out
    }

    private static func count(_ repository: GitRepository) -> Int? {
        repository.git(["rev-list", "--count", "--branches", "--tags"]).flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    /// Path to mode and object id for every file at a ref.
    private static func tree(_ repository: GitRepository, _ ref: String) -> [String: Entry]? {
        guard let listing = repository.git(["ls-tree", "-r", "-z", ref + "^{commit}"]) else { return nil }
        var out: [String: Entry] = [:]
        for record in listing.split(separator: "\0") {
            guard let tab = record.firstIndex(of: "\t") else { return nil }
            let fields = record[..<tab].split(separator: " ")
            guard fields.count == 3 else { return nil }
            out[String(record[record.index(after: tab)...])] = Entry(mode: String(fields[0]), oid: String(fields[2]))
        }
        return out
    }

    /// Whether `actual` is `expected` without the dropped paths, every file being the original's bytes after the plan's
    /// replacements: so the same object when nothing was replaced, and the recomputed one when something was.
    private static func matches(
        expected: [String: Entry], actual: [String: Entry], original: GitRepository, result: GitRepository, plan: ScrubPlan,
        memo: inout [String: String]
    ) -> Bool {
        let kept = expected.filter { !plan.shouldDrop(Array($0.key.utf8)) }
        guard Set(kept.keys) == Set(actual.keys) else { return false }
        for (path, was) in kept {
            guard let now = actual[path], now.mode == was.mode, was.mode != "160000" else {
                if let now = actual[path], now.mode == "160000", was.mode == "160000", now.oid == was.oid { continue }
                return false
            }
            if memo[was.oid] == nil {
                memo[was.oid] = mustBecome(was.oid, original: original, result: result, plan: plan)
            }
            guard let wanted = memo[was.oid], now.oid == wanted else { return false }
        }
        return true
    }

    /// The object id a blob must have in the result: its own, unless the plan changes its bytes.
    private static func mustBecome(_ oid: String, original: GitRepository, result: GitRepository, plan: ScrubPlan) -> String? {
        guard plan.replacesTerms else { return oid }
        guard let bytes = original.blob(oid) else { return nil }
        if bytes.prefix(8192).contains(0) || bytes.count > plan.maximumBlobBytes { return oid }
        let before = Array(bytes)
        let after = plan.replace(in: before).bytes
        return after == before ? oid : result.hashObject(Data(after))
    }
}

extension GitRepository {

    /// A blob's bytes, read through a temporary file so binary content survives (the runner's output is text).
    func blob(_ oid: String) -> Data? {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("blob-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) } // silent: a leftover temp file is harmless
        do {
            let result = try ProcessRunner.run(
                "/bin/sh", arguments: ["-c", #"exec /usr/bin/git -C "$1" cat-file blob "$2" > "$3""#, "sh", root, oid, file.path],
                environment: Subprocess.scrubbedEnvironment(), timeout: 60)
            guard result.exitCode == 0 else { return nil }
            return try Data(contentsOf: file)
        } catch {
            verifierLogger.debug("git could not run: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// The object id `bytes` would have as a blob, without writing it.
    func hashObject(_ bytes: Data) -> String? {
        do {
            let result = try ProcessRunner.run(
                "/usr/bin/git", arguments: ["-C", root, "hash-object", "--stdin"], environment: Subprocess.scrubbedEnvironment(),
                stdin: bytes, timeout: 60)
            guard result.exitCode == 0 else { return nil }
            return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            verifierLogger.debug("git could not run: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }
}
