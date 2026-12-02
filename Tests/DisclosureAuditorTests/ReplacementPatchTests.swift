import Foundation
import Testing
import ProcessKernel
@testable import DisclosureAuditor

@Suite("disclosure: --suggest-replacements, a patch for the current tree")
struct ReplacementPatchTests {

    private let fleet = ScrubReplacement(ordinal: 1, term: "FleetWatch", text: "a device-monitoring app")

    private func file(_ path: String, _ text: String) -> (path: String, bytes: [UInt8]) { (path, Array(text.utf8)) }

    @Test("a changed line is shown with three lines of context either side, in unified form")
    func singleHunk() {
        let text = "1\n2\n3\n4\nFleetWatch here\n6\n7\n8\n9\n10\n"
        let patch = ReplacementPatch.build(files: [file("docs/a.md", text)], replacements: [fleet])
        #expect(patch.text == """
            diff --git a/docs/a.md b/docs/a.md
            --- a/docs/a.md
            +++ b/docs/a.md
            @@ -2,7 +2,7 @@
             2
             3
             4
            -FleetWatch here
            +a device-monitoring app here
             6
             7
             8

            """)
        #expect(patch.filesChanged == 1)
        #expect(patch.replaced == [1: 1])
    }

    @Test("distant changes make two hunks; close ones share one")
    func hunks() {
        let far = (1...30).map { $0 == 3 || $0 == 25 ? "FleetWatch \($0)" : "line \($0)" }.joined(separator: "\n") + "\n"
        let near = "a\nFleetWatch\nb\nFleetWatch\nc\n"
        #expect(ReplacementPatch.build(files: [file("far.md", far)], replacements: [fleet]).text.components(separatedBy: "\n@@ ").count == 3)
        #expect(ReplacementPatch.build(files: [file("near.md", near)], replacements: [fleet]).text.components(separatedBy: "\n@@ ").count == 2)
    }

    @Test("a neighbour is not in the patch, only in the count; an unchanged file contributes nothing")
    func neighboursAreCountedNotPatched() {
        let patch = ReplacementPatch.build(files: [file("k.swift", "// FleetWatchKit\n")], replacements: [fleet])
        #expect(patch.text.isEmpty)
        #expect(patch.filesChanged == 0)
        #expect(patch.neighboursLeft == [1: 1])
    }

    @Test("binary files and files that are not UTF-8 are skipped and counted, never patched")
    func skips() {
        let patch = ReplacementPatch.build(
            files: [("a.bin", [0x00] + Array("FleetWatch".utf8)), ("b.txt", [0xFF, 0xFE] + Array("FleetWatch".utf8))], replacements: [fleet])
        #expect(patch.text.isEmpty)
        #expect(patch.filesSkipped == 2)
    }

    @Test("a file with no newline at the end is patched with git's marker")
    func noTrailingNewline() {
        let patch = ReplacementPatch.build(files: [file("n.md", "x\nFleetWatch")], replacements: [fleet])
        #expect(patch.text.hasSuffix("-FleetWatch\n\\ No newline at end of file\n+a device-monitoring app\n\\ No newline at end of file\n"))
    }

    @Test("the patch applies with git apply and yields exactly the replaced files; nothing else changes")
    func appliesCleanly() throws {
        let f = try Fixture(name: "patchme")
        try f.write("README.md", "# FleetWatch\n\nFleetWatch watches fleets.\n")
        try f.write("docs/my guide.md", "intro\nInstall FleetWatch.\n")
        try f.write("Sources/Kit.swift", "// FleetWatchKit is different\n")
        try f.write("quote\".txt", "FleetWatch\n")
        try f.commit("add")
        let paths = ["README.md", "docs/my guide.md", "Sources/Kit.swift", "quote\".txt"]
        let files = try paths.map { (path: $0, bytes: Array(try Data(contentsOf: URL(fileURLWithPath: f.root + "/" + $0)))) }
        let patch = ReplacementPatch.build(files: files, replacements: [fleet])
        #expect(patch.filesChanged == 3)

        let patchFile = f.parent + "/p.patch"
        try patch.text.write(toFile: patchFile, atomically: true, encoding: .utf8)
        _ = try f.run(["apply", "--check", patchFile])
        _ = try f.run(["apply", patchFile])
        #expect(try String(contentsOfFile: f.root + "/README.md", encoding: .utf8) == "# a device-monitoring app\n\na device-monitoring app watches fleets.\n")
        #expect(try String(contentsOfFile: f.root + "/docs/my guide.md", encoding: .utf8) == "intro\nInstall a device-monitoring app.\n")
        #expect(try String(contentsOfFile: f.root + "/quote\".txt", encoding: .utf8) == "a device-monitoring app\n")
        #expect(try String(contentsOfFile: f.root + "/Sources/Kit.swift", encoding: .utf8) == "// FleetWatchKit is different\n")
        #expect(try f.run(["status", "--porcelain"]).split(whereSeparator: \.isNewline).count == 3)
    }
}
