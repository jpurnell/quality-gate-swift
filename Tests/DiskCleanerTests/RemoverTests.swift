import Foundation
import Testing
@testable import DiskCleaner
@testable import QualityGateCore

@Suite("Cleanup removal")
struct RemoverTests {

    @Test("Removes a directory that holds only build output")
    func removesPlainDirectory() throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        try fixture.write("p/.build/debug/obj")

        let outcome = Remover().remove(fixture.url("p/.build").path, project: fixture.url("p").path, preserve: [])

        #expect(outcome == .removed)
        #expect(!fixture.exists("p/.build"))
    }

    @Test("Keeps a directory holding a file git tracks")
    func keepsTrackedFiles() throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        try fixture.write("p/Sources/.build/quality-gate-cache/entry.json")
        try fixture.git(["init", "-q"], in: "p")
        try fixture.git(["add", "-f", "Sources/.build/quality-gate-cache/entry.json"], in: "p")

        let outcome = Remover().remove(fixture.url("p/Sources/.build").path, project: fixture.url("p").path, preserve: [])

        #expect(outcome == .kept(.trackedFiles))
        #expect(fixture.exists("p/Sources/.build/quality-gate-cache/entry.json"))
    }

    @Test("Removes around a preserved path")
    func removesAroundPreserved() throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        try fixture.write("p/.build/gallery-shots/baseline/a.png")
        try fixture.write("p/.build/debug/obj")
        try fixture.write("p/.build/workspace-state.json")

        let outcome = Remover().remove(
            fixture.url("p/.build").path, project: fixture.url("p").path, preserve: [".build/gallery-shots"])

        #expect(outcome == .removed)
        #expect(fixture.exists("p/.build/gallery-shots/baseline/a.png"))
        #expect(!fixture.exists("p/.build/debug"))
        #expect(!fixture.exists("p/.build/workspace-state.json"))
    }

    @Test("Keeps a directory that is itself preserved")
    func keepsPreservedDirectory() throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        try fixture.write("p/.build/obj")

        let outcome = Remover().remove(fixture.url("p/.build").path, project: fixture.url("p").path, preserve: [".build"])

        #expect(outcome == .kept(.preserved))
        #expect(fixture.exists("p/.build/obj"))
    }

    @Test("A repository named in the environment is not the one asked about")
    func ignoresInheritedGitScope() throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        try fixture.write("other/tracked.txt")
        try fixture.git(["init", "-q"], in: "other")
        try fixture.git(["add", "tracked.txt"], in: "other")
        try fixture.write("p/.build/obj")
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_DIR"] = fixture.url("other/.git").path
        environment["GIT_INDEX_FILE"] = fixture.url("other/.git/index").path

        let tracked = Remover(environment: environment).holdsTrackedFiles(fixture.url("p/.build").path)

        #expect(!tracked)
    }

    @Test("A working directory or command line inside a project marks it in use")
    func usage() {
        let snapshot = UsageSnapshot(
            workingDirectories: ["/w/alpha/Sources"],
            commandLines: ["swift-build --package-path /w/beta/Package.swift"])

        #expect(snapshot.uses("/w/alpha"))
        #expect(snapshot.uses("/w/beta"))
        #expect(!snapshot.uses("/w/al"))
        #expect(!snapshot.uses("/w/gamma"))
    }

    @Test("A project reached through a link is still seen to be in use")
    func usageThroughLink() throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        try fixture.write("real/file")
        try FileManager.default.createSymbolicLink(
            at: fixture.url("link"), withDestinationURL: fixture.url("real"))
        let throughReal = UsageSnapshot(workingDirectories: [fixture.url("real").path], commandLines: [])
        let throughLink = UsageSnapshot(workingDirectories: [fixture.url("link").path], commandLines: [])

        #expect(throughReal.uses(fixture.url("link").path))
        #expect(throughLink.uses(fixture.url("real").path))
    }

    @Test("The clean section decodes")
    func configDecodes() throws {
        let config = try Configuration.from(yaml: "clean:\n  keepBuild: true\n  preserve: [\".build/gallery-shots\"]\n")

        #expect(config.clean.keepBuild)
        #expect(config.clean.preserve == [".build/gallery-shots"])
        #expect(Configuration().clean == CleanConfig.default)
    }

    @Test("A clean entry that could be misread is refused", arguments: [
        "clean:\n  preserve: [\"../elsewhere\"]\n",
        "clean:\n  preserve: [\"/absolute\"]\n",
        "clean:\n  preserve: [\".build/../..\"]\n",
        "clean:\n  keepBuilds: true\n",
    ])
    func configRefuses(yaml: String) {
        #expect(throws: (any Error).self) { try Configuration.from(yaml: yaml) }
    }

    @Test("Bare clean leaves tracked files and preserved paths")
    func bareCleanProtects() throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        try fixture.write("p/.build/gallery-shots/a.png")
        try fixture.write("p/.build/debug/obj")
        try fixture.write("p/.quality-gate.yml", "clean:\n  preserve: [\".build/gallery-shots\"]\n")

        let summary = DiskCleaner().clean(at: fixture.url("p").path, dryRun: false)

        #expect(fixture.exists("p/.build/gallery-shots/a.png"))
        #expect(!fixture.exists("p/.build/debug"))
        #expect(summary.totalBytesFreed > 0)
    }

    @Test("Bare clean deletes nothing when the configuration cannot be read")
    func bareCleanBadConfig() throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        try fixture.write("p/.build/obj")
        try fixture.write("p/.quality-gate.yml", "clean:\n  keepBuilds: true\n")

        let summary = DiskCleaner().clean(at: fixture.url("p").path, dryRun: false)

        #expect(fixture.exists("p/.build/obj"))
        #expect(!summary.warnings.isEmpty)
    }
}
