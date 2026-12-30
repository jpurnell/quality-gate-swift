import ArgumentParser
import DisclosureAuditor
import Foundation
import QualityGateCore
import QualityGateLogging

/// `quality-gate disclosure scrub` — rewrite a repository's history into a new repository that could go public.
///
/// A dry run unless `--execute`. The original is only ever read, and nothing is pushed or deleted. Output carries counts and
/// verdicts, never what was removed.
struct DisclosureScrub: AsyncParsableCommand {

    private static let logger = Logger(subsystem: "com.quality-gate", category: "DisclosureScrub")

    static let configuration = CommandConfiguration(
        commandName: "scrub",
        abstract: "Rewrite a repository's history into a new repository: companion content, trailers, addresses and mapped names removed.",
        discussion: """
            Dry run unless --execute: the same pipeline with the output discarded, so the counts are the real counts and nothing \
            is created. With --execute the result is written to --into, which must not exist or be empty, with the source's \
            branch checked out. The source is only read: its refs are recorded before and after to show it. The result is then \
            verified against the source by recomputation, and scanned with --flip-readiness. Exit 0: verified and flippable. \
            1: the scrub or its verification failed. 2: verified, but the result is not flippable (or could not be assessed): \
            read the report. Replacement of private names uses the terms file (disclosure.termsPath, QG_DISCLOSURE_TERMS, \
            ~/.config/quality-gate/disclosure-terms): a term written `Name = a public description` is replaced, exactly and as \
            a whole name; the rest are left and reported by the scan.
            """)

    @Argument(help: "The repository to scrub (default: the current directory).")
    var repository: String = "."

    @Option(name: .long, help: "Where the new repository goes. Must not exist, or be an empty directory.")
    var into: String

    @Option(
        name: .customLong("extract-to"),
        help: "Also carry the companion content (project/, HANDOFF.md…) with its history into a new private repository here. No remote is created.")
    var extractTo: String?

    @Flag(name: .long, help: "Actually write the new repository. Without it, nothing is created.")
    var execute = false

    @Option(name: .customLong("as"), help: "Rewrite every address that is not a no-reply address to this identity: \"Name <address>\".")
    var identity: String?

    @Option(name: .long, help: "Path to the configuration file, relative to the repository.")
    var config: String = ".quality-gate.yml"

    func run() async throws {
        let source = URL(fileURLWithPath: repository).standardizedFileURL.resolvingSymlinksInPath().path
        let destination = URL(fileURLWithPath: into).standardizedFileURL.path
        let git = GitRepository(root: source)
        let companion = try validatedCompanion(git: git, source: source, destination: destination)

        let configPath = source + "/" + config
        let settings = FileManager.default.fileExists(atPath: configPath) ? try Configuration.load(from: configPath).disclosure : DisclosureConfig.default
        var fallback: ScrubIdentity?
        if let identity {
            guard let parsed = Self.parse(identity) else { throw fail("--as must look like \"Name <address>\"") }
            fallback = parsed
        }
        let replacements = Self.resolveReplacements(settings: settings, source: source)
        let plan = ScrubPlan.standard(trailers: settings.forbiddenTrailers, identity: fallback, replacements: replacements)
        let refsBefore = git.refSnapshot()

        do {
            guard execute else {
                try Self.reportDryRun(source: source, plan: plan, carryingCompanion: companion != nil)
                return
            }
            let result = try Scrubber.scrub(source: source, into: destination, plan: plan, workingTree: true)
            Self.show(result)
            print("source refs unchanged: \(git.refSnapshot() == refsBefore ? "yes" : "NO")")

            let verification = ScrubVerifier.verify(source: source, destination: destination + "/.git", plan: plan, report: result.report)
            for check in verification.checks { print("\(check.passed ? "ok  " : "FAIL") \(check.name): \(check.detail)") }
            guard verification.passed else { throw fail("verification failed: do not adopt this result") }

            if let companion {
                try extractCompanion(from: source, into: companion)
            }

            let analysis = FlipReadinessAnalyzer.analyze(
                repository: GitRepository(root: destination), configuration: settings, machine: LiveMachine())
            print(FlipReadinessAnalyzer.render(analysis, repository: URL(fileURLWithPath: destination).lastPathComponent, seconds: 0))
            print("written to \(destination). Nothing was pushed and nothing was deleted.")
            let code = analysis.readiness.exitCode
            if code != 0 { throw ExitCode(code) }
        } catch let error as ExitCode {
            throw error
        } catch {
            Self.logger.error("scrub failed: \(String(describing: error), privacy: .public)")
            throw fail("\(error)")
        }
    }

