import Foundation
import Testing
import ProcessKernel
@testable import DisclosureAuditor

@Suite("disclosure scrub: trailers and identities")
struct ScrubMessageTests {

    private let keys: Set<String> = ["claude-session", "co-authored-by"]
    private let noreply = ScrubIdentity(name: "Owner", email: "owner@users.noreply.github.com")

    // MARK: trailers

    @Test("forbidden trailers are removed whatever their case; Signed-off-by and the rest stay")
    func stripsForbiddenKeepsOthers() {
        let message = "feat: x\n\nbody\n\nSigned-off-by: A <a@users.noreply.github.com>\nco-authored-by: B <b@x.y>\nClaude-Session: https://example.org/s\n"
        let result = StructuralRules.strippingTrailers(from: message, keys: keys)
        #expect(result.message == "feat: x\n\nbody\n\nSigned-off-by: A <a@users.noreply.github.com>\n")
        #expect(result.removed == 2)
    }

    @Test("a body line that merely looks like a trailer, above the last paragraph, is not touched")
    func bodyIsNotATrailer() {
        let message = "fix: y\n\nClaude-Session: quoted in the body\n\nSigned-off-by: A <a@b.c>\n"
        #expect(StructuralRules.strippingTrailers(from: message, keys: keys).message == message)
    }

    @Test("when the trailer block empties, so does the blank line before it, and the message still ends in one newline")
    func blockEmpties() {
        let message = "feat: z\n\nbody text\n\nClaude-Session: https://example.org/s\nCo-Authored-By: C <c@d.e>\n"
        let result = StructuralRules.strippingTrailers(from: message, keys: keys)
        #expect(result.message == "feat: z\n\nbody text\n")
        #expect(result.removed == 2)
    }

    @Test("a one-paragraph message is a subject, not a trailer block, and is left alone")
    func subjectOnly() {
        let message = "Claude-Session: this is a subject\n"
        #expect(StructuralRules.strippingTrailers(from: message, keys: keys) == (message, 0))
    }

    @Test("a message with no trailing newline keeps having none")
    func noTrailingNewline() {
        let result = StructuralRules.strippingTrailers(from: "feat: a\n\nbody\n\nSigned-off-by: A <a@b.c>\nClaude-Session: s", keys: keys)
        #expect(result.message == "feat: a\n\nbody\n\nSigned-off-by: A <a@b.c>")
    }

    @Test("a folded trailer's continuation lines go with it")
    func continuation() {
        let message = "feat: a\n\nbody\n\nCo-Authored-By: A\n  <a@b.c>\nSigned-off-by: S <s@users.noreply.github.com>\n"
        #expect(StructuralRules.strippingTrailers(from: message, keys: keys).message == "feat: a\n\nbody\n\nSigned-off-by: S <s@users.noreply.github.com>\n")
    }

    @Test("a CRLF message loses the trailer and keeps its CRLFs")
    func crlf() {
        let message = "feat: a\r\n\r\nbody\r\n\r\nSigned-off-by: A <a@b.c>\r\nClaude-Session: s\r\n"
        let result = StructuralRules.strippingTrailers(from: message, keys: keys)
        #expect(result.message == "feat: a\r\n\r\nbody\r\n\r\nSigned-off-by: A <a@b.c>\r\n")
        #expect(result.removed == 1)
    }

    @Test("nothing forbidden means the message comes back byte-for-byte")
    func untouched() {
        let message = "feat: a\n\nbody\n\nSigned-off-by: A <a@b.c>\n"
        #expect(StructuralRules.strippingTrailers(from: message, keys: keys) == (message, 0))
        #expect(StructuralRules.strippingTrailers(from: message, keys: []) == (message, 0))
    }

    // MARK: identities

    private func rewritten(_ ident: String, _ plan: ScrubPlan) -> String? {
        plan.rewrite(identity: Array(ident.utf8)).map { String(decoding: $0, as: UTF8.self) }
    }

    @Test("an address is replaced; the timestamp and zone are kept")
    func identityKeepsTime() {
        let plan = ScrubPlan(fallbackIdentity: noreply)
        #expect(rewritten("Real Name <real@private.example> 1700000000 +0100", plan) == "Owner <owner@users.noreply.github.com> 1700000000 +0100")
    }

    @Test("a no-reply address is left alone, and an exact mapping beats the fallback")
    func identityRules() {
        let mapped = ScrubIdentity(name: "Mapped", email: "mapped@users.noreply.github.com")
        let plan = ScrubPlan(identityMap: ["old@private.example": mapped], fallbackIdentity: noreply)
        #expect(rewritten("A <a@users.noreply.github.com> 1 +0000", plan) == nil)
        #expect(rewritten("Old <OLD@private.example> 1 +0000", plan) == "Mapped <mapped@users.noreply.github.com> 1 +0000")
        #expect(rewritten("Other <other@private.example> 1 +0000", plan) == "Owner <owner@users.noreply.github.com> 1 +0000")
    }

