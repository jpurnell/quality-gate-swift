import Foundation
import Testing
@testable import DiskCleaner
@testable import QualityGateCore

@Suite("Build sweep")
struct BuildSweepTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    /// A project whose source and output were last touched `days` ago.
    private func project(
        _ fixture: Fixture, _ name: String, days: Double, output: String = ".build",
        marker: String? = "Package.swift", megabytes: Int = 1
    ) throws {
        if let marker { try fixture.write("\(name)/\(marker)") }
        try fixture.write("\(name)/\(output)/obj", String(repeating: "a", count: megabytes * 1_048_576))
        try age(fixture.url(name), days: days)
    }

    private func age(_ directory: URL, days: Double) throws {
        let stamp = now.addingTimeInterval(-days * 86_400)
        var paths = [directory.path]
        for entry in FileTreeWalker(root: directory.path) { paths.append(entry.path) }
        for path in paths.reversed() {
            try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: path)
        }
    }

    private func sweep(
        _ fixture: Fixture, idleDays: Double = 3, ceiling: Int64? = nil, derived: String? = nil,
        probe: StubProbe = StubProbe(), roots: [String]? = nil
    ) -> (BuildSweep, [CleanupItem]) {
        let sweeper = BuildSweep(
            options: .init(
                roots: roots ?? [fixture.root.path], idleDays: idleDays, ceilingBytes: ceiling, derivedData: derived),
            probe: probe, now: now)
        return (sweeper, sweeper.plan())
    }

    private func decision(_ items: [CleanupItem], _ fixture: Fixture, _ path: String) -> Decision? {
        items.first { $0.path == fixture.url(path).path }?.decision
    }

    @Test("Planning deletes nothing")
    func planOnly() throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        try project(fixture, "old", days: 10)

        let (_, items) = sweep(fixture)

        #expect(decision(items, fixture, "old/.build") == .remove(.idle))
        #expect(fixture.exists("old/.build/obj"))
    }

    @Test("Applying removes idle output and keeps source")
    func appliesIdle() throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        try project(fixture, "old", days: 10)
        try project(fixture, "web", days: 10, output: "node_modules", marker: "package.json")
        try project(fixture, "docs", days: 10, output: ".docc-build")
        try project(fixture, "new", days: 0)

        let (sweeper, items) = sweep(fixture)
        let results = sweeper.apply(items)

        #expect(!fixture.exists("old/.build"))
        #expect(!fixture.exists("web/node_modules"))
        #expect(!fixture.exists("docs/.docc-build"))
        #expect(fixture.exists("old/Package.swift"))
        #expect(fixture.exists("new/.build/obj"))
        #expect(results.filter { $0.outcome == .removed }.count == 3)
    }

    @Test("Recently edited source keeps an old build")
    func editedSource() throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        try project(fixture, "edited", days: 10)
        let file = try fixture.write("edited/main.swift")
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: file.path)

        let (_, items) = sweep(fixture)

        #expect(decision(items, fixture, "edited/.build") == .keep(.recent))
    }

    @Test("An unrecognised directory is not a candidate")
    func unrecognised() throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        try project(fixture, "mystery", days: 10, marker: nil)

        let (_, items) = sweep(fixture)

        #expect(items.isEmpty)
    }

    @Test("Over the ceiling, the oldest goes first")
    func ceilingOldestFirst() throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        try project(fixture, "older", days: 2, megabytes: 2)
        try project(fixture, "newer", days: 1, megabytes: 2)

        let (_, items) = sweep(fixture, ceiling: 3 * 1_048_576)

        #expect(decision(items, fixture, "older/.build") == .remove(.overCeiling))
        #expect(decision(items, fixture, "newer/.build") == .keep(.recent))
    }

    @Test("Without a ceiling, only idle output goes")
    func noCeilingByDefault() throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        try project(fixture, "two", days: 2, megabytes: 2)

        let (_, items) = sweep(fixture)

        #expect(decision(items, fixture, "two/.build") == .keep(.recent))
    }

    @Test("The ceiling spares output touched in the last hour")
    func ceilingSparesRecent() throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        try project(fixture, "busy", days: 0, megabytes: 2)

        let (_, items) = sweep(fixture, ceiling: 0)

        #expect(decision(items, fixture, "busy/.build") == .keep(.recent))
    }

    @Test("A project in use is kept")
    func inUse() throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        try project(fixture, "open", days: 10)
        let probe = StubProbe(snapshotValue: UsageSnapshot(
            workingDirectories: [fixture.url("open").path], commandLines: []))

        let (_, items) = sweep(fixture, probe: probe)

        #expect(decision(items, fixture, "open/.build") == .keep(.inUse))
    }

    @Test("When usage cannot be determined, everything is kept")
    func probeFailure() throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        try project(fixture, "old", days: 10)

        let (_, items) = sweep(fixture, probe: StubProbe(snapshotValue: nil))

        #expect(decision(items, fixture, "old/.build") == .keep(.probeFailed))
    }

    @Test("Derived data children are swept, and the directory stays")
    func derivedData() throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        try fixture.write("DerivedData/App-abc/log")
        try age(fixture.url("DerivedData"), days: 10)

        let (sweeper, items) = sweep(fixture, derived: fixture.url("DerivedData").path)
        _ = sweeper.apply(items)

        #expect(!fixture.exists("DerivedData/App-abc"))
        #expect(fixture.exists("DerivedData"))
    }

    @Test("The gate's own files do not count as use")
    func bookkeeping() throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        try project(fixture, "swept", days: 10)
        for name in ["quality-gate-cache", "legibility", "quality-gate-duration-build"] {
            let file = try fixture.write("swept/.build/\(name)/entry.json")
            try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: file.path)
        }

        let (_, items) = sweep(fixture)

        #expect(decision(items, fixture, "swept/.build") == .remove(.idle))
    }

    @Test("keepBuild, and an unreadable configuration, keep the output")
    func configured() throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        try project(fixture, "service", days: 10)
        try fixture.write("service/.quality-gate.yml", "clean:\n  keepBuild: true\n")
        try project(fixture, "broken", days: 10)
        try fixture.write("broken/.quality-gate.yml", "clean:\n  keepBuilds: true\n")
        try age(fixture.url("service"), days: 10)
        try age(fixture.url("broken"), days: 10)

        let (_, items) = sweep(fixture)

        #expect(decision(items, fixture, "service/.build") == .keep(.configuredKeep))
        #expect(decision(items, fixture, "broken/.build") == .keep(.unreadableConfig))
    }

    @Test("Output holding tracked files is kept")
    func tracked() throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        try project(fixture, "p", days: 10)
        try fixture.git(["init", "-q"], in: "p")
        try fixture.git(["add", "-f", ".build/obj"], in: "p")
        try age(fixture.url("p"), days: 10)

        let (_, items) = sweep(fixture)

        #expect(decision(items, fixture, "p/.build") == .keep(.trackedFiles))
    }

    @Test("A project reached twice is counted once, and links are not followed")
    func counted() throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        try project(fixture, "real/p", days: 10)
        try FileManager.default.createSymbolicLink(
            at: fixture.url("real/alias"), withDestinationURL: fixture.url("real/p"))
        let root = fixture.url("real").path

        let (_, items) = sweep(fixture, roots: [root, root])

        #expect(items.count == 1)
    }

    @Test("An item that came into use after planning is not removed")
    func rechecked() throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        try project(fixture, "p", days: 10)
        let (_, items) = sweep(fixture)
        let later = BuildSweep(
            options: .init(roots: [fixture.root.path]),
            probe: StubProbe(snapshotValue: UsageSnapshot(
                workingDirectories: [fixture.url("p").path], commandLines: [])),
            now: now)

        let results = later.apply(items)

        #expect(results.map(\.outcome) == [.kept(.inUse)])
        #expect(fixture.exists("p/.build/obj"))
    }

    @Test("--dry-run and --preview beat --apply")
    func applyFlag() {
        #expect(CleanupFlags.shouldApply(apply: true, arguments: ["quality-gate", "clean", "sweep", "--apply"]))
        #expect(!CleanupFlags.shouldApply(apply: false, arguments: ["quality-gate", "clean", "sweep"]))
        #expect(!CleanupFlags.shouldApply(apply: true, arguments: ["quality-gate", "--dry-run", "clean", "sweep"]))
        #expect(!CleanupFlags.shouldApply(apply: true, arguments: ["quality-gate", "clean", "--preview", "sweep"]))
    }
}
