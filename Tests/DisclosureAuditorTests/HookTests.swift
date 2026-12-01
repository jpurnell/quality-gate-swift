import Foundation
import Testing
import QualityGateCore
@testable import DisclosureAuditor

@Suite("disclosure: the commit-message and staged paths the hooks call")
struct HookTests {

    private let plain = LineMatcher(derived: .none, terms: nil)

    private func settings(
        _ level: DisclosureConfig.Enforcement, allow: [DisclosureConfig.Allow] = []
    ) throws -> DisclosureConfig {
        try DisclosureConfig(enforcement: level, allow: allow)
    }

    private func configuration(_ f: Fixture, _ level: DisclosureConfig.Enforcement, allow: [DisclosureConfig.Allow] = []) throws -> Configuration {
        var configuration = Configuration()
        configuration.projectRoot = URL(fileURLWithPath: f.root)
        configuration.disclosure = try settings(level, allow: allow)
        return configuration
    }

    // MARK: the message

    @Test("Claude-Session and Co-Authored-By trailers are found, wherever in the block, whatever the case")
    func trailers() {
        let message = "feat: x\n\nbody\n\nSigned-off-by: A <a@users.noreply.github.com>\nco-authored-by: B <b@users.noreply.github.com>\nClaude-Session: https://example.org/s\n"
        let found = HookScan.commitMessage(message, author: nil, committer: nil, forbidden: ["Claude-Session", "Co-Authored-By"], matcher: plain)
        #expect(found.filter { $0.disclosureClass == .trailer }.map(\.line) == [6, 7])
    }

    @Test("a message with neither trailer is accepted; Signed-off-by is not forbidden")
    func cleanMessage() {
        let found = HookScan.commitMessage("fix: y\n\nSigned-off-by: A <a@users.noreply.github.com>\n", author: nil, committer: nil,
                                           forbidden: ["Claude-Session", "Co-Authored-By"], matcher: plain)
        #expect(found.isEmpty)
    }

    @Test("the forbidden list is configuration: a repository can add a key")
    func customKey() {
        let found = HookScan.commitMessage("fix\n\nReviewed-by: someone\n", author: nil, committer: nil, forbidden: ["Reviewed-By"], matcher: plain)
        #expect(found.map(\.disclosureClass) == [.trailer])
    }

    @Test("an address that is not a no-reply address is a committer finding, once per address")
    func committer() {
        let found = HookScan.commitMessage(
            "fix", author: "Owner <owner@example.org> 1700000000 +0000", committer: "Owner <owner@example.org> 1700000000 +0000",
            forbidden: [], matcher: plain)
        #expect(found.map(\.disclosureClass) == [.committer])
    }

    @Test("a no-reply address is accepted")
    func noReply() {
        let found = HookScan.commitMessage(
            "fix", author: "O <1+o@users.noreply.github.com> 1 +0000", committer: "O <1+o@users.noreply.github.com> 1 +0000",
            forbidden: [], matcher: plain)
        #expect(found.isEmpty)
    }

    @Test("an identity that cannot be parsed is not a finding and is not a crash")
    func unparsableIdentity() {
        #expect(HookScan.commitMessage("fix", author: "garbage", committer: nil, forbidden: [], matcher: plain).isEmpty)
    }

    @Test("the editor's template is not part of the message, so a path in it is not scanned")
    func template() {
        // Justification: this fixture needs a literal private-range address to prove the disclosure rules detect it.
        let message = "fix\n\n# Please enter the commit message for your changes.\n# Changes to be committed:\n#\tmodified:   10.0.1.50.txt\n"
        #expect(HookScan.commitMessage(message, author: nil, committer: nil, forbidden: [], matcher: plain).isEmpty)
    }

