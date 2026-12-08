import Foundation
import Testing
@testable import QualityGateCore

/// A relative `corpusPath`, resolved from a linked worktree, against real git.
///
/// `consistency.corpusPath: ../corpus` is relative to the project root, and the
/// generated configuration always writes it that way. From a linked worktree at
/// `<repo>/.claude/worktrees/<name>` that is `<repo>/.claude/worktrees/corpus`,
/// which does not exist — so consistency compared nothing, and the telemetry writer created the
/// directory and filled it. The runs were missing from the corpus and a stray one was left in
/// three repositories.
///
/// A worktree is a second view of one repository. Its configuration was written for the main
/// checkout, so a relative path that finds nothing from the worktree is tried from there.
@Suite("CorpusLocation — linked worktrees")
struct LinkedWorktreeCorpusTests {

    private struct Fixture {
        /// Everything, removed afterwards.
        let base: URL
        /// The main checkout, `<base>/Demo`.
        let main: URL
        /// The corpus cloned beside it, `<base>/corpus`.
        let corpus: URL
    }

    private enum FixtureError: Error {
        case git(String)
    }

    private static let relative = "../corpus"

    private func git(_ arguments: [String], in directory: URL, home: URL) throws {
        let output = try ProcessRunner.run(
            "/usr/bin/git",
            arguments: ["-c", "user.name=t", "-c", "user.email=t@example.invalid", "-c", "commit.gpgsign=false"]
                + arguments,
            currentDirectory: directory.path,
            environment: ["PATH": "/usr/bin:/bin", "HOME": home.path],
            mergeStderr: true,
            timeout: 120)
        guard output.exitCode == 0 else {
            throw FixtureError.git("git \(arguments.joined(separator: " ")): \(output.stdout)")
        }
    }

    /// A committed repository at `<base>/Demo` and, unless `withCorpus` is false, a corpus that
    /// is a clone of a second repository at `<base>/corpus`.
    private func makeFixture(withCorpus: Bool = true) throws -> Fixture {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("worktree-corpus-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        let main = base.appendingPathComponent("Demo", isDirectory: true)
        let corpus = base.appendingPathComponent("corpus", isDirectory: true)
        try FileManager.default.createDirectory(
            at: main.appendingPathComponent("Packages/Inner"), withIntermediateDirectories: true)
        try "consistency:\n  corpusPath: \(Self.relative)\n".write(
            to: main.appendingPathComponent(".quality-gate.yml"), atomically: true, encoding: .utf8)
        try "// inner\n".write(
            to: main.appendingPathComponent("Packages/Inner/Package.swift"), atomically: true, encoding: .utf8)
        try git(["init", "-q", "-b", "main"], in: main, home: base)
        try git(["add", "-A"], in: main, home: base)
        try git(["commit", "-q", "-m", "first"], in: main, home: base)

        if withCorpus {
            let origin = base.appendingPathComponent("corpus-origin", isDirectory: true)
            try FileManager.default.createDirectory(
                at: origin.appendingPathComponent("telemetry"), withIntermediateDirectories: true)
            try "corpus\n".write(to: origin.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
            try git(["init", "-q", "-b", "main"], in: origin, home: base)
            try git(["add", "-A"], in: origin, home: base)
            try git(["commit", "-q", "-m", "corpus"], in: origin, home: base)
            try git(["clone", "-q", origin.path, corpus.path], in: base, home: base)
        }
        return Fixture(base: base, main: main, corpus: corpus)
    }

    private func addWorktree(at path: URL, branch: String, in fixture: Fixture) throws {
        try git(["worktree", "add", "-q", "-b", branch, path.path], in: fixture.main, home: fixture.base)
    }

    private func entries(in directory: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
    }

    // MARK: - LinkedWorktree

    @Test("the main checkout has no other checkout to fall back to")
    func mainCheckoutIsNotLinked() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.base) } // silent: temp fixture cleanup

