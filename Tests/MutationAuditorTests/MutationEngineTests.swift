import Foundation
import Synchronization
import Testing
@testable import MutationAuditor

/// A shell that never builds: `swift test` passes or fails by reading the clone's copy of the file under test, so a
/// fixture can say by hand which mutants its "tests" catch.
final class FakeShell: MutationShell {
    struct Call: Sendable {
        let executable: String
        let arguments: [String]
        let timeout: Double
    }

    let calls = Mutex<[Call]>([])
    let respond: @Sendable (_ arguments: [String], _ clone: String, _ timeout: Double) -> StepResult

    init(respond: @escaping @Sendable (_ arguments: [String], _ clone: String, _ timeout: Double) -> StepResult) {
        self.respond = respond
    }

    func run(_ executable: String, _ arguments: [String], in directory: String, timeout: Double) -> StepResult {
        calls.withLock { $0.append(Call(executable: executable, arguments: arguments, timeout: timeout)) }
        if executable.hasSuffix("git") { return StepResult(exitCode: 128, timedOut: false, seconds: 0, log: "not a repository") }
        return respond(arguments, directory, timeout)
    }

    var mutantTestRuns: Int {
        calls.withLock { $0.filter { $0.arguments.first == "test" && !$0.arguments.contains("--enable-code-coverage") }.count }
    }
}

/// A package on disk with one source file and the scaffolding the engine looks for (products, a profile, a bundle).
struct EngineFixture {
    let root: URL
    let bin: URL
    static let file = "Sources/M/F.swift"

    init(source: String, testTargets: String = #"{"name":"MTests","type":"test","path":"Tests/MTests","target_dependencies":["M"]}"#) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("qg-mut-engine-\(UUID().uuidString)")
        bin = root.appendingPathComponent("products")
        let manager = FileManager.default
        try manager.createDirectory(at: root.appendingPathComponent("Sources/M"), withIntermediateDirectories: true)
        try manager.createDirectory(at: root.appendingPathComponent("Tests/MTests"), withIntermediateDirectories: true)
        try manager.createDirectory(at: bin.appendingPathComponent("codecov"), withIntermediateDirectories: true)
        try manager.createDirectory(at: bin.appendingPathComponent("MTests.xctest/Contents/MacOS"), withIntermediateDirectories: true)
        try Data("// swift-tools-version: 6.0\n".utf8).write(to: root.appendingPathComponent("Package.swift"))
        try Data(source.utf8).write(to: root.appendingPathComponent(Self.file))
        try Data("// tests\n".utf8).write(to: root.appendingPathComponent("Tests/MTests/T.swift"))
        try Data().write(to: bin.appendingPathComponent("codecov/default.profdata"))
        try Data().write(to: bin.appendingPathComponent("MTests.xctest/Contents/MacOS/MTests"))
        self.testTargetsJSON = testTargets
    }

    let testTargetsJSON: String

    var describe: String {
        #"{"name":"P","targets":[{"name":"M","type":"library","path":"Sources/M"},"# + testTargetsJSON + "]}"
    }

    /// llvm-cov export marking `lines` (1-based) as executed and every other line of a 20-line file as not.
    func coverage(clone: String, lines: Set<Int>) -> String {
        let segments = (1...20).map { "[\($0),1,\(lines.contains($0) ? 1 : 0),true,true,false]" }.joined(separator: ",")
        return #"{"data":[{"files":[{"filename":""# + clone + "/" + Self.file + #"","segments":["# + segments + "]}]}]}"
    }

    func cleanUp() { try? FileManager.default.removeItem(at: root) } // silent: test cleanup

