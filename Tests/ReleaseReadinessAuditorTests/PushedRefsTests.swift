import Foundation
import Testing
@testable import QualityGateCore
@testable import ReleaseReadinessAuditor

/// Recognising a push boundary from the ref list git already hands the hook.
///
/// This parser decides whether a run may fail the gate on ref state, so its job is as much to
/// *refuse* input as to read it: everything that is not unmistakably git's `pre-push` format
/// leaves the run advisory.
@Suite("Pushed Refs")
struct PushedRefsTests {

    @Test("Git's pre-push format parses into refs")
    func parsesPrePushFormat() throws {
        let refs = try #require(PushedRefs.parse("""
        refs/heads/main aaaa111 refs/heads/main bbbb222
        refs/tags/v0.1.1 cccc333 refs/tags/v0.1.1 0000000000000000000000000000000000000000
        """))

        #expect(refs.count == 2)
        #expect(refs[0].localRef == "refs/heads/main")
        #expect(refs[1].tagName == "v0.1.1")
        #expect(refs[0].tagName == nil)
    }

    @Test("A deleted ref is recognised by its all-zero local sha")
    func deletionIsRecognised() throws {
        let refs = try #require(PushedRefs.parse(
            "refs/tags/v0.1.1 0000000000000000000000000000000000000000 refs/tags/v0.1.1 cccc333"))

        #expect(refs[0].isDeletion)
    }

    @Test("Empty input is not a push boundary")
    func emptyIsNotABoundary() {
        #expect(PushedRefs.parse("") == nil)
        #expect(PushedRefs.parse("\n  \n") == nil)
    }

    @Test("Anything that is not the ref format is refused outright")
    func foreignInputIsRefused() {
        // The reason this is strict: a run that mistakes piped YAML, a here-doc, or a CI log
        // for a ref list would start failing the gate on ref state in contexts that never
        // opted into it. One bad line rejects the whole input rather than being skipped.
        #expect(PushedRefs.parse("hello world") == nil)
        #expect(PushedRefs.parse("excludePatterns:\n  - Tests/**") == nil)
        #expect(PushedRefs.parse("refs/heads/main aaa refs/heads/main") == nil)
        #expect(PushedRefs.parse("""
        refs/heads/main aaaa111 refs/heads/main bbbb222
        not a ref line at all
        """) == nil)
    }

    @Test("A ref that does not start with refs/ is not git's format")
    func nonRefsPrefixIsRefused() {
        #expect(PushedRefs.parse("main aaaa111 main bbbb222") == nil)
    }

    @Test("The local side is whatever was typed: HEAD, a revision expression, or (delete)")
    func localSideNeedNotBeARefName() throws {
        // `git push origin HEAD:refs/heads/main refs/tags/0.7.0` — the only way to release from a
        // linked worktree, which cannot check out `main` — reaches the hook exactly like this.
        // Git resolves the *remote* side to a full ref name and passes the local side through.
        let zero = String(repeating: "0", count: 40)
        let head = String(repeating: "a", count: 40)
        let refs = try #require(PushedRefs.parse("""
        HEAD \(head) refs/heads/main \(String(repeating: "b", count: 40))
        refs/tags/0.7.0 \(head) refs/tags/0.7.0 \(zero)
        HEAD~1 \(String(repeating: "c", count: 40)) refs/heads/previous \(zero)
        (delete) \(zero) refs/tags/0.1.0 \(String(repeating: "d", count: 40))
        """))

        #expect(refs.count == 4)
        #expect(refs[0].localRef == "HEAD")
        #expect(refs[0].tagName == nil)
        #expect(refs[1].tagName == "0.7.0")
        #expect(refs[3].isDeletion)
    }

    @Test("A tag is named by the ref it becomes on the remote")
    func tagIsNamedByItsRemoteRef() throws {
        // `git push origin HEAD:refs/tags/0.7.0` publishes a tag whose local side is not a tag.
        let refs = try #require(PushedRefs.parse(
            "HEAD \(String(repeating: "a", count: 40)) refs/tags/0.7.0 \(String(repeating: "0", count: 40))"))

        #expect(refs[0].tagName == "0.7.0")
    }

    @Test("Four words are not a ref list unless the remote side is a ref and both ids are hex")
    func fourFieldsAreNotEnough() {
        #expect(PushedRefs.parse("HEAD is now at 9e71887a") == nil)
        #expect(PushedRefs.parse("HEAD aaaa111 main bbbb222") == nil)
        #expect(PushedRefs.parse("HEAD notahash refs/heads/main bbbb222") == nil)
        #expect(PushedRefs.parse("HEAD aaaa111 refs/heads/main notahash") == nil)
        #expect(PushedRefs.parse("refs/heads/main aaaa111 refs/heads/main zzzz999") == nil)
    }

    @Test("A terminal is never read, so a manual run cannot hang waiting for EOF")
    func terminalIsNeverRead() {
        #expect(PushedRefs.fromStandardInput(isTerminal: true) == nil)
    }
}