    @Test("without a map or fallback nothing is rewritten, and an unparsable identity is left, not mangled")
    func identityUntouched() {
        #expect(rewritten("Real <real@private.example> 1 +0000", ScrubPlan()) == nil)
        #expect(rewritten("no angle brackets 1 +0000", ScrubPlan(fallbackIdentity: noreply)) == nil)
    }

    // MARK: the transform

    @Test("a commit's message, author and committer are rewritten together and counted")
    func transformRewrites() throws {
        let plan = ScrubPlan(stripTrailers: ["Claude-Session"], fallbackIdentity: noreply)
        let t = ScrubTransform(plan: plan)
        let commit = FastExportCommit(
            ref: "refs/heads/main", mark: ":1", author: Array("A <a@private.example> 1 +0000".utf8),
            committer: Array("A <a@private.example> 1 +0000".utf8), message: Array("feat: a\n\nbody\n\nClaude-Session: s\n".utf8))
        guard case .commit(let out) = try t.apply(.commit(commit)).first else { Issue.record("expected a commit"); return }
        #expect(String(decoding: out.message, as: UTF8.self) == "feat: a\n\nbody\n")
        guard let author = out.author else { Issue.record("the author was lost"); return }
        #expect(String(decoding: author, as: UTF8.self) == "Owner <owner@users.noreply.github.com> 1 +0000")
        #expect(String(decoding: out.committer, as: UTF8.self) == "Owner <owner@users.noreply.github.com> 1 +0000")
        #expect(t.report.trailersStripped == 1)
        #expect(t.report.identitiesRewritten == 2)
    }

    @Test("a message that is not valid UTF-8 is left exactly as it is, and counted as skipped")
    func invalidMessageSkipped() throws {
        let t = ScrubTransform(plan: ScrubPlan(stripTrailers: ["Claude-Session"]))
        let bytes: [UInt8] = [0x66, 0x0A, 0x0A, 0xFF, 0xFE, 0x0A, 0x0A, 0x43, 0x6C]
        let commit = FastExportCommit(ref: "refs/heads/main", mark: ":1", committer: Array("A <a@b.c> 1 +0000".utf8), message: bytes)
        guard case .commit(let out) = try t.apply(.commit(commit)).first else { Issue.record("expected a commit"); return }
        #expect(out.message == bytes)
        #expect(t.report.messagesSkipped == 1)
    }

    // MARK: against real git

    @Test("trailers and private addresses are gone from every commit; trees, counts and shape are untouched; a second pass changes nothing")
    func endToEnd() throws {
        let f = try Fixture(name: "msgs")
        try f.write("a.txt", "one\n")
        try f.commit("feat: one\n\nbody\n\nClaude-Session: https://example.org/s1\nCo-Authored-By: Bot <bot@example.com>", email: "me@private.example")
        try f.write("a.txt", "two\n")
        try f.commit("feat: two\n\nSigned-off-by: Me <me@users.noreply.github.com>", email: "me@private.example")
        try f.run(["tag", "-a", "v1", "-m", "release\n\nClaude-Session: https://example.org/s2"])
        let plan = ScrubPlan(stripTrailers: ["Claude-Session", "Co-Authored-By"], fallbackIdentity: noreply)
        let into = f.parent + "/clean.git"
        let result = try Scrubber.scrub(source: f.root, into: into, plan: plan)

        func out(_ root: String, _ args: [String]) throws -> String {
            try ProcessRunner.run("/usr/bin/git", arguments: ["-C", root] + args, environment: Subprocess.scrubbedEnvironment(), timeout: 60)
                .stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let everything = try out(into, ["log", "--all", "--format=%B%n%ae%n%ce"]) + (try out(into, ["cat-file", "-p", "v1"]))
        #expect(!everything.lowercased().contains("claude-session"))
        #expect(!everything.lowercased().contains("co-authored-by"))
        #expect(!everything.contains("private.example"))
        #expect(everything.contains("Signed-off-by: Me <me@users.noreply.github.com>"))
        #expect(try out(into, ["rev-parse", "main^{tree}"]) == (try out(f.root, ["rev-parse", "main^{tree}"])))
        #expect(try out(into, ["rev-list", "--all", "--count"]) == "2")
        #expect(result.report.trailersStripped == 3)
        #expect(result.report.identitiesRewritten == 4)

        // Idempotent: scrubbing the result again rewrites nothing.
        let again = try Scrubber.scrub(source: into, into: f.parent + "/clean2.git", plan: plan)
        #expect(again.report.trailersStripped == 0)
        #expect(again.report.identitiesRewritten == 0)
        #expect(try out(f.parent + "/clean2.git", ["for-each-ref"]) == (try out(into, ["for-each-ref"])))
    }
}