    /// A shell whose tests fail exactly when `kills` says so for the clone's current source.
    func shell(testsRan: Int = 3, covered: Set<Int> = [1, 2, 3, 4, 5], baselineRed: Bool = false,
               timesOut: @escaping @Sendable (String) -> Bool = { _ in false },
               kills: @escaping @Sendable (String) -> Bool) -> FakeShell {
        let describe = self.describe
        let bin = self.bin.path
        let fixture = self
        return FakeShell { arguments, clone, timeout in
            let source = (try? String(contentsOfFile: clone + "/" + EngineFixture.file, encoding: .utf8)) ?? "" // silent: a missing file reads as empty, which no fixture kills
            switch arguments.first {
            case "--version":
                return StepResult(exitCode: 0, timedOut: false, seconds: 0, log: "Swift version 6.4.3 (fixture)")
            case "package":
                return StepResult(exitCode: 0, timedOut: false, seconds: 0.1, log: describe)
            case "build":
                if arguments.contains("--show-bin-path") { return StepResult(exitCode: 0, timedOut: false, seconds: 0, log: bin) }
                return StepResult(exitCode: 0, timedOut: false, seconds: 1, log: "Build complete!")
            case "test":
                if timesOut(source) { return StepResult(exitCode: 124, timedOut: true, seconds: timeout, log: "") }
                let failed = baselineRed || kills(source)
                return StepResult(exitCode: failed ? 1 : 0, timedOut: false, seconds: 1,
                                  log: "Test run with \(testsRan) tests in 1 suite \(failed ? "failed" : "passed")")
            case "llvm-cov":
                return StepResult(exitCode: 0, timedOut: false, seconds: 0.1, log: fixture.coverage(clone: clone, lines: covered))
            default:
                return StepResult(exitCode: 1, timedOut: false, seconds: 0, log: "unexpected \(arguments)")
            }
        }
    }

    func engine(_ shell: FakeShell) -> MutationEngine {
        MutationEngine(root: root.path, shell: shell, swift: "/usr/bin/swift", clock: { 0 })
    }
}

@Suite("MutationEngine")
struct MutationEngineTests {

    static let isAdult = "func isAdult(_ age: Int) -> Bool {\n    age >= 18\n}\n"

    private func outcomes(_ report: MutationReport) -> [String] {
        report.results.map { "\($0.mutant.original)->\($0.mutant.replacement) \($0.outcome.rawValue)" }
    }

    @Test("a test that misses the boundary lets the boundary mutant survive and kills the constant one")
    func boundarySurvives() throws {
        let fixture = try EngineFixture(source: Self.isAdult)
        defer { fixture.cleanUp() }
        // The "tests" check isAdult(5) and isAdult(30): only a change that moves the threshold far enough fails them,
        // which the constant 18 -> 19 does not either. Kill rule written by hand: the constant mutant is caught.
        let shell = fixture.shell { source in source.contains("19") }
        let report = fixture.engine(shell).run(MutationRequest(files: [EngineFixture.file], scope: "files", seed: 42))
        #expect(outcomes(report) == [">=->> survived", "18->19 killed"])
        let score = try #require(report.score)
        #expect(abs(score - 0.5) < 1e-9)
        #expect(report.complete)
        #expect(report.notAnalyzed.isEmpty)
    }

    @Test("a fresh clone missing other targets' test bundles is built once in full, then the baseline is retried")
    func missingBundlesBuiltOnce() throws {
        let fixture = try EngineFixture(source: Self.isAdult)
        defer { fixture.cleanUp() }
        let fullyBuilt = Mutex(false)
        let inner = fixture.shell { source in source.contains("19") }
        let shell = FakeShell { arguments, clone, timeout in
            if arguments.first == "build", arguments.contains("--build-tests") { fullyBuilt.withLock { $0 = true } }
            if arguments.first == "test", !fullyBuilt.withLock({ $0 }) {
                return StepResult(exitCode: 1, timedOut: false, seconds: 0.2, log:
                    "error: \(clone)/.build/out/Products/Debug/OtherTests.xctest doesn't exist in file system")
            }
            return inner.respond(arguments, clone, timeout)
        }
        let report = fixture.engine(shell).run(MutationRequest(files: [EngineFixture.file], scope: "files", seed: 42))
        #expect(outcomes(report) == [">=->> survived", "18->19 killed"])
        #expect(report.notAnalyzed.isEmpty)
        let fullBuilds = shell.calls.withLock { $0.filter { $0.arguments.contains("--build-tests") }.count }
        #expect(fullBuilds == 1)
    }