    @Test("a private address in the message is a finding at its line")
    func addressInMessage() {
        // Justification: this fixture needs a literal private-range address to prove the disclosure rules detect it.
        let found = HookScan.commitMessage("fix\n\nthe box at 10.0.1.50 was down\n", author: nil, committer: nil, forbidden: [], matcher: plain)
        #expect(found.map(\.disclosureClass) == [.privateAddress])
        #expect(found.first?.line == 3)
    }

    @Test("a term in the message is reported by ordinal, never by value")
    func termInMessage() {
        let terms = TermsFile.parse("zorblax-secret")
        let found = HookScan.commitMessage("note zorblax-secret here", author: nil, committer: nil, forbidden: [],
                                           matcher: LineMatcher(derived: .none, terms: terms))
        #expect(found.first?.disclosureClass == .term)
        #expect(found.first?.termOrdinal == 1)
        let text = String(decoding: (try? JSONEncoder().encode(found)) ?? Data(), as: UTF8.self)
        #expect(!text.contains("zorblax"))
    }

    // MARK: the staged diff

    @Test("only what the commit would add is scanned: a staged line is a finding, a committed one is not")
    func stagedOnly() throws {
        let f = try Fixture()
        // Justification: this fixture needs a literal private-range address to prove the disclosure rules detect it.
        try f.write("Sources/Old.swift", "let a = \"10.0.1.50\"\n")
        try f.commit("old")
        // Justification: this fixture needs a literal private-range address to prove the disclosure rules detect it.
        try f.write("Sources/New.swift", "let ok = 1\nlet b = \"192.168.1.9\"\n")
        try f.run(["add", "Sources/New.swift"])
        // Justification: this fixture needs a literal private-range address to prove the disclosure rules detect it.
        try f.write("Sources/Unstaged.swift", "let c = \"10.9.9.9\"\n")
        let scan = try #require(HookScan.staged(repository: GitRepository(root: f.root), matcher: plain, allowed: []))
        #expect(scan.findings.map(\.path) == ["Sources/New.swift"])
        #expect(scan.findings.map(\.line) == [2])
    }

    @Test("a line added in the middle of an existing file is reported at its new line number")
    func hunkLineNumber() throws {
        let f = try Fixture()
        try f.write("a.txt", "one\ntwo\nthree\nfour\n")
        try f.commit("a")
        // Justification: this fixture needs a literal private-range address to prove the disclosure rules detect it.
        try f.write("a.txt", "one\ntwo\nhost 10.1.2.3\nthree\nfour\n")
        try f.run(["add", "a.txt"])
        let scan = try #require(HookScan.staged(repository: GitRepository(root: f.root), matcher: plain, allowed: []))
        #expect(scan.findings.map(\.line) == [3])
    }

    @Test("removing a finding is not a finding")
    func removal() throws {
        let f = try Fixture()
        // Justification: this fixture needs a literal private-range address to prove the disclosure rules detect it.
        try f.write("a.txt", "host 10.1.2.3\n")
        try f.commit("a")
        try f.write("a.txt", "host example.org\n")
        try f.run(["add", "a.txt"])
        let scan = try #require(HookScan.staged(repository: GitRepository(root: f.root), matcher: plain, allowed: []))
        #expect(scan.findings.isEmpty)
    }

    @Test("staging companion content is a finding without reading it")
    func stagedCompanion() throws {
        let f = try Fixture()
        try f.write("README.md", "hi\n")
        try f.commit("a")
        try f.write("project/notes.md", "anything\n")
        try f.run(["add", "project/notes.md"])
        let scan = try #require(HookScan.staged(repository: GitRepository(root: f.root), matcher: plain, allowed: []))
        #expect(scan.findings.map(\.disclosureClass) == [.companionContent])
        #expect(scan.findings.first?.path == "project/notes.md")
    }

    @Test("an allowed path is not scanned")
    func stagedAllowed() throws {
        let f = try Fixture()
        try f.write("README.md", "hi\n")
        try f.commit("a")
        // Justification: this fixture needs a literal private-range address to prove the disclosure rules detect it.
        try f.write("Tests/Fixture.swift", "let a = \"10.0.1.50\"\n")
        try f.run(["add", "Tests/Fixture.swift"])
        let scan = try #require(HookScan.staged(repository: GitRepository(root: f.root), matcher: plain, allowed: ["Tests/Fixture.swift"]))
        #expect(scan.findings.isEmpty)
    }

