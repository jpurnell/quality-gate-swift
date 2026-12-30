import ArgumentParser
import DisclosureAuditor
import Foundation
import QualityGateCore
import QualityGateLogging

/// `quality-gate disclosure` — could this repository be made public today?
///
/// Read-only. See `AnyRepositoryCouldGoPublicToday.md`. Reports classes, counts and places; never what matched.
struct Disclosure: AsyncParsableCommand {

    private static let logger = Logger(subsystem: "com.quality-gate", category: "DisclosureCommand")

    static let configuration = CommandConfiguration(
        commandName: "disclosure",
        abstract: "Ask whether a repository could be made public today, with its full history.",
        discussion: """
            --staged and --commit-msg <file> are what the pre-commit and commit-msg hooks run: silent when \
            disclosure.enforcement is off, warnings that let the commit through when advisory, errors that refuse it when \
            enforce. With no flag, scans the tracked files at the configured level. --flip-readiness scans the tree and all of \
            history and exits 0 (flippable), 1 (not flippable) or 2 (could not tell: a source was absent and nothing was \
            found). --fleet surveys every repository under the given roots. Nothing here modifies a repository, and no \
            output quotes what it found.
            """,
        subcommands: [DisclosureScrub.self])

    @Flag(name: .long, help: "Scan the tree and all of history; exit 0 flippable, 1 not, 2 could not tell.")
    var flipReadiness = false

    @Flag(name: .long, help: "Scan only what the next commit would add (the pre-commit hook's path).")
    var staged = false

    @Option(name: .customLong("commit-msg"), help: "Check a commit message file and the identities the commit will use (the commit-msg hook's path).")
    var commitMessageFile: String?

    @Flag(name: .long, help: "Survey every repository under --root (default: the parent directory).")
    var fleet = false

    @Flag(name: .customLong("suggest-replacements"), help: "Print a patch replacing mapped private names with their public descriptions in the current tree. Never applied.")
    var suggestReplacements = false

    @Flag(name: .customLong("refresh-names"), help: "Write the names of this machine's private repositories, for disclosure.derive: siblings. The only command that uses the network.")
    var refreshNames = false

    @Option(name: .long, help: "The GitHub login to treat as the owner for --refresh-names (default: whoever `gh` is signed in as).")
    var owner: String?

    @Flag(name: .long, help: "Machine-readable output.")
    var json = false

    @Option(name: .long, help: "Write the fleet report (markdown) to this file.")
    var report: String?

    @Option(name: .long, parsing: .upToNextOption, help: "Directories of checkouts for --fleet.")
    var root: [String] = []

    @Option(name: .long, help: "Path to the configuration file.")
    var config: String = ".quality-gate.yml"

    func run() async throws {
        let configuration = try Configuration.load(from: config)
        let directory = FileManager.default.currentDirectoryPath
        if staged { try runHook(configuration: configuration, message: nil) ; return }
        if let commitMessageFile { try runHook(configuration: configuration, message: commitMessageFile); return }
        if refreshNames { try runRefresh(configuration: configuration, directory: directory); return }
        if suggestReplacements { try runSuggest(configuration: configuration, directory: directory); return }
        if fleet { try runFleet(configuration: configuration, directory: directory); return }
        if flipReadiness { try runFlip(configuration: configuration, directory: directory); return }
        let result = try await DisclosureChecker().check(configuration: configuration)
        for d in result.diagnostics {
            let place = d.filePath.map { " \($0)" + (d.lineNumber.map { ":\($0)" } ?? "") } ?? ""
            print("\(d.severity.rawValue): \(d.ruleId ?? "disclosure")\(place) — \(d.message)")
        }
        if result.status == .failed { throw ExitCode(1) }
    }

    /// The variables a hook hands git on purpose: the index a `git commit <paths>` stages into, and the identity.
    private static let hookVariables: Set<String> = [
        "GIT_INDEX_FILE", "GIT_AUTHOR_NAME", "GIT_AUTHOR_EMAIL", "GIT_AUTHOR_DATE",
        "GIT_COMMITTER_NAME", "GIT_COMMITTER_EMAIL", "GIT_COMMITTER_DATE",
    ]