    /// Refuses a source that cannot be scrubbed and destinations that overlap it or each other.
    ///
    /// - Returns: The standardised `--extract-to` path, if one was given.
    private func validatedCompanion(git: GitRepository, source: String, destination: String) throws -> String? {
        guard git.isRepository else { throw fail("\(source) is not a git repository") }
        guard !git.isShallow else { throw fail("the repository is a shallow clone: its history is incomplete, so a scrub of it would be too") }
        guard destination != source, !destination.hasPrefix(source + "/") else { throw fail("--into must be outside the repository being scrubbed") }
        let companion = extractTo.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
        if let companion {
            guard companion != source, !companion.hasPrefix(source + "/") else { throw fail("--extract-to must be outside the repository being scrubbed") }
            guard companion != destination, !companion.hasPrefix(destination + "/"), !destination.hasPrefix(companion + "/") else {
                throw fail("--extract-to and --into must be different directories")
            }
        }
        return companion
    }

    /// The private-name replacements from the terms file, printing where they came from.
    private static func resolveReplacements(settings: DisclosureConfig, source: String) -> [ScrubReplacement] {
        switch TermsFile.resolve(
            configuration: settings.termsPath, projectRoot: source, environment: ProcessInfo.processInfo.environment, home: NSHomeDirectory()) {
        case .success(let (terms, origin)):
            let replacements = ScrubReplacement.mapped(in: terms)
            print("terms: \(terms.terms.count) from \(origin.rawValue), \(replacements.count) with a description")
            return replacements
        case .failure(let unavailable):
            print("terms: none used (\(unavailable.reason)); no private name will be replaced")
            return []
        }
    }

    /// Without `--execute`: reports what the scrub (and the companion extraction) would do.
    private static func reportDryRun(source: String, plan: ScrubPlan, carryingCompanion: Bool) throws {
        let result = try Scrubber.dryRun(source: source, plan: plan)
        show(result)
        if carryingCompanion {
            let carried = try Scrubber.extractDryRun(source: source, plan: ScrubPlan.companion, stripPrefix: "project/")
            print("companion: \(carried.summary.written.commits) of \(carried.summary.read.commits) commits touch companion content; "
                + "\(carried.report.commitsPruned) touch only code and would not be carried")
        }
        print("dry run: nothing was written. Re-run with --execute to create the repository at --into.")
    }

    /// Carries the companion content into its own repository at `companion`, and verifies it.
    private func extractCompanion(from source: String, into companion: String) throws {
        let carried = try Scrubber.extract(source: source, into: companion, plan: ScrubPlan.companion, stripPrefix: "project/", workingTree: true)
        print("companion: \(carried.summary.written.commits) commits carried, \(carried.report.commitsPruned) touching only code left out")
        let check = ScrubVerifier.verifyExtraction(
            source: source, destination: companion + "/.git", plan: ScrubPlan.companion, stripPrefix: "project/", report: carried.report)
        for item in check.checks { print("\(item.passed ? "ok  " : "FAIL") companion \(item.name): \(item.detail)") }
        guard check.passed else { throw fail("the companion extraction did not verify: do not adopt it") }
        print("companion written to \(companion). It is a local repository with no remote: publish it privately yourself.")
    }

    private func fail(_ message: String) -> ExitCode {
        print("error: disclosure scrub: \(message)")
        return ExitCode(1)
    }

    /// `Name <address>`.
    static func parse(_ text: String) -> ScrubIdentity? {
        guard let open = text.lastIndex(of: "<"), let close = text.lastIndex(of: ">"), open < close else { return nil }
        let name = text[..<open].trimmingCharacters(in: .whitespaces)
        let email = text[text.index(after: open)..<close].trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, email.contains("@") else { return nil }
        return ScrubIdentity(name: name, email: email)
    }

    private static func show(_ result: ScrubResult) {
        let read = result.summary.read
        let written = result.summary.written
        let report = result.report
        print("""
            read \(read.commits) commits, \(read.tags) tags, \(read.blobs) blobs; wrote \(written.commits) commits, \(written.tags) tags, \(written.blobs) blobs
            removed: \(report.changesDropped) file changes, \(report.commitsPruned) commits that became empty, \(report.refsDropped) tags with nothing to point at, \
            \(report.mergesCollapsed) merges collapsed
            rewritten: \(report.trailersStripped) trailers, \(report.identitiesRewritten) identities, \
            \(report.replacements.values.reduce(0, +)) mapped names across \(report.replacements.count) terms
            left: \(report.neighboursLeft.values.reduce(0, +)) occurrences that are part of a longer name, \
            \(report.blobsSkippedBinary) binary blobs not searched, \(report.messagesSkipped) messages not valid UTF-8
            """)
        if report.blobsSkippedLarge > 0 {
            print("WARNING: \(report.blobsSkippedLarge) blobs over the size cap were not searched: this scrub is not complete")
        }
    }
}
