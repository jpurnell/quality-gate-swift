import Foundation
import Testing
@testable import MutationAuditor

@Suite("EquivalenceLedger")
struct EquivalenceLedgerTests {

    private func package(_ source: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("qg-mut-ledger-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Sources/M"), withIntermediateDirectories: true)
        try Data(source.utf8).write(to: root.appendingPathComponent("Sources/M/F.swift"))
        return root
    }

    private func report(for mutant: Mutant, outcome: MutantClass = .survived) -> MutationReport {
        var report = MutationReport(scope: "files", seed: 42, toolchain: "fixture")
        report.filesInScope = [mutant.file]
        report.results = [MutantResult(mutant: mutant, outcome: outcome, seconds: 1, tests: ["MTests"], reused: false)]
        return report
    }

    static let source = "func f(d: Int) -> Int {\n    return d > 0 ? d : 0\n}\n"
    static let reason = "At zero both branches return zero, so the strict and non-strict comparisons agree everywhere."

    private func boundary() throws -> Mutant {
        try #require(MutantEnumerator.enumerate(source: Self.source, file: "Sources/M/F.swift").mutants.first { $0.op == .boundary })
    }

    @Test("a valid acknowledgement marks the survivor and leaves it out of the score, listed")
    func acknowledged() throws {
        let root = try package(Self.source)
        defer { try? FileManager.default.removeItem(at: root) } // silent: test cleanup
        var ledger = EquivalenceLedger()
        try ledger.acknowledge(mutant: try boundary().id, justification: Self.reason, root: root.path)
        let (marked, diagnostics) = ledger.apply(to: report(for: try boundary()), root: root.path)
        #expect(marked.results.first?.acknowledgedEquivalent == true)
        #expect(marked.score == nil)
        #expect(diagnostics.map(\.ruleId) == ["mutation.equivalent"])
    }

    @Test("an acknowledgement expires when the file changes")
    func expires() throws {
        let root = try package(Self.source)
        defer { try? FileManager.default.removeItem(at: root) } // silent: test cleanup
        var ledger = EquivalenceLedger()
        try ledger.acknowledge(mutant: try boundary().id, justification: Self.reason, root: root.path)
        try Data((Self.source + "// edited\n").utf8).write(to: root.appendingPathComponent("Sources/M/F.swift"))
        let (marked, diagnostics) = ledger.apply(to: report(for: try boundary()), root: root.path)
        #expect(marked.results.first?.acknowledgedEquivalent == false)
        #expect(diagnostics.map(\.ruleId) == ["mutation.equivalent-stale"])
    }

    @Test("a weak justification is refused when made, and when found in a hand-edited ledger")
    func weak() throws {
        let root = try package(Self.source)
        defer { try? FileManager.default.removeItem(at: root) } // silent: test cleanup
        var ledger = EquivalenceLedger()
        #expect(throws: EquivalenceLedger.Refusal.self) {
            try ledger.acknowledge(mutant: try boundary().id, justification: "it is fine", root: root.path)
        }
        let digest = SourceTree.contentDigest(Data(Self.source.utf8))
        let edited = EquivalenceLedger(equivalents: [.init(mutant: try boundary().id, fileDigest: digest, justification: "fine")])
        let (marked, diagnostics) = edited.apply(to: report(for: try boundary()), root: root.path)
        #expect(marked.results.first?.acknowledgedEquivalent == false)
        #expect(diagnostics.map(\.ruleId) == ["mutation.equivalent-unjustified"])
    }

    @Test("the ledger round-trips through its file")
    func persistence() throws {
        let root = try package(Self.source)
        defer { try? FileManager.default.removeItem(at: root) } // silent: test cleanup
        var ledger = EquivalenceLedger()
        try ledger.acknowledge(mutant: try boundary().id, justification: Self.reason, root: root.path)
        try ledger.save(root: root.path)
        #expect(EquivalenceLedger.load(root: root.path) == ledger)
    }
}

@Suite("MutationDiagnostics")
struct MutationDiagnosticsTests {

    @Test("a run that examined nothing is a warning, never a pass or a skip")
    func nothingExamined() {
        let report = MutationReport(scope: "changed", seed: 42, toolchain: "fixture")
        let diagnostics = MutationDiagnostics.mutants(report, emptyScopeReason: "no changed Swift source file")
        #expect(diagnostics.map(\.ruleId) == ["mutation.nothing-examined"])
        #expect(diagnostics.first?.severity == .warning)
    }

