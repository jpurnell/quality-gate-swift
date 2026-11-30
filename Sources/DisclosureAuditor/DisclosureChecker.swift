import Foundation
import QualityGateCore
import QualityGateLogging

/// Finds what a repository could not publish: companion content, private addresses and host names, values that
/// identify this machine's owner, and terms from a list kept outside the repository.
///
/// A finding names a class and a place and **never the match**: `DisclosureFinding` has no field that could hold it.
///
/// ## Rules
///
/// | Rule ID | What it flags |
/// |---|---|
/// | `disclosure.companion-content` | a tracked `project/`, `HANDOFF.md`, `MIGRATION_REPORT.md`, `CLAUDE.local.md`, `.claude/settings.local.json` |
/// | `disclosure.private-address` | an RFC 1918, tailnet or link-local address in a tracked text file |
/// | `local-hostname` (under `disclosure.`) | a `.local` host name |
/// | `disclosure.derived` | this machine's account, hosts or committing identities in a tracked file |
/// | `disclosure.term` | a term from the owner's terms file |
///
/// Severity follows `disclosure.enforcement`: `off` (the default) does not run, `advisory` warns, `enforce` fails.
/// `quality-gate disclosure --flip-readiness` is the whole-history question; this checker reads the working tree.
public struct DisclosureChecker: QualityChecker, Sendable {

    private static let logger = Logger(subsystem: "com.quality-gate", category: "DisclosureChecker")

    /// Unique identifier for this checker.
    public let id = "disclosure"

    /// Human-readable name for display.
    public let name = "Disclosure"

    /// One sentence: what this checker finds.
    public let summary = "Companion content, private addresses, host names and owner identity in tracked files"

    /// The README section this checker is documented under.
    public let category = CheckerCategory.safetySecurity

    /// What this checker's findings are about.
    public let kind = CheckerKind.code

    /// What this checker leaves behind.
    public let effect = CheckerEffect.readOnly

    /// Reads files and git history; runs none of the project's code.
    public let executesProjectCode = false

    private let machine: any MachineIdentity
    private let environment: [String: String]

    /// Creates the checker over the live machine.
    public init() {
        self.machine = LiveMachine()
        self.environment = ProcessInfo.processInfo.environment
    }

    /// Creates the checker over a supplied machine and environment, for tests.
    public init(machine: any MachineIdentity, environment: [String: String]) {
        self.machine = machine
        self.environment = environment
    }

    /// Runs the tracked-file scan at the configured level.
    public func check(configuration: Configuration) async throws -> CheckResult {
        let clock = ContinuousClock()
        let start = clock.now
        let settings = configuration.disclosure
        let root = configuration.resolvedProjectRoot.path

        guard settings.enforcement != .off else {
            return CheckResult(
                checkerId: id, status: .skipped,
                diagnostics: [Diagnostic(
                    severity: .note,
                    message: "disclosure is off for this repository (disclosure.enforcement). `quality-gate disclosure --flip-readiness` still answers on request.",
                    ruleId: "disclosure.coverage")],
                duration: clock.now - start)
        }

        let repository = GitRepository(root: root)
        guard repository.isRepository, repository.hasCommits else {
            return CheckResult(
                checkerId: id, status: .skipped,
                diagnostics: [Diagnostic(severity: .note, message: "not a git repository with commits: nothing tracked to scan", ruleId: "disclosure.coverage")],
                duration: clock.now - start)
        }

        let derived = DerivedTerms.build(machine: machine, repository: root, sources: settings.derive)
        var notes: [String] = []
        let terms: TermsFile?
        switch TermsFile.resolve(configuration: settings.termsPath, projectRoot: root, environment: environment, home: NSHomeDirectory()) {
        case .success(let (file, origin)):
            terms = file
            notes.append("terms: \(file.terms.count) from \(origin.rawValue)")
        case .failure(let unavailable):
            terms = nil
            notes.append("terms: skipped, \(unavailable.reason)")
        }
        notes.append(derived.present.isEmpty
            ? "derived: not present (no source could be consulted here)"
            : "derived: " + derived.present.map(\.rawValue).joined(separator: ", "))
        for (source, why) in derived.absent.sorted(by: { $0.key.rawValue < $1.key.rawValue }) { notes.append("derived:\(source.rawValue): \(why)") }

        guard let scan = TreeScanner.scan(
            repository: repository, matcher: LineMatcher(derived: derived, terms: terms), allowed: Set(settings.allow.map(\.path)))
        else {
            return CheckResult(
                checkerId: id, status: .skipped,
                diagnostics: [Diagnostic(severity: .note, message: "tracked files could not be listed", ruleId: "disclosure.coverage")],
                duration: clock.now - start)
        }

        let severity: Diagnostic.Severity = settings.enforcement == .enforce ? .error : .warning
        var diagnostics = scan.findings.map { finding in
            Diagnostic(
                severity: severity, message: Self.message(for: finding), filePath: finding.path, lineNumber: finding.line,
                ruleId: finding.disclosureClass.ruleId, suggestedFix: Self.remedy(for: finding.disclosureClass))
        }
        for entry in settings.allow {
            diagnostics.append(Diagnostic(
                severity: .note, message: "allow entry in use for \(entry.path): \(entry.reason)", filePath: entry.path,
                ruleId: "disclosure.allow"))
        }
        notes.append("scope: working tree only (\(scan.filesScanned) files read, \(scan.filesSkipped) skipped); history is `disclosure --flip-readiness`")
        diagnostics.append(Diagnostic(
            severity: .note, message: "level \(settings.enforcement.rawValue); " + notes.joined(separator: "; "),
            ruleId: "disclosure.coverage"))

        let status: CheckResult.Status
        if scan.findings.isEmpty { status = .passed } else { status = settings.enforcement == .enforce ? .failed : .warning }
        Self.logger.info("disclosure: \(scan.findings.count, privacy: .public) findings at level \(settings.enforcement.rawValue, privacy: .public)")
        return CheckResult(checkerId: id, status: status, diagnostics: diagnostics, duration: clock.now - start)
    }

    /// A finding's message. Class and place; never what matched.
    static func message(for finding: DisclosureFinding) -> String {
        switch finding.disclosureClass {
        case .companionContent: "tracked companion content belongs in the <name>-project repository"
        case .privateAddress: "a private, tailnet or link-local address"
        case .localHostname: "a *.local host name"
        case .derived: "a value that identifies this machine's owner (\(finding.derivedSource ?? "derived"))"
        case .term: "matches a configured sensitive term (#\(finding.termOrdinal ?? 0))"
        case .committer: "a commit address that is not a no-reply address"
        case .trailer: "a forbidden commit trailer"
        }
    }

    static func remedy(for klass: DisclosureClass) -> String {
        switch klass {
        case .companionContent: "Move it to the companion repository and git-ignore project/."
        case .privateAddress: "Use a reserved documentation address (192.0.2.0/24, 198.51.100.0/24, 203.0.113.0/24)."
        case .localHostname: "Use example.org, or move the deployment note to an ops repository."
        case .derived, .term: "Remove it, or move the file to the companion repository. There is no --fix: a person decides."
        case .committer, .trailer: "Rewrite the commit message or use a no-reply address."
        }
    }
}
