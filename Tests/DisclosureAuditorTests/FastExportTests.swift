import Foundation
import Testing
import ProcessKernel
@testable import DisclosureAuditor

@Suite("disclosure scrub: the fast-export stream engine")
struct FastExportTests {

    // MARK: helpers

    /// Writes `bytes` to a temp file and returns a handle to read it back.
    private func handle(for bytes: [UInt8]) throws -> (FileHandle, URL) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("stream-\(UUID().uuidString)")
        try Data(bytes).write(to: url)
        return (try FileHandle(forReadingFrom: url), url)
    }

    private func events(of text: String) throws -> [FastExportEvent] {
        let (h, url) = try handle(for: Array(text.utf8))
        defer { try? h.close(); try? FileManager.default.removeItem(at: url) } // silent: temp cleanup
        let reader = FastExportReader(handle: h)
        var out: [FastExportEvent] = []
        while let e = try reader.next() { out.append(e) }
        return out
    }

    /// Writes events to a temp file and reads the bytes back.
    private func serialise(_ events: [FastExportEvent]) throws -> [UInt8] {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("out-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let h = try FileHandle(forWritingTo: url)
        let writer = FastExportWriter(handle: h)
        for e in events { try writer.write(e) }
        try writer.finish()
        try h.close()
        defer { try? FileManager.default.removeItem(at: url) } // silent: temp cleanup
        return Array(try Data(contentsOf: url))
    }

    private func refs(_ root: String) throws -> String {
        try ProcessRunner.run(
            "/usr/bin/git", arguments: ["-C", root, "for-each-ref", "--format=%(refname) %(objectname)"],
            environment: Subprocess.scrubbedEnvironment(), timeout: 60).stdout
    }

    /// A history that exercises what a stream has to carry: a merge, tags, a binary, an executable, a symlink, awkward names,
    /// a non-ASCII message, a deletion and an empty commit.
    private func richFixture() throws -> Fixture {
        let f = try Fixture(name: "rich")
        try f.write("README.md", "hello\n")
        try f.write("my file.txt", "spaces\n")
        try f.write("quote\".txt", "quote\n")
        try f.write("naïve/café.txt", "unicode\n")
        try f.write("run.sh", "#!/bin/sh\necho hi\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: f.root + "/run.sh")
        try Data([0x00, 0xFF, 0x10, 0x0A, 0x0A, 0x80]).write(to: URL(fileURLWithPath: f.root + "/blob.bin"))
        try FileManager.default.createSymbolicLink(atPath: f.root + "/link", withDestinationPath: "README.md")
        try f.commit("feat: first\n\nbody with a blank line above\n\nSigned-off-by: A <a@users.noreply.github.com>")
        try f.run(["tag", "light"])
        try f.run(["checkout", "-q", "-b", "side"])
        try f.write("side.txt", "side\n")
        try f.commit("side: café — ünïcode")
        try f.run(["checkout", "-q", "main"])
        try f.write("README.md", "hello again\n")
        try f.commit("main moves")
        try f.run(["merge", "-q", "--no-ff", "-m", "merge side", "side"])
        try f.remove("my file.txt")
        try f.commit("remove a file")
        try f.commit("an empty commit")
        try f.run(["tag", "-a", "v1", "-m", "first release\n\nwith a body"])
        return f
    }

    // MARK: path coding

    @Test("a path with a quote, a newline, a backslash or high bytes survives encode then decode")
    func pathRoundTrip() throws {
        let paths: [[UInt8]] = [
            Array("plain.txt".utf8), Array("with space.txt".utf8), Array("quote\".txt".utf8), Array("new\nline".utf8),
            Array("back\\slash".utf8), Array("naïve.txt".utf8), [0x22, 0x61], [0x01, 0x7F, 0x62],
        ]
        for path in paths {
            for isSource in [false, true] {
                let encoded = PathCoding.encode(path, isSource: isSource)
                let decoded = try PathCoding.decode(encoded, from: 0, stopAtSpace: isSource)
                #expect(decoded.path == path)
                #expect(decoded.next == encoded.count)
            }
        }
    }

    @Test("git's own quoting of a non-ASCII name (octal escapes) decodes to the raw bytes")
    func octalEscapes() throws {
        let decoded = try PathCoding.decode(Array("\"na\\303\\257ve.txt\"".utf8), from: 0, stopAtSpace: false)
        #expect(decoded.path == Array("naïve.txt".utf8))
    }

    // MARK: the reader

    @Test("a blob whose bytes look like commands is read as bytes, and a data block may hold blank lines")
    func dataIsOpaque() throws {
        let body = "commit refs/heads/evil\n\nmark :9\n"
        let stream = "blob\nmark :1\ndata \(body.utf8.count)\n\(body)\ncommit refs/heads/main\nmark :2\ncommitter A <a@b.c> 1 +0000\ndata 3\nhi\n\nM 100644 :1 f.txt\n\ndone\n"
        let read = try events(of: stream)
        #expect(read.count == 2)
        guard case .blob(let blob) = read[0] else { Issue.record("expected a blob"); return }
        #expect(String(decoding: blob.data, as: UTF8.self) == body)
        guard case .commit(let commit) = read[1] else { Issue.record("expected a commit"); return }
        #expect(commit.ref == "refs/heads/main")
        #expect(commit.changes == [.modify(mode: "100644", data: ":1", path: Array("f.txt".utf8))])
    }

    @Test("a stream cut inside a data block is reported as truncated, not accepted")
    func truncated() throws {
        #expect(throws: FastExportError.truncated) { _ = try events(of: "blob\nmark :1\ndata 50\nshort") }
    }

    @Test("a command this reader does not handle fails loudly, and the error names the word, never the content")
    func unsupported() throws {
        do {
            _ = try events(of: "frobnicate secret-path-value\n")
            Issue.record("expected an error")
        } catch let error as FastExportError {
            #expect(error == .unsupported("frobnicate"))
            #expect(!"\(error)".contains("secret-path-value"))
        }
    }

    @Test("events written and read back are equal, including awkward paths and a merge")
    func writeThenRead() throws {
        let commit = FastExportCommit(
            ref: "refs/heads/main", mark: ":3", originalID: "abc", author: Array("A <a@b.c> 1 +0000".utf8),
            committer: Array("C <c@d.e> 2 +0000".utf8), encoding: nil, message: Array("subject\n\nbody\n".utf8), from: ":2", merges: [":1"],
            changes: [
                .modify(mode: "100755", data: ":5", path: Array("a b/\"q\".sh".utf8)), .delete(Array("gone\n.txt".utf8)),
                .copy(from: Array("src name".utf8), to: Array("dst name".utf8)), .rename(from: Array("x y".utf8), to: Array("z".utf8)), .deleteAll,
            ])
        let originals: [FastExportEvent] = [
            .blob(FastExportBlob(mark: ":1", originalID: "o1", data: [0, 255, 10, 10, 65])),
            .commit(commit),
            .tag(FastExportTag(name: "v1", mark: ":6", from: ":3", originalID: "o2", tagger: Array("T <t@u.v> 3 +0000".utf8), message: Array("msg\n".utf8))),
            .reset(FastExportReset(ref: "refs/heads/other", from: ":3")),
        ]
        let bytes = try serialise(originals)
        let (h, url) = try handle(for: bytes)
        defer { try? h.close(); try? FileManager.default.removeItem(at: url) } // silent: temp cleanup
        let reader = FastExportReader(handle: h)
        var back: [FastExportEvent] = []
        while let e = try reader.next() { back.append(e) }
        #expect(back == originals)
    }

    // MARK: against real git

    @Test("an empty plan reproduces every ref and so every object hash: the parser and writer are lossless")
    func identityRewriteKeepsHashes() throws {
        let f = try richFixture()
        let into = f.parent + "/copy.git"
        let summary = try RewriteEngine.rewrite(source: f.root, into: into)
        let original = try refs(f.root)
        #expect(original.split(whereSeparator: \.isNewline).count == 4) // main, side, light, v1: a vacuous comparison proves nothing
        #expect(try refs(into) == original)
        #expect(summary.read == summary.written)
        #expect(summary.read.commits == 6)
        #expect(summary.read.tags == 1)
    }

    @Test("the source repository's refs are byte-identical after a rewrite")
    func sourceUntouched() throws {
        let f = try richFixture()
        let before = try refs(f.root)
        _ = try RewriteEngine.rewrite(source: f.root, into: f.parent + "/copy.git")
        #expect(try refs(f.root) == before)
    }

    @Test("a destination that already holds something is refused rather than written into")
    func refusesNonEmptyDestination() throws {
        let f = try richFixture()
        try f.write("occupied.txt", "x")
        #expect(throws: RewriteError.destinationNotEmpty) { _ = try RewriteEngine.rewrite(source: f.root, into: f.root) }
    }

    @Test("a transform that drops every event leaves an empty repository, which is a result, not an error")
    func dropEverything() throws {
        let f = try richFixture()
        let into = f.parent + "/empty.git"
        let summary = try RewriteEngine.rewrite(source: f.root, into: into) { _ in [] }
        #expect(summary.written == RewriteCounts())
        #expect(try refs(into).isEmpty)
    }
}