    @Test("a repository with no commits yet can still be scanned")
    func firstCommit() throws {
        let f = try Fixture()
        // Justification: this fixture needs a literal private-range address to prove the disclosure rules detect it.
        try f.write("a.txt", "host 10.1.2.3\n")
        try f.run(["add", "a.txt"])
        let scan = try #require(HookScan.staged(repository: GitRepository(root: f.root), matcher: plain, allowed: []))
        #expect(scan.findings.map(\.disclosureClass) == [.privateAddress])
    }

    // MARK: the levels

    @Test("off: the hook says nothing and lets the commit through")
    func levelOff() throws {
        let f = try Fixture()
        // Justification: this fixture needs a literal private-range address to prove the disclosure rules detect it.
        try f.write("a.txt", "host 10.1.2.3\n")
        try f.run(["add", "a.txt"])
        let outcome = DisclosureHook.staged(configuration: try configuration(f, .off), machine: FakeMachine.blind, environment: [:])
        #expect(outcome.exitCode == 0)
        #expect(outcome.diagnostics.isEmpty)
    }

    @Test("advisory: the finding is a warning and the commit goes through")
    func levelAdvisory() throws {
        let f = try Fixture()
        // Justification: this fixture needs a literal private-range address to prove the disclosure rules detect it.
        try f.write("a.txt", "host 10.1.2.3\n")
        try f.run(["add", "a.txt"])
        let outcome = DisclosureHook.staged(configuration: try configuration(f, .advisory), machine: FakeMachine.blind, environment: [:])
        #expect(outcome.exitCode == 0)
        #expect(outcome.diagnostics.contains { $0.severity == .warning && $0.ruleId == "disclosure.private-address" && $0.lineNumber == 1 })
    }

    @Test("enforce: the same finding is an error and the commit is refused")
    func levelEnforce() throws {
        let f = try Fixture()
        // Justification: this fixture needs a literal private-range address to prove the disclosure rules detect it.
        try f.write("a.txt", "host 10.1.2.3\n")
        try f.run(["add", "a.txt"])
        let outcome = DisclosureHook.staged(configuration: try configuration(f, .enforce), machine: FakeMachine.blind, environment: [:])
        #expect(outcome.exitCode == 1)
        #expect(outcome.diagnostics.contains { $0.severity == .error && $0.ruleId == "disclosure.private-address" })
    }

    @Test("enforce with nothing found passes and still states what it could not consult")
    func enforceClean() throws {
        let f = try Fixture()
        try f.write("a.txt", "hello\n")
        try f.run(["add", "a.txt"])
        let outcome = DisclosureHook.staged(configuration: try configuration(f, .enforce), machine: FakeMachine.blind, environment: [:])
        #expect(outcome.exitCode == 0)
        let note = outcome.diagnostics.first { $0.ruleId == "disclosure.coverage" }?.message ?? ""
        #expect(note.contains("enforce"))
        #expect(note.contains("terms: skipped"))
        #expect(note.contains("derived: not present"))
    }

    @Test("the commit-message hook follows the same levels")
    func messageLevels() throws {
        let f = try Fixture()
        let message = "fix\n\nClaude-Session: https://example.org/s\n"
        let off = DisclosureHook.commitMessage(message, author: nil, committer: nil, configuration: try configuration(f, .off), machine: FakeMachine.blind, environment: [:])
        let advisory = DisclosureHook.commitMessage(message, author: nil, committer: nil, configuration: try configuration(f, .advisory), machine: FakeMachine.blind, environment: [:])
        let enforce = DisclosureHook.commitMessage(message, author: nil, committer: nil, configuration: try configuration(f, .enforce), machine: FakeMachine.blind, environment: [:])
        #expect(off.exitCode == 0 && off.diagnostics.isEmpty)
        #expect(advisory.exitCode == 0 && advisory.diagnostics.contains { $0.severity == .warning && $0.ruleId == "disclosure.trailer" })
        #expect(enforce.exitCode == 1 && enforce.diagnostics.contains { $0.severity == .error && $0.ruleId == "disclosure.trailer" })
    }