    @Test("the working tree is byte-for-byte the same after a run, and the clone is restored")
    func treeUntouched() throws {
        let fixture = try EngineFixture(source: Self.isAdult)
        defer { fixture.cleanUp() }
        let files = SourceTree.walk(root: fixture.root.path)
        let before = SourceTree.digest(root: fixture.root.path, files: files)
        let report = fixture.engine(fixture.shell { $0 != Self.isAdult }).run(MutationRequest(files: [EngineFixture.file], scope: "files", seed: 42))
        #expect(report.results.count == 2)
        #expect(SourceTree.digest(root: fixture.root.path, files: SourceTree.walk(root: fixture.root.path)) == before)
        #expect(ScratchClone(root: fixture.root.path).read(EngineFixture.file) == Self.isAdult)
    }

    @Test("a red baseline is not analyzed and no mutant runs")
    func redBaseline() throws {
        let fixture = try EngineFixture(source: Self.isAdult)
        defer { fixture.cleanUp() }
        let shell = fixture.shell(baselineRed: true) { _ in false }
        let report = fixture.engine(shell).run(MutationRequest(files: [EngineFixture.file], scope: "files", seed: 42))
        #expect(report.results.isEmpty)
        #expect(report.notAnalyzed.first?.reason.contains("baseline is red") == true)
        #expect(report.score == nil)
    }

    @Test("a baseline that ran no tests is not analyzed: swift test exits 0 when its filter matches nothing")
    func emptyBaseline() throws {
        let fixture = try EngineFixture(source: Self.isAdult)
        defer { fixture.cleanUp() }
        let report = fixture.engine(fixture.shell(testsRan: 0) { _ in false })
            .run(MutationRequest(files: [EngineFixture.file], scope: "files", seed: 42))
        #expect(report.results.isEmpty)
        #expect(report.notAnalyzed.first?.reason.contains("ran no tests") == true)
    }

    @Test("a mutant on a line no test executes is uncovered and not run")
    func uncovered() throws {
        let fixture = try EngineFixture(source: Self.isAdult)
        defer { fixture.cleanUp() }
        let shell = fixture.shell(covered: [1]) { $0 != Self.isAdult }
        let report = fixture.engine(shell).run(MutationRequest(files: [EngineFixture.file], scope: "files", seed: 42))
        #expect(report.results.map(\.outcome) == [.uncovered, .uncovered])
        #expect(shell.mutantTestRuns == 1, "only the repeatability run of the baseline")
    }

    @Test("an unchanged file with unchanged tests reuses every verdict and runs nothing new")
    func reuse() throws {
        let fixture = try EngineFixture(source: Self.isAdult)
        defer { fixture.cleanUp() }
        let request = MutationRequest(files: [EngineFixture.file], scope: "files", seed: 42)
        _ = fixture.engine(fixture.shell { $0.contains("19") }).run(request)
        let second = fixture.shell { $0.contains("19") }
        let report = fixture.engine(second).run(request)
        #expect(report.results.allSatisfy { $0.reused })
        #expect(outcomes(report) == [">=->> survived", "18->19 killed"])
        #expect(second.mutantTestRuns == 1, "only the baseline's repeatability run")
    }

    @Test("a changed test file invalidates the stored verdicts")
    func testChangeInvalidates() throws {
        let fixture = try EngineFixture(source: Self.isAdult)
        defer { fixture.cleanUp() }
        let request = MutationRequest(files: [EngineFixture.file], scope: "files", seed: 42)
        _ = fixture.engine(fixture.shell { $0.contains("19") }).run(request)
        try Data("// tests, now with isAdult(18)\n".utf8).write(to: fixture.root.appendingPathComponent("Tests/MTests/T.swift"))
        let report = fixture.engine(fixture.shell { $0 != Self.isAdult }).run(request)
        #expect(!report.results.contains { $0.reused })
        #expect(outcomes(report) == [">=->> killed", "18->19 killed"])
    }

