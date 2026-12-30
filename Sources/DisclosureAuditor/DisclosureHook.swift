import Foundation
import QualityGateCore

/// What the hooks scan: the commit message and the staged diff. Pure over their inputs, so a test needs no hook.
public enum HookScan {

    /// The text of a message that is the author's: git's editor template (everything from `# Please enter the commit
    /// message`) and a scissors section are not part of the commit.
    static func authored(_ message: String) -> [Substring] {
        var out: [Substring] = []
        for line in message.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            if line.hasPrefix("# Please enter the commit message") || line.hasPrefix("# ------------------------ >8") { break }
            out.append(line)
        }
        return out
    }

    /// The address inside `Name <address> time zone`, or `nil` for anything else.
    static func address(inIdentity identity: String?) -> String? {
        guard let identity, let open = identity.lastIndex(of: "<"), let close = identity.lastIndex(of: ">"), open < close
        else { return nil }
        return String(identity[identity.index(after: open)..<close])
    }

    /// Findings in a commit about to be made: forbidden trailers, an address that is not a no-reply address, and
    /// anything the matcher finds in the message itself. Carries no text.
    public static func commitMessage(
        _ message: String, author: String?, committer: String?, forbidden: [String], matcher: LineMatcher
    ) -> [DisclosureFinding] {
        let lines = authored(message)
        var findings = forbiddenTrailers(in: lines, forbidden: forbidden)
        var seen = Set<String>()
        for identity in [author, committer] {
            guard let email = address(inIdentity: identity), !StructuralRules.isNoReply(email), seen.insert(email.lowercased()).inserted
            else { continue }
            findings.append(DisclosureFinding(.committer))
        }
        for (index, line) in lines.enumerated() {
            for hit in matcher.classify(String(line)) {
                findings.append(DisclosureFinding(
                    hit.disclosureClass, line: index + 1, termOrdinal: hit.termOrdinal, derivedSource: hit.derivedSource))
            }
        }
        return findings
    }

    /// A finding for each line of the trailer block that carries a forbidden key.
    private static func forbiddenTrailers(in lines: [Substring], forbidden: [String]) -> [DisclosureFinding] {
        let forbiddenKeys = Set(forbidden.map { $0.lowercased() })
        guard !forbiddenKeys.isEmpty else { return [] }
        let text = lines.joined(separator: "\n")
        let carried = Set(StructuralRules.trailerKeys(in: text)).intersection(forbiddenKeys)
        guard !carried.isEmpty, let last = lastParagraphStart(lines) else { return [] }
        var findings: [DisclosureFinding] = []
        for index in last..<lines.count {
            guard let colon = lines[index].firstIndex(of: ":") else { continue }
            if carried.contains(lines[index][lines[index].startIndex..<colon].lowercased()) {
                findings.append(DisclosureFinding(.trailer, line: index + 1))
            }
        }
        return findings
    }

    /// Index of the first line of the last paragraph (the trailer block), or `nil` for a one-paragraph message.
    private static func lastParagraphStart(_ lines: [Substring]) -> Int? {
        var end = lines.count
        while end > 0, lines[end - 1].trimmingCharacters(in: .whitespaces).isEmpty { end -= 1 }
        var start = end
        while start > 0, !lines[start - 1].trimmingCharacters(in: .whitespaces).isEmpty { start -= 1 }
        return start > 0 ? start : nil
    }

    /// Findings in what the next commit would add: the added lines of the staged diff, and companion content staged.
    public static func staged(repository: GitRepository, matcher: LineMatcher, allowed: Set<String>) -> TreeScanner.Result? {
        guard let changes = repository.stagedChanges() else { return nil }
        var result = TreeScanner.Result()
        var companion = Set<String>()
        for path in changes.paths where StructuralRules.isCompanionContent(path: path) {
            companion.insert(path)
            result.findings.append(DisclosureFinding(.companionContent, path: path))
        }
        var files = Set<String>()
        for added in changes.lines where !companion.contains(added.path) && !allowed.contains(added.path) {
            files.insert(added.path)
            let classified = matcher.classify(added.text, path: added.path, previous: added.previous)
            if let reason = classified.justified {
                result.justified.append(TreeScanner.JustifiedAddress(path: added.path, line: added.line, reason: reason))
            }
            for hit in classified.hits {
                result.findings.append(DisclosureFinding(
                    hit.disclosureClass, path: added.path, line: added.line, termOrdinal: hit.termOrdinal,
                    derivedSource: hit.derivedSource))
            }
        }
        result.filesScanned = files.count
        return result
    }
}