    @Test("a trailer list from configuration replaces the default")
    func configuredTrailers() throws {
        let f = try Fixture()
        var configuration = try configuration(f, .enforce)
        configuration.disclosure = try DisclosureConfig(enforcement: .enforce, forbiddenTrailers: ["Reviewed-By"])
        let ok = DisclosureHook.commitMessage("fix\n\nClaude-Session: x\n", author: nil, committer: nil, configuration: configuration, machine: FakeMachine.blind, environment: [:])
        let refused = DisclosureHook.commitMessage("fix\n\nReviewed-By: x\n", author: nil, committer: nil, configuration: configuration, machine: FakeMachine.blind, environment: [:])
        #expect(ok.exitCode == 0)
        #expect(refused.exitCode == 1)
    }

    @Test("leak: nothing a hook prints contains a planted term or the matched line")
    func hookLeak() throws {
        let f = try Fixture()
        // Justification: this fixture needs a literal private-range address to prove the disclosure rules detect it.
        try f.write("a.txt", "see zorblax-secret at 10.77.66.55\n")
        try f.run(["add", "a.txt"])
        let terms = try f.termsFile(["zorblax-secret"])
        var configuration = try configuration(f, .enforce)
        configuration.disclosure = try DisclosureConfig(enforcement: .enforce, termsPath: terms)
        let outcome = DisclosureHook.staged(configuration: configuration, machine: FakeMachine.blind, environment: [:])
        let printed = outcome.diagnostics.map { "\($0.message) \($0.suggestedFix ?? "") \($0.filePath ?? "")" }.joined(separator: "\n")
        #expect(outcome.exitCode == 1)
        #expect(printed.contains("#1"))
        #expect(!printed.contains("zorblax"))
        // Justification: this fixture needs a literal private-range address to prove the disclosure rules detect it.
        #expect(!printed.contains("10.77.66.55"))
    }

    // MARK: the git plumbing

    @Test("the staged read honours GIT_INDEX_FILE, because `git commit <paths>` stages into a temporary index")
    func temporaryIndex() throws {
        let f = try Fixture()
        try f.write("a.txt", "one\n")
        try f.commit("a")
        // Justification: this fixture needs a literal private-range address to prove the disclosure rules detect it.
        try f.write("a.txt", "one\nhost 10.1.2.3\n")
        // A second index that holds the change; the real index does not.
        let alternate = f.parent + "/alternate-index"
        try FileManager.default.copyItem(atPath: f.root + "/.git/index", toPath: alternate)
        let before = try f.runWithIndex(alternate, ["add", "a.txt"])
        _ = before
        let repository = GitRepository(root: f.root, environment: ["GIT_INDEX_FILE": alternate])
        let scan = try #require(HookScan.staged(repository: repository, matcher: plain, allowed: []))
        #expect(scan.findings.map(\.line) == [2])
        let plainScan = try #require(HookScan.staged(repository: GitRepository(root: f.root), matcher: plain, allowed: []))
        #expect(plainScan.findings.isEmpty)
    }

    @Test("pending identities come from git, honouring GIT_AUTHOR_EMAIL")
    func identities() throws {
        let f = try Fixture()
        let repository = GitRepository(root: f.root, environment: ["GIT_AUTHOR_EMAIL": "who@example.org"])
        let ident = repository.pendingIdentities()
        #expect(ident.author?.contains("<who@example.org>") == true)
        #expect(ident.committer?.contains("<tester@users.noreply.github.com>") == true)
    }
}
