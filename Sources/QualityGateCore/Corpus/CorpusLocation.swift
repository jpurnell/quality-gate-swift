import Foundation
import QualityGateLogging

/// What git says about whether a path is ignored.
public enum GitIgnoreAnswer: Equatable, Sendable {
    /// An ignore rule covers the path.
    case ignored
    /// The path is inside a working tree and nothing ignores it.
    case notIgnored
    /// git could not say — no repository there, or no git.
    case undetermined
}

/// Asks git whether a path is ignored.
public enum GitIgnoreProbe {

    /// The question, as a function, so resolution can be tested without a repository.
    public typealias Check = @Sendable (_ path: String, _ repositoryRoot: String) -> GitIgnoreAnswer

    private static let logger = Logger(subsystem: "com.quality-gate.core", category: "GitIgnoreProbe")

    /// `git -C <root> check-ignore -q -- <path>`: exit 0 is ignored, 1 is not, anything
    /// else — 128 outside a repository, or git missing — is ``GitIgnoreAnswer/undetermined``.
    public static let check: Check = { path, repositoryRoot in
        let output: ProcessRunner.Output
        do {
            output = try ProcessRunner.run(
                "/usr/bin/git",
                arguments: ["-C", repositoryRoot, "check-ignore", "-q", "--", path],
                environment: GitProvenance.scrubbedGitEnvironment,
                timeout: 30)
        } catch {
            logger.debug(
                "git check-ignore could not run: \(error.localizedDescription, privacy: .public)")
            return .undetermined
        }
        switch output.exitCode {
        case 0: return .ignored
        case 1: return .notIgnored
        default: return .undetermined
        }
    }
}

/// Why a configured corpus path is not a place the gate will read or write.
public enum CorpusLocationProblem: Error, Equatable, Sendable {

    /// The value fails the rule every path-valued key is held to — see ``ConfigPathValue``.
    case invalidValue(ConfigPathProblem)

    /// A relative value that lands inside the repository being checked, unignored.
    ///
    /// The gate writes telemetry on every run. Written here, each run adds untracked files
    /// to the tree it has just judged — the tree is never clean again, and the telemetry
    /// never reaches the corpus anyone reads.
    case insideRepository(value: String, path: String, repositoryRoot: String)

    /// What to print.
    public var message: String {
        switch self {
        case .invalidValue(let problem):
            return problem.message
        case .insideRepository(let value, let path, let repositoryRoot):
            return "`consistency.corpusPath` is set to `\(value)`, which resolves to \(path) "
                + "— inside the repository being checked (\(repositoryRoot)), where git does "
                + "not ignore it. Every run would write telemetry into the working tree as "
                + "untracked files. Point it at the corpus outside this repository, or add it "
                + "to `.gitignore` if a local corpus is intended."
        }
    }
}

/// Where the corpus is — the only way a configured `corpusPath` becomes a location.
///
/// Every reader and writer resolves through here rather than reading
/// `consistency.corpusPath` and handing it to `CorpusPath(basePath:)`, so a value the gate
/// should not act on cannot reach the filesystem from any of them.
public enum CorpusLocation: Equatable, Sendable {

    /// No `consistency.corpusPath`. Not participating; nothing to read or write.
    case unconfigured

    /// An absolute path the gate may use. Whether anything exists there is a separate
    /// question, answered by ``writableRoot(projectRoot:)``.
    case usable(path: String)

    /// Configured, and refused. Nothing is read from or written to it.
    case rejected(CorpusLocationProblem)

    /// The key this resolves, as it appears in messages.
    public static let key = "consistency.corpusPath"