    @Test("one warning per survivor at its place, one note per uncovered line, and the summary always")
    func survivorsAndUncovered() throws {
        let mutants = MutantEnumerator.enumerate(source: "func f(a: Int) -> Bool {\n    a >= 18\n}\n", file: "Sources/M/F.swift").mutants
        var report = MutationReport(scope: "files", seed: 42, toolchain: "fixture")
        report.filesInScope = ["Sources/M/F.swift"]
        report.results = [
            MutantResult(mutant: mutants[0], outcome: .survived, seconds: 1, tests: ["MTests"], reused: false),
            MutantResult(mutant: mutants[1], outcome: .uncovered, seconds: 0, tests: ["MTests"], reused: false),
        ]
        let diagnostics = MutationDiagnostics.mutants(report, emptyScopeReason: "")
        let survivor = try #require(diagnostics.first { $0.ruleId == "mutation.survived" })
        #expect(survivor.severity == .warning)
        #expect(survivor.lineNumber == 2 && survivor.columnNumber == 7)
        #expect(survivor.message.contains("`>=` → `>`"))
        #expect(survivor.suggestedFix?.hasPrefix("Test `f(a:)` with `a` = 18") == true)
        let uncovered = try #require(diagnostics.first { $0.ruleId == "mutation.uncovered" })
        #expect(uncovered.suggestedFix == "No test reaches this line: add one that calls `f(a:)`.")
        #expect(diagnostics.filter { $0.ruleId == "mutation.uncovered" }.count == 1)
        #expect(diagnostics.contains { $0.ruleId == "mutation.summary" && $0.message.contains("1 survived") })
        #expect(diagnostics.contains { $0.ruleId == "mutation.coverage" })
    }

    @Test("an incomplete run says so as a warning")
    func incomplete() {
        var report = MutationReport(scope: "files", seed: 42, toolchain: "fixture")
        report.filesInScope = ["Sources/M/F.swift"]
        report.complete = false
        report.incompleteReason = "maxMinutes reached"
        #expect(MutationDiagnostics.mutants(report, emptyScopeReason: "").contains { $0.ruleId == "mutation.incomplete" && $0.severity == .warning })
    }

    @Test("a fix whose test passes on the parent is a warning at the test file")
    func notReproduced() {
        let commit = RegressionValidator.CommitResult(
            sha: String(repeating: "a", count: 40), subject: "fix: off by one", verdict: .notReproduced,
            files: [.init(path: "Tests/MTests/FTests.swift", verdict: .notReproduced, suites: ["FTests"])], detail: nil, seconds: 3)
        let diagnostics = MutationDiagnostics.regression([commit], range: "a..b")
        #expect(diagnostics.first?.ruleId == "mutation.regression-not-reproduced")
        #expect(diagnostics.first?.filePath == "Tests/MTests/FTests.swift")
        #expect(diagnostics.last?.ruleId == "mutation.regression-summary")
    }

    @Test("a file tried alone that did not compile is noted even when another file decided the verdict")
    func perFileUnbuildableNoted() {
        let commit = RegressionValidator.CommitResult(
            sha: String(repeating: "b", count: 40), subject: "fix: seniors", verdict: .notReproduced,
            files: [.init(path: "Tests/MTests/SeniorTests.swift", verdict: .unbuildable, suites: ["SeniorTests"]),
                    .init(path: "Tests/MTests/MoreTests.swift", verdict: .notReproduced, suites: ["MoreTests"])],
            detail: nil, seconds: 3)
        let rules = MutationDiagnostics.regression([commit], range: "b").map { "\($0.ruleId ?? "") \($0.filePath ?? "")" }
        #expect(rules == [
            "mutation.regression-not-reproduced Tests/MTests/MoreTests.swift",
            "mutation.regression-unbuildable Tests/MTests/SeniorTests.swift",
            "mutation.regression-summary ",
        ])
    }

    @Test("only Swift sources outside tests and the manifest are mutable", arguments: [
        ("Sources/M/F.swift", true), ("Tests/MTests/F.swift", false), ("Package.swift", false),
        ("Package@swift-6.0.swift", false), ("Sources/M/README.md", false), ("Sources/M/FTests.swift", false),
    ])
    func mutable(file: String, expected: Bool) {
        #expect(MutationAuditor.isMutable(file) == expected)
    }
}