    @Test("a timeout is believed only when the retry at twice the limit also times out")
    func timeoutConfirmed() throws {
        let fixture = try EngineFixture(source: Self.isAdult)
        defer { fixture.cleanUp() }
        let shell = fixture.shell(timesOut: { $0.contains("19") }) { _ in false }
        let report = fixture.engine(shell).run(MutationRequest(files: [EngineFixture.file], scope: "files", seed: 42))
        #expect(outcomes(report) == [">=->> survived", "18->19 timeout"])
        let limits = shell.calls.withLock { $0.filter { $0.arguments.first == "test" && !$0.arguments.contains("--enable-code-coverage") }.map(\.timeout) }
        // The repeatability run, the survivor, then the constant mutant at its limit and at twice it.
        #expect(limits.count == 4)
        // Each test step gets the limit less the 1 s its build took.
        #expect(abs((limits[3] + 1) - 2 * (limits[2] + 1)) < 1e-6)
    }

    @Test("maxMutantsPerRun takes a seeded sample and marks the run incomplete")
    func cap() throws {
        let fixture = try EngineFixture(source: "func f(a: Int, b: Int) -> Bool {\n    a + b > 3 && a != b\n}\n")
        defer { fixture.cleanUp() }
        let request = MutationRequest(files: [EngineFixture.file], scope: "files", maxMutants: 2, seed: 7)
        let original = "func f(a: Int, b: Int) -> Bool {\n    a + b > 3 && a != b\n}\n"
        let first = fixture.engine(fixture.shell { $0 != original }).run(request)
        #expect(!first.complete)
        #expect(first.results.count == 2)
        let again = try EngineFixture(source: "func f(a: Int, b: Int) -> Bool {\n    a + b > 3 && a != b\n}\n")
        defer { again.cleanUp() }
        let second = again.engine(again.shell { $0 != original }).run(request)
        #expect(first.results.map(\.mutant.id) == second.results.map(\.mutant.id))
    }

    @Test("a target no test depends on reports every mutant uncovered")
    func noTests() throws {
        let fixture = try EngineFixture(source: Self.isAdult, testTargets: #"{"name":"OtherTests","type":"test","path":"Tests/OtherTests","target_dependencies":[]}"#)
        defer { fixture.cleanUp() }
        let report = fixture.engine(fixture.shell { _ in true }).run(MutationRequest(files: [EngineFixture.file], scope: "files", seed: 42))
        #expect(report.results.map(\.outcome) == [.uncovered, .uncovered])
        #expect(report.notes.contains { $0.contains("no test target depends on it") })
    }

    @Test("a live run's claim on the work directory is respected")
    func heldClaim() throws {
        let fixture = try EngineFixture(source: Self.isAdult)
        defer { fixture.cleanUp() }
        let path = ScratchClone.workDirectory(root: fixture.root.path)
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        // pid 1 (launchd) is always alive and is never this process.
        try Data(#"{"pid":1,"started":"2026-12-29T00:00:00Z"}"#.utf8).write(to: URL(fileURLWithPath: path + "/owner.json"))
        let report = fixture.engine(fixture.shell { _ in true }).run(MutationRequest(files: [EngineFixture.file], scope: "files", seed: 42))
        #expect(report.results.isEmpty)
        #expect(report.notAnalyzed.first?.reason.contains("pid 1") == true)
    }
}

@Suite("SourceTree")
struct SourceTreeTests {

    @Test("build products are never part of the tree, even when nothing ignores them")
    func buildProductsExcluded() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("qg-mut-tree-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) } // silent: test cleanup
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".build/gate-mutation"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Sources/M"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: root.appendingPathComponent(".build/gate-mutation/owner.json"))
        try Data("x".utf8).write(to: root.appendingPathComponent("Sources/M/F.swift"))
        // git ls-files without a .gitignore lists .build as untracked; the tree must not.
        let listing = ListingShell(log: ".build/gate-mutation/owner.json\0Sources/M/F.swift\0")
        #expect(SourceTree.files(root: root.path, shell: listing) == ["Sources/M/F.swift"])
    }
}

/// A shell whose `git ls-files` prints a fixed listing.
struct ListingShell: MutationShell {
    let log: String
    func run(_ executable: String, _ arguments: [String], in directory: String, timeout: Double) -> StepResult {
        StepResult(exitCode: 0, timedOut: false, seconds: 0, log: log)
    }
}