    /// Resolves a configured value.
    ///
    /// **Containment applies to relative values only.** An absolute path inside the
    /// repository is something an author wrote out in full and can be taken at their word;
    /// a relative one is how a directory nobody chose comes to exist — the original value
    /// was relative only because nothing expanded it. A relative path that git ignores is
    /// the documented local-corpus setup (`corpusPath: .ijs-corpus`) and stands. Where git
    /// cannot answer there is no working tree to dirty, so the path stands there too.
    ///
    /// This is an error rather than a warning because the alternative is to write: a
    /// warning would be printed beside a run that has already added files to the tree.
    ///
    /// **A relative value that finds nothing from a linked worktree is tried from the main
    /// checkout.** `../corpus` is written for the main checkout; from a worktree
    /// at `<repo>/.claude/worktrees/<name>` it names `<repo>/.claude/worktrees/corpus`,
    /// which is nowhere. Only when the path as written is not a directory, and only when the
    /// same path from the main checkout *is* one: a path that resolves is never second-guessed,
    /// so the main checkout, a worktree beside it, and an absolute path all behave as they
    /// always have. Containment is then judged against the checkout the path was found in.
    ///
    /// - Parameters:
    ///   - configured: `consistency.corpusPath` as decoded, or `nil` when absent.
    ///   - projectRoot: The repository being checked. Relative values resolve against it.
    ///   - gitIgnore: How to ask git; injectable so this is testable without a repository.
    ///   - mainCheckout: How to find a linked worktree's main checkout; injectable likewise.
    /// - Returns: The location, or why there is none.
    public static func resolve(
        configured: String?,
        projectRoot: URL,
        gitIgnore: GitIgnoreProbe.Check = GitIgnoreProbe.check,
        mainCheckout: LinkedWorktree.Lookup = LinkedWorktree.mainCheckout
    ) -> CorpusLocation {
        guard let configured else { return .unconfigured }
        if let problem = ConfigPathValue.problem(key: key, value: configured) {
            return .rejected(.invalidValue(problem))
        }
        if configured.hasPrefix("/") {
            return .usable(path: URL(fileURLWithPath: configured).standardizedFileURL.path)
        }

        var root = projectRoot.standardizedFileURL
        var resolved = root.appendingPathComponent(configured).standardizedFileURL
        if !isDirectory(resolved.path), let main = mainCheckout(root)?.standardizedFileURL {
            let fromMain = main.appendingPathComponent(configured).standardizedFileURL
            if isDirectory(fromMain.path) {
                root = main
                resolved = fromMain
            }
        }
        guard RunEnvironment.path(resolved, isInside: root) else {
            return .usable(path: resolved.path)
        }
        // Asked about a file the gate would write rather than about the directory: a
        // `corpus/` rule does not match a directory that does not exist yet, and the run
        // that matters most is the first one.
        let probe = resolved
            .appendingPathComponent("telemetry")
            .appendingPathComponent("probe.json")
        switch gitIgnore(probe.path, root.path) {
        case .ignored, .undetermined:
            return .usable(path: resolved.path)
        case .notIgnored:
            return .rejected(.insideRepository(
                value: configured, path: resolved.path, repositoryRoot: root.path))
        }
    }
}

extension Configuration {

    /// Where this configuration's corpus is, resolved against its own project root.
    ///
    /// - Parameters:
    ///   - gitIgnore: How to ask git whether an in-repository path is ignored.
    ///   - mainCheckout: How to find a linked worktree's main checkout.
    /// - Returns: The location every corpus reader and writer should use.
    public func corpusLocation(
        gitIgnore: GitIgnoreProbe.Check = GitIgnoreProbe.check,
        mainCheckout: LinkedWorktree.Lookup = LinkedWorktree.mainCheckout
    ) -> CorpusLocation {
        CorpusLocation.resolve(
            configured: consistency.corpusPath,
            projectRoot: resolvedProjectRoot,
            gitIgnore: gitIgnore,
            mainCheckout: mainCheckout)
    }

    /// Everything about this configuration's paths that must stop a run before it starts.
    ///
    /// Every ``pathValueProblems`` entry, then the corpus containment refusal if there is
    /// one. An invalid corpus value is already in the first list and is not repeated.
    ///
    /// - Parameter gitIgnore: How to ask git whether an in-repository path is ignored.
    /// - Returns: One message per problem; empty when the paths can be used as written.
    public func pathConfigurationErrors(
        gitIgnore: GitIgnoreProbe.Check = GitIgnoreProbe.check
    ) -> [String] {
        var messages = pathValueProblems.map(\.message)
        if case .rejected(let problem) = corpusLocation(gitIgnore: gitIgnore),
           case .insideRepository = problem {
            messages.append(problem.message)
        }
        return messages
    }
}

extension CorpusLocation {

