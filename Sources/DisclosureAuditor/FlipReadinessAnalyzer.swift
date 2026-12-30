import Foundation
import QualityGateCore

/// Answers "could this repository be made public today, with its full history?"
public enum FlipReadinessAnalyzer {

    /// Everything one analysis learned.
    public struct Analysis: Sendable {
        /// The verdict and its coverage.
        public let readiness: FlipReadiness
        /// The tree findings, with places.
        public let treeFindings: [DisclosureFinding]
        /// The history scan, for the fleet's tiering.
        public let history: HistoryScanner.Result?
        /// Private addresses in the tree that a `// Justification:` comment excused; reported, not counted as findings.
        public let justifiedInTree: [TreeScanner.JustifiedAddress]
        /// Tree files read and not read.
        public let filesScanned: Int
        /// Commits no remote has seen, or `nil` when unknowable.
        public let unpushed: Set<String>?
        /// Why the repository could not be assessed at all, when it could not.
        public let unassessable: String?
    }

    /// Runs the tree and history scans and gives the verdict.
    ///
    /// The verdict is `notFlippable` when anything was found, `unknown` when nothing was found but a source could not be
    /// consulted (so absence of findings proves nothing), and `flippable` only when every source answered.
    public static func analyze(
        repository: GitRepository, configuration: DisclosureConfig, machine: any MachineIdentity,
        environment: [String: String] = ProcessInfo.processInfo.environment, home: String = NSHomeDirectory()
    ) -> Analysis {
        func unassessed(_ reason: String) -> Analysis {
            Analysis(
                readiness: FlipReadiness(
                    verdict: .unknown, commitsScanned: 0, sourcesPresent: [], sourcesAbsent: ["repository": reason],
                    tree: ClassCounts(), history: ClassCounts(), firstIntroduced: [:]),
                treeFindings: [], history: nil, justifiedInTree: [], filesScanned: 0, unpushed: nil, unassessable: reason)
        }
        guard repository.isRepository else { return unassessed("not a git repository") }
        guard repository.hasCommits else { return unassessed("no commits") }
        if repository.isShallow { return unassessed("shallow clone: history is incomplete") }

        var present: [String] = []
        var absent: [String: String] = [:]

        let derived = DerivedTerms.build(machine: machine, repository: repository.root, sources: configuration.derive)
        for source in derived.present { present.append("derived:" + source.rawValue) }
        for (source, why) in derived.absent { absent["derived:" + source.rawValue] = why }
        let derivedConsulted = !derived.present.isEmpty || configuration.derive.isEmpty
        if !derivedConsulted { absent["derived"] = "no derived source could be consulted" }

        let terms: TermsFile?
        switch TermsFile.resolve(configuration: configuration.termsPath, projectRoot: repository.root, environment: environment, home: home) {
        case .success(let (file, origin)):
            terms = file
            present.append("terms:" + origin.rawValue)
        case .failure(let unavailable):
            terms = nil
            absent["terms"] = unavailable.reason
        }

        let matcher = LineMatcher(derived: derived, terms: terms)
        let allowed = configuration.allow.map(\.path)
        guard let tree = TreeScanner.scan(repository: repository, matcher: matcher, allowed: Set(allowed)) else {
            return unassessed("tracked files could not be listed")
        }
        let history = HistoryScanner.scan(
            repository: repository, matcher: matcher, forbiddenTrailers: configuration.forbiddenTrailers, allowed: allowed)
        for what in history.incomplete { absent["history:" + what] = "git could not answer" }

        var treeCounts = ClassCounts()
        for finding in tree.findings { treeCounts.add(finding.disclosureClass) }

        let verdict: FlipReadiness.Verdict
        if !treeCounts.isEmpty || !history.counts.isEmpty {
            verdict = .notFlippable
        } else if absent.isEmpty {
            verdict = .flippable
        } else {
            verdict = .unknown
        }
        let readiness = FlipReadiness(
            verdict: verdict, commitsScanned: history.commitsScanned, sourcesPresent: present.sorted(),
            sourcesAbsent: absent, tree: treeCounts, history: history.counts, firstIntroduced: history.firstIntroduced)
        return Analysis(
            readiness: readiness, treeFindings: tree.findings, history: history, justifiedInTree: tree.justified, filesScanned: tree.filesScanned,
            unpushed: repository.unpushedCommits(), unassessable: nil)
    }

    private static func headline(_ verdict: FlipReadiness.Verdict) -> String {
        switch verdict {
        case .flippable: return "flippable today"
        case .notFlippable: return "NOT flippable today"
        case .unknown: return "UNKNOWN: could not tell"
        }
    }

    /// The report's line for one class, or `nil` when the class has no findings.
    private static func classLine(_ klass: DisclosureClass, readiness r: FlipReadiness) -> String? {
        let t = r.tree[klass], h = r.history[klass]
        guard t > 0 || h > 0 else { return nil }
        var detail = klass.livesInTree ? "\(t) in tree, \(h) commits" : "\(h) commits"
        if let first = r.firstIntroduced[klass.rawValue] { detail += "; first introduced in \(first)" }
        return "  \(klass.rawValue.padding(toLength: 18, withPad: " ", startingAt: 0)) \(detail)"
    }

    /// The report `--flip-readiness` prints. Names classes, counts and first-introducing commits; never a match.
    public static func render(_ analysis: Analysis, repository name: String, seconds: Double) -> String {
        let r = analysis.readiness
        var lines = ["\(name) — \(headline(r.verdict))"]
        if let why = analysis.unassessable {
            lines.append("  not assessed: \(why)")
            return lines.joined(separator: "\n")
        }
        lines.append("  history: \(r.commitsScanned) commits scanned (\(seconds.formatted(.number.precision(.fractionLength(1)))) s)")
        lines.append(contentsOf: DisclosureClass.allCases.compactMap { classLine($0, readiness: r) })
        if r.tree.isEmpty && r.history.isEmpty { lines.append("  no findings") }
        let justifiedHistory = analysis.history?.justifiedAddresses ?? 0
        if !analysis.justifiedInTree.isEmpty || justifiedHistory > 0 {
            lines.append("  private-address    justified under test, not counted above: \(analysis.justifiedInTree.count) in tree, \(justifiedHistory) added line(s) in history (`// Justification:` on the line above)")
        }
        for (source, why) in r.sourcesAbsent.sorted(by: { $0.key < $1.key }) {
            lines.append("  \(source.padding(toLength: 18, withPad: " ", startingAt: 0)) skipped: \(why)   ← coverage note, never silent")
        }
        if !r.sourcesPresent.isEmpty { lines.append("  consulted: " + r.sourcesPresent.joined(separator: ", ")) }
        if r.verdict == .notFlippable {
            lines.append("To become flippable: move companion content to <name>-project and rewrite history (rules/project_companion_repo.md, \"Migrating\"); `quality-gate disclosure scrub <repo> --into <path>` does the rewrite (a dry run unless `--execute`).")
        }
        return lines.joined(separator: "\n")
    }
}