/// What a hook says and whether the commit may go ahead.
public struct HookOutcome: Sendable {
    /// 0 lets the commit through; 1 refuses it.
    public let exitCode: Int32
    /// What to print. Empty when the repository has the checker off.
    public let diagnostics: [Diagnostic]
}

/// The pre-commit and commit-msg entry points: the same matcher the gate uses, applied to what a commit would add.
public enum DisclosureHook {

    /// The matcher and the coverage notes for a repository, as the gate's checker builds them.
    struct Context {
        let matcher: LineMatcher
        let notes: [String]
    }

    static func context(settings: DisclosureConfig, root: String, machine: any MachineIdentity, environment: [String: String]) -> Context {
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
        return Context(matcher: LineMatcher(derived: derived, terms: terms), notes: notes)
    }

    private static func outcome(
        findings: [DisclosureFinding], settings: DisclosureConfig, scope: String, notes: [String], placePrefix: String?
    ) -> HookOutcome {
        let severity: Diagnostic.Severity = settings.enforcement == .enforce ? .error : .warning
        var diagnostics = findings.map { finding -> Diagnostic in
            let message = DisclosureChecker.message(for: finding)
            return Diagnostic(
                severity: severity, message: placePrefix.map { "\($0)\(finding.line.map { " line \($0)" } ?? ""): \(message)" } ?? message,
                filePath: finding.path, lineNumber: finding.line, ruleId: finding.disclosureClass.ruleId,
                suggestedFix: DisclosureChecker.remedy(for: finding.disclosureClass))
        }
        diagnostics.append(Diagnostic(
            severity: .note, message: "level \(settings.enforcement.rawValue); scope: \(scope); " + notes.joined(separator: "; "),
            ruleId: "disclosure.coverage"))
        return HookOutcome(exitCode: findings.isEmpty || settings.enforcement != .enforce ? 0 : 1, diagnostics: diagnostics)
    }

    /// The pre-commit hook: what the staged diff would add.
    public static func staged(
        configuration: Configuration, machine: any MachineIdentity, environment: [String: String],
        gitEnvironment: [String: String] = [:]
    ) -> HookOutcome {
        let settings = configuration.disclosure
        guard settings.enforcement != .off else { return HookOutcome(exitCode: 0, diagnostics: []) }
        let root = configuration.resolvedProjectRoot.path
        let context = context(settings: settings, root: root, machine: machine, environment: environment)
        guard let scan = HookScan.staged(
            repository: GitRepository(root: root, environment: gitEnvironment), matcher: context.matcher,
            allowed: Set(settings.allow.map(\.path)))
        else {
            // Could not read the staged diff. Enforcing, that is a refusal: a hook that could not look did not look.
            let unreadable = Diagnostic(
                severity: settings.enforcement == .enforce ? .error : .warning,
                message: "the staged changes could not be read, so they were not checked", ruleId: "disclosure.coverage")
            return HookOutcome(exitCode: settings.enforcement == .enforce ? 1 : 0, diagnostics: [unreadable])
        }
        return outcome(
            findings: scan.findings, settings: settings, scope: "staged changes only (\(scan.filesScanned) files)",
            notes: context.notes, placePrefix: nil)
    }

    /// The commit-msg hook: the message and the identities the commit will be made under.
    public static func commitMessage(
        _ message: String, author: String?, committer: String?, configuration: Configuration,
        machine: any MachineIdentity, environment: [String: String]
    ) -> HookOutcome {
        let settings = configuration.disclosure
        guard settings.enforcement != .off else { return HookOutcome(exitCode: 0, diagnostics: []) }
        let context = context(
            settings: settings, root: configuration.resolvedProjectRoot.path, machine: machine, environment: environment)
        let findings = HookScan.commitMessage(
            message, author: author, committer: committer, forbidden: settings.forbiddenTrailers, matcher: context.matcher)
        return outcome(
            findings: findings, settings: settings, scope: "commit message and identities", notes: context.notes,
            placePrefix: "commit message")
    }
}