    /// The path, when there is one the gate may use.
    public var usablePath: String? {
        if case .usable(let path) = self { return path }
        return nil
    }

    /// The usable path, when a directory is already there.
    public var existingRoot: String? {
        guard let path = usablePath, Self.isDirectory(path) else { return nil }
        return path
    }

    /// The usable path, when nothing is there. `nil` when unconfigured, rejected, or present.
    public var missingRoot: String? {
        guard let path = usablePath, !Self.isDirectory(path) else { return nil }
        return path
    }

    /// The path the gate may write telemetry into: a corpus that exists, or a local one it may create.
    ///
    /// ## The gate creates a corpus only inside the project
    ///
    /// The telemetry writer used to create whatever path it was handed, which is how a path
    /// that resolved to the wrong place became a directory in the wrong place — a literal
    /// `${ORG_JUDGEMENT_CORPUS:-}` once, and `<repo>/.claude/worktrees/corpus`
    /// in three repositories after that. Each was filled with run records that never reached
    /// the corpus anyone reads, and each then *existed*, so the next run found it.
    ///
    /// A corpus outside the project is one someone else made: a clone, shared between
    /// projects. If it is not there the path is wrong, and creating it makes the wrong path
    /// exist. A corpus *inside* the project is the documented local setup
    /// (`corpusPath: .ijs-corpus`, ignored by git): nobody else makes it, and the first run is
    /// the run that has to. So a missing root is created only when it lies strictly inside
    /// `projectRoot`, judged after symbolic links are resolved on both sides. The project root
    /// itself is not inside it, and neither is anything a `..` or a link carries out of it. In
    /// a linked worktree the project root is that worktree's own.
    ///
    /// - Parameter projectRoot: The repository being checked.
    /// - Returns: The path to write to, or `nil` when there is none or it may not be created.
    public func writableRoot(projectRoot: URL) -> String? {
        guard let path = usablePath else { return nil }
        if Self.isDirectory(path) { return path }
        let target = Self.resolvingLinks(URL(fileURLWithPath: path)).pathComponents
        let root = Self.resolvingLinks(projectRoot).pathComponents
        guard target.count > root.count, Array(target.prefix(root.count)) == root else { return nil }
        return path
    }

    /// The usable path, when ``writableRoot(projectRoot:)`` refuses it: missing, and outside the project.
    ///
    /// - Parameter projectRoot: The repository being checked.
    /// - Returns: The path a run was not recorded to, or `nil`.
    public func unwritableRoot(projectRoot: URL) -> String? {
        guard let path = usablePath, writableRoot(projectRoot: projectRoot) == nil else { return nil }
        return path
    }

    /// `url` with symbolic links resolved, including when its last components do not exist yet.
    ///
    /// The deepest ancestor that exists is resolved and the rest is appended, so a corpus that
    /// has not been created is judged by where it would really be.
    static func resolvingLinks(_ url: URL) -> URL {
        var existing = url.standardizedFileURL
        var remainder: [String] = []
        // At most one step per component below `/`, which always exists.
        for _ in existing.pathComponents.dropFirst() {
            guard !FileManager.default.fileExists(atPath: existing.path) else { break } // SAFETY: read-only probe of a path resolved by CorpusLocation
            remainder.append(existing.lastPathComponent)
            existing = existing.deletingLastPathComponent()
        }
        return remainder.reversed().reduce(existing.resolvingSymlinksInPath()) {
            $0.appendingPathComponent($1)
        }.standardizedFileURL
    }

    /// What to print, once, when ``unwritableRoot(projectRoot:)`` is why a run was not recorded.
    ///
    /// - Parameter path: The resolved corpus path that is not a directory.
    /// - Returns: The line, without a prefix.
    public static func missingRootNote(path: String) -> String {
        "Telemetry NOT written: no corpus exists at '\(path)'. The gate creates a corpus only "
            + "inside the project it is checking, and this path is outside it, so this run was not "
            + "recorded; this is not a failure of the run. Clone or create the corpus at that "
            + "path, or correct `\(key)`."
    }

    /// Whether a directory exists at `path`, following a symbolic link to one.
    static func isDirectory(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
            && isDirectory.boolValue
    }
}