    /// `--staged` and `--commit-msg`. Silent when the repository has the checker off, so a hook costs nothing there.
    private func runHook(configuration: Configuration, message path: String?) throws {
        let environment = ProcessInfo.processInfo.environment
        let kept = environment.filter { Self.hookVariables.contains($0.key) }
        let outcome: HookOutcome
        if let path {
            guard let checked = try commitMessageOutcome(
                at: path, configuration: configuration, environment: environment, gitEnvironment: kept) else {
                return
            }
            outcome = checked
        } else {
            outcome = DisclosureHook.staged(
                configuration: configuration, machine: LiveMachine(), environment: environment, gitEnvironment: kept)
        }
        for d in outcome.diagnostics {
            let place = d.filePath.map { " \($0)" + (d.lineNumber.map { ":\($0)" } ?? "") } ?? ""
            print("\(d.severity.rawValue): \(d.ruleId ?? "disclosure")\(place) — \(d.message)")
            if d.severity != .note, let fix = d.suggestedFix { print("  fix: \(fix)") }
        }
        if outcome.exitCode != 0 { throw ExitCode(outcome.exitCode) }
    }

    /// `--commit-msg`: checks the message at `path`.
    ///
    /// - Returns: `nil` when the message could not be read and enforcement is not on, so the hook passes it.
    private func commitMessageOutcome(
        at path: String, configuration: Configuration,
        environment: [String: String], gitEnvironment kept: [String: String]
    ) throws -> HookOutcome? {
        let text: String
        do { text = try String(contentsOfFile: path, encoding: .utf8) } catch {
            Self.logger.error("commit message not readable: \(error.localizedDescription, privacy: .public)")
            // Enforcing, a message that could not be read was not checked: refuse rather than wave it through.
            if configuration.disclosure.enforcement == .enforce {
                print("error: disclosure: the commit message could not be read, so it was not checked")
                throw ExitCode(1)
            }
            return nil
        }
        let git = GitRepository(root: configuration.resolvedProjectRoot.path, environment: kept)
        let identity = configuration.disclosure.enforcement == .off ? (author: nil, committer: nil) : git.pendingIdentities()
        return DisclosureHook.commitMessage(
            text, author: identity.author, committer: identity.committer, configuration: configuration,
            machine: LiveMachine(), environment: environment)
    }

    /// `--refresh-names`: asks GitHub which of the owner's repositories are public (the only request that leaves this machine)
    /// and writes the private sibling names to a file outside every repository. Prints counts, never a name.
    private func runRefresh(configuration: Configuration, directory: String) throws {
        var roots = root.isEmpty ? configuration.disclosure.fleetRoots : root
        if roots.isEmpty { roots = [URL(fileURLWithPath: directory).deletingLastPathComponent().path] }
        roots = roots.map { URL(fileURLWithPath: $0, relativeTo: URL(fileURLWithPath: directory)).standardizedFileURL.path }
        let destination = ProcessInfo.processInfo.environment["QG_DISCLOSURE_DERIVED_NAMES"] ?? NameRefresh.defaultPath(home: NSHomeDirectory())
        do {
            let outcome = try NameRefresh.refresh(roots: roots, published: GitHubCLI(), ownerOverride: owner, destination: destination)
            print("\(outcome.repositories) repositories under \(roots.count) root(s): \(outcome.public) public, \(outcome.thirdParty) clones of other people's, "
                + "\(outcome.written) private names written to \(destination)")
            print("Use them with `disclosure: { derive: [account, hostnames, ssh-hosts, interfaces, git-identities, siblings] }`.")
        } catch let failure as NameRefresh.Failure {
            print("error: disclosure: \(failure)")
            throw ExitCode(1)
        }
    }