        #expect(LinkedWorktree.mainCheckout(fixture.main) == nil)
    }

    @Test("a directory that is not in a repository has none either")
    func outsideARepositoryIsNotLinked() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.base) } // silent: temp fixture cleanup

        #expect(LinkedWorktree.mainCheckout(fixture.base) == nil)
    }

    @Test("a linked worktree names the main checkout it belongs to")
    func linkedWorktreeFindsItsMainCheckout() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.base) } // silent: temp fixture cleanup
        let worktree = fixture.main.appendingPathComponent(".claude/worktrees/fix", isDirectory: true)
        try addWorktree(at: worktree, branch: "fix", in: fixture)

        #expect(LinkedWorktree.mainCheckout(worktree)?.path == fixture.main.path)
    }

    @Test("a project below the worktree's top maps to the same place below the main checkout's")
    func nestedProjectRootKeepsItsPlace() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.base) } // silent: temp fixture cleanup
        let worktree = fixture.main.appendingPathComponent(".claude/worktrees/fix", isDirectory: true)
        try addWorktree(at: worktree, branch: "fix", in: fixture)

        let inner = worktree.appendingPathComponent("Packages/Inner", isDirectory: true)
        #expect(LinkedWorktree.mainCheckout(inner)?.path
            == fixture.main.appendingPathComponent("Packages/Inner").path)
    }

    @Test("git's three lines are read whatever ends them, and an empty prefix is the top")
    func revParseOutputIsRead() {
        #expect(LinkedWorktree.mainCheckout(
            fromRevParse: "/work/Demo/.git/worktrees/fix\n/work/Demo/.git\n\n")?.path == "/work/Demo")
        #expect(LinkedWorktree.mainCheckout(
            fromRevParse: "/work/Demo/.git/worktrees/fix\r\n/work/Demo/.git\r\nPackages/Inner/\r\n")?.path
            == "/work/Demo/Packages/Inner")
        // The same directory twice is the main checkout, an ordinary clone, or a submodule.
        #expect(LinkedWorktree.mainCheckout(fromRevParse: "/work/Demo/.git\n/work/Demo/.git\n\n") == nil)
        #expect(LinkedWorktree.mainCheckout(fromRevParse: "fatal: not a git repository\n") == nil)
        #expect(LinkedWorktree.mainCheckout(fromRevParse: ".git\n.git\n\n") == nil)
    }

    // MARK: - Resolution

    @Test("from the main checkout the relative path resolves as it always has")
    func mainCheckoutResolvesNormally() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.base) } // silent: temp fixture cleanup

        #expect(CorpusLocation.resolve(configured: Self.relative, projectRoot: fixture.main)
            == .usable(path: fixture.corpus.path))
    }

    @Test("from a worktree under .claude/worktrees the path is found from the main checkout")
    func nestedWorktreeFallsBackToTheMainCheckout() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.base) } // silent: temp fixture cleanup
        let worktree = fixture.main.appendingPathComponent(".claude/worktrees/fix", isDirectory: true)
        try addWorktree(at: worktree, branch: "fix", in: fixture)

        #expect(CorpusLocation.resolve(configured: Self.relative, projectRoot: worktree)
            == .usable(path: fixture.corpus.path))
        // Resolving is a question. It leaves nothing where the path used to land.
        #expect(try entries(in: worktree.deletingLastPathComponent()) == ["fix"])
    }

    @Test("a sibling worktree resolves the path directly, without asking about the main checkout")
    func siblingWorktreeResolvesNormally() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.base) } // silent: temp fixture cleanup
        let worktree = fixture.base.appendingPathComponent("Demo-wt-fix", isDirectory: true)
        try addWorktree(at: worktree, branch: "fix", in: fixture)

        let location = CorpusLocation.resolve(
            configured: Self.relative, projectRoot: worktree,
            mainCheckout: { _ in
                Issue.record("the main checkout was consulted for a path that resolves from the worktree")
                return nil
            })
        #expect(location == .usable(path: fixture.corpus.path))
    }

    @Test("a corpus that exists from the worktree wins over the one beside the main checkout")
    func worktreeOwnCorpusWins() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.base) } // silent: temp fixture cleanup
        let worktree = fixture.main.appendingPathComponent(".claude/worktrees/fix", isDirectory: true)
        try addWorktree(at: worktree, branch: "fix", in: fixture)
        let own = fixture.main.appendingPathComponent(".claude/worktrees/corpus", isDirectory: true)
        try FileManager.default.createDirectory(at: own, withIntermediateDirectories: true)

        #expect(CorpusLocation.resolve(configured: Self.relative, projectRoot: worktree)
            == .usable(path: own.path))
    }

    @Test("with no corpus anywhere the path stays where it was written, and nothing is created")
    func missingCorpusCreatesNothing() throws {
        let fixture = try makeFixture(withCorpus: false)
        defer { try? FileManager.default.removeItem(at: fixture.base) } // silent: temp fixture cleanup
        let worktree = fixture.main.appendingPathComponent(".claude/worktrees/fix", isDirectory: true)
        try addWorktree(at: worktree, branch: "fix", in: fixture)
        let written = fixture.main.appendingPathComponent(".claude/worktrees/corpus")

        let location = CorpusLocation.resolve(configured: Self.relative, projectRoot: worktree)

        #expect(location == .usable(path: written.path))
        #expect(location.existingRoot == nil)
        #expect(location.missingRoot == written.path)
        #expect(try entries(in: fixture.base) == ["Demo"])
        #expect(try entries(in: worktree.deletingLastPathComponent()) == ["fix"])
    }

    @Test("an absolute path is used as written from a worktree, and the main checkout is not consulted")
    func absolutePathIsUnchanged() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.base) } // silent: temp fixture cleanup
        let worktree = fixture.main.appendingPathComponent(".claude/worktrees/fix", isDirectory: true)
        try addWorktree(at: worktree, branch: "fix", in: fixture)
        let unconsulted: LinkedWorktree.Lookup = { _ in
            Issue.record("the main checkout was consulted for an absolute path")
            return nil
        }

        #expect(CorpusLocation.resolve(
            configured: fixture.corpus.path, projectRoot: worktree, mainCheckout: unconsulted)
            == .usable(path: fixture.corpus.path))
        let absent = fixture.base.appendingPathComponent("no-such-corpus").path
        let location = CorpusLocation.resolve(
            configured: absent, projectRoot: worktree, mainCheckout: unconsulted)
        #expect(location == .usable(path: absent))
        #expect(location.missingRoot == absent)
        #expect(!FileManager.default.fileExists(atPath: absent))
    }

    @Test("a local corpus git ignores is found in the main checkout, and judged against that checkout")
    func ignoredLocalCorpusFallsBackToo() throws {
        let fixture = try makeFixture(withCorpus: false)
        defer { try? FileManager.default.removeItem(at: fixture.base) } // silent: temp fixture cleanup
        try ".ijs-corpus/\n".write(
            to: fixture.main.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        try git(["add", "-A"], in: fixture.main, home: fixture.base)
        try git(["commit", "-q", "-m", "ignore"], in: fixture.main, home: fixture.base)
        let local = fixture.main.appendingPathComponent(".ijs-corpus", isDirectory: true)
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        let worktree = fixture.main.appendingPathComponent(".claude/worktrees/fix", isDirectory: true)
        try addWorktree(at: worktree, branch: "fix", in: fixture)

        #expect(CorpusLocation.resolve(configured: ".ijs-corpus", projectRoot: worktree)
            == .usable(path: local.path))
    }

    // MARK: - Existence

    @Test("an existing directory is a root; a missing one, or a file, is not")
    func existingRootIsADirectory() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.base) } // silent: temp fixture cleanup
        let file = fixture.base.appendingPathComponent("a-file")
        try "x".write(to: file, atomically: true, encoding: .utf8)

        #expect(CorpusLocation.usable(path: fixture.corpus.path).existingRoot == fixture.corpus.path)
        #expect(CorpusLocation.usable(path: fixture.corpus.path).missingRoot == nil)
        #expect(CorpusLocation.usable(path: file.path).existingRoot == nil)
        #expect(CorpusLocation.usable(path: file.path).missingRoot == file.path)
        #expect(CorpusLocation.unconfigured.existingRoot == nil)
        #expect(CorpusLocation.unconfigured.missingRoot == nil)
    }

    // MARK: - Where a missing root may be created

    @Test("a corpus that exists is writable wherever it is")
    func existingCorpusIsWritable() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.base) } // silent: temp fixture cleanup

        let location = CorpusLocation.usable(path: fixture.corpus.path)
        #expect(location.writableRoot(projectRoot: fixture.main) == fixture.corpus.path)
        #expect(location.unwritableRoot(projectRoot: fixture.main) == nil)
    }

    @Test("a missing root strictly inside the project may be created; anywhere else it may not")
    func onlyAMissingRootInsideTheProjectIsWritable() throws {
        let fixture = try makeFixture(withCorpus: false)
        defer { try? FileManager.default.removeItem(at: fixture.base) } // silent: temp fixture cleanup
        let root = fixture.main

        let local = CorpusLocation.usable(path: root.appendingPathComponent(".ijs-corpus").path)
        #expect(local.writableRoot(projectRoot: root) == root.appendingPathComponent(".ijs-corpus").path)
        #expect(local.unwritableRoot(projectRoot: root) == nil)

        let nestedPath = root.appendingPathComponent("a/b/corpus").path
        #expect(CorpusLocation.usable(path: nestedPath).writableRoot(projectRoot: root) == nestedPath)

        for outside in [
            fixture.corpus.path,                                        // ../corpus
            fixture.base.appendingPathComponent("Demo-corpus").path,   // shares a name prefix only
            root.appendingPathComponent("../elsewhere/corpus").standardizedFileURL.path,
        ] {
            let location = CorpusLocation.usable(path: outside)
            #expect(location.writableRoot(projectRoot: root) == nil)
            #expect(location.unwritableRoot(projectRoot: root) == outside)
        }
        // The project root is not inside itself: a root that is missing is not created as its own corpus.
        let absent = fixture.base.appendingPathComponent("NotThere", isDirectory: true)
        #expect(CorpusLocation.usable(path: absent.path).writableRoot(projectRoot: absent) == nil)
        #expect(CorpusLocation.unconfigured.writableRoot(projectRoot: root) == nil)
        #expect(CorpusLocation.unconfigured.unwritableRoot(projectRoot: root) == nil)
        #expect(try entries(in: fixture.base) == ["Demo"])
    }

    @Test("inside is judged where a path really is: a link out of the project is outside, a link to the project is inside")
    func symbolicLinksAreResolvedFirst() throws {
        let fixture = try makeFixture(withCorpus: false)
        defer { try? FileManager.default.removeItem(at: fixture.base) } // silent: temp fixture cleanup
        let elsewhere = fixture.base.appendingPathComponent("elsewhere", isDirectory: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: fixture.main.appendingPathComponent("out"), withDestinationURL: elsewhere)
        let alias = fixture.base.appendingPathComponent("DemoAlias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: fixture.main)

        let throughLink = CorpusLocation.usable(path: fixture.main.appendingPathComponent("out/corpus").path)
        #expect(throughLink.writableRoot(projectRoot: fixture.main) == nil)

        let aliased = alias.appendingPathComponent(".ijs-corpus").path
        #expect(CorpusLocation.usable(path: aliased).writableRoot(projectRoot: fixture.main) == aliased)
        let direct = fixture.main.appendingPathComponent(".ijs-corpus").path
        #expect(CorpusLocation.usable(path: direct).writableRoot(projectRoot: alias) == direct)
    }

    @Test("in a linked worktree, inside means inside that worktree: the path that left today's stray directories is outside")
    func worktreeRootIsTheProjectRoot() throws {
        let fixture = try makeFixture(withCorpus: false)
        defer { try? FileManager.default.removeItem(at: fixture.base) } // silent: temp fixture cleanup
        let worktree = fixture.main.appendingPathComponent(".claude/worktrees/fix", isDirectory: true)
        try addWorktree(at: worktree, branch: "fix", in: fixture)

        let stray = CorpusLocation.resolve(configured: Self.relative, projectRoot: worktree)
        #expect(stray.usablePath == fixture.main.appendingPathComponent(".claude/worktrees/corpus").path)
        #expect(stray.writableRoot(projectRoot: worktree) == nil)

        let local = CorpusLocation.resolve(
            configured: ".ijs-corpus", projectRoot: worktree, gitIgnore: { _, _ in .ignored })
        #expect(local.writableRoot(projectRoot: worktree) == worktree.appendingPathComponent(".ijs-corpus").path)
    }

    @Test("the note says nothing was recorded, why, that this is not a failure, and what to do")
    func missingRootNote() {
        #expect(CorpusLocation.missingRootNote(path: "/work/corpus") == """
            Telemetry NOT written: no corpus exists at '/work/corpus'. The gate \
            creates a corpus only inside the project it is checking, and this path is outside it, \
            so this run was not recorded; this is not a failure of the run. Clone or create the \
            corpus at that path, or correct `consistency.corpusPath`.
            """)
    }
}