    /// `--suggest-replacements`: the patch goes to stdout, the counts to stderr, and no file is touched.
    private func runSuggest(configuration: Configuration, directory: String) throws {
        let repository = GitRepository(root: directory)
        let note = { (text: String) in FileHandle.standardError.write(Data((text + "\n").utf8)) }
        guard repository.isRepository, let tracked = repository.trackedFiles() else {
            note("error: disclosure: not a git repository")
            throw ExitCode(1)
        }
        let replacements: [ScrubReplacement]
        switch TermsFile.resolve(
            configuration: configuration.disclosure.termsPath, projectRoot: directory,
            environment: ProcessInfo.processInfo.environment, home: NSHomeDirectory()) {
        case .success(let (terms, _)): replacements = ScrubReplacement.mapped(in: terms)
        case .failure(let unavailable):
            note("error: disclosure: \(unavailable.reason)")
            throw ExitCode(1)
        }
        guard !replacements.isEmpty else {
            note("no term in the terms file has a description (`Name = a public description`), so there is nothing to replace")
            return
        }
        // Companion content is moved by `scrub`, not edited; and a path that cannot be read is not searched.
        var files: [(path: String, bytes: [UInt8])] = []
        let base = URL(fileURLWithPath: directory).resolvingSymlinksInPath()
        for path in tracked where !StructuralRules.isCompanionContent(path: path) {
            // A tracked symlink can point out of the repository: read only what resolves inside it.
            let url = base.appendingPathComponent(path).resolvingSymlinksInPath()
            guard url.pathComponents.starts(with: base.pathComponents), let data = FileManager.default.contents(atPath: url.path) else { continue }
            files.append((path, Array(data)))
        }
        let patch = ReplacementPatch.build(files: files, replacements: replacements)
        print(patch.text, terminator: "")
        note("\(patch.replaced.values.reduce(0, +)) replacements in \(patch.filesChanged) files; "
            + "\(patch.neighboursLeft.values.reduce(0, +)) occurrences left because they are part of a longer name; "
            + "\(patch.filesSkipped) files not searched. Read the diff before applying it: a replacement can leave a sentence describing something that does not exist.")
    }

    private func runFlip(configuration: Configuration, directory: String) throws {
        let repository = GitRepository(root: directory)
        let clock = ContinuousClock()
        let start = clock.now
        let analysis = FlipReadinessAnalyzer.analyze(
            repository: repository, configuration: configuration.disclosure, machine: LiveMachine())
        let elapsed = clock.now - start
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        if json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
            print(String(decoding: try encoder.encode(analysis.readiness), as: UTF8.self))
        } else {
            print(FlipReadinessAnalyzer.render(analysis, repository: repository.name, seconds: seconds))
        }
        let code = analysis.readiness.exitCode
        if code != 0 { throw ExitCode(code) }
    }

    private func runFleet(configuration: Configuration, directory: String) throws {
        var roots = root.isEmpty ? configuration.disclosure.fleetRoots : root
        if roots.isEmpty { roots = [URL(fileURLWithPath: directory).deletingLastPathComponent().path] }
        roots = roots.map { URL(fileURLWithPath: $0, relativeTo: URL(fileURLWithPath: directory)).standardizedFileURL.path }
        let repositories = FleetSurvey.repositories(under: roots)
        let clock = ContinuousClock()
        let start = clock.now
        let entries = FleetSurvey.survey(repositories: repositories, machine: LiveMachine()) { name in
            FileHandle.standardError.write(Data("surveying \(name)\n".utf8))
        }
        let elapsed = clock.now - start
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        let stamp = ISO8601DateFormatter().string(from: Date())
        if json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
            print(String(decoding: try encoder.encode(entries), as: UTF8.self))
        } else {
            print(FleetSurvey.render(entries, generated: stamp, seconds: seconds))
        }
        if let report {
            let text = FleetSurvey.render(entries, generated: stamp, seconds: seconds)
            let inside = repositories.first { report.hasPrefix($0 + "/") }
            guard inside == nil else {
                print("❌ Not written: \(report) is inside a surveyed repository, and a survey writes nothing there.")
                throw ExitCode(2)
            }
            do { try text.write(toFile: report, atomically: true, encoding: .utf8) } catch {
                Self.logger.error("report not written: \(error.localizedDescription, privacy: .public)")
                print("❌ Report not written: \(error.localizedDescription)")
                throw ExitCode(2)
            }
        }
    }
}
