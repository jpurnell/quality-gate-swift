import Foundation
import Testing
@testable import QualityGateCore

/// The boundaries of ``BaselineLedger``: the exact hash spelling, a path equal to its root, a
/// debt expiring at the instant it is judged, and the order of equal expiries.
@Suite("BaselineLedger boundaries")
struct BaselineLedgerMutationTests {

    private static let recorded = Date(timeIntervalSince1970: 1_700_000_000)
    private static let due = Date(timeIntervalSince1970: 1_700_086_400)

    private static func record(_ hash: String, expiresAt: Date, path: String? = nil) -> BaselineRecord {
        BaselineRecord(ruleId: "r", contentHash: hash, filePath: path, recordedAt: recorded, expiresAt: expiresAt)
    }

    /// A fresh directory holding `files` (relative paths, created empty).
    private static func root(with files: [String]) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("baseline-mutation-\(UUID().uuidString)", isDirectory: true)
        for file in files {
            let url = root.appendingPathComponent(file)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: url)
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    @Test("the hash is lowercase hex, two digits per byte, of rule \\u{1F} message")
    func hashSpelling() {
        // `printf 'r\x1fm' | shasum -a 256` — it includes bytes below 0x10 (07, 08), which
        // need their leading zero.
        let diagnostic = Diagnostic(severity: .warning, message: "m", ruleId: "r")
        #expect(BaselineLedger.contentHash(for: diagnostic)
            == "ab28f1a607128708ac411e3997ee9b449d91233c056bc07961a28e816ed7dfe2")
    }

    @Test("the root itself is not inside the root")
    func rootIsNotInside() {
        let root = URL(fileURLWithPath: "/baseline/root")
        #expect(BaselineLedger.repoRelativePath("/baseline/root", projectRoot: root) == nil)
        #expect(BaselineLedger.repoRelativePath("/baseline/root/A.swift", projectRoot: root) == "A.swift")
    }

    @Test("a revealed root claims only longer paths that begin with it")
    func revealedRootBoundaries() throws {
        let root = try Self.root(with: ["Sources/A.swift"])
        defer { try? FileManager.default.removeItem(at: root) } // silent: temporary fixture cleanup
        let ledger = BaselineLedger(records: [
            Self.record("1", expiresAt: Self.due, path: "/old/root/Sources/A.swift"),
            Self.record("2", expiresAt: Self.due, path: "/old/root"),
            Self.record("3", expiresAt: Self.due, path: "/elsewhere/deep/x/y.swift"),
            Self.record("4", expiresAt: Self.due, path: "/old/root/Gone.swift"),
        ])
        let result = ledger.relativized(projectRoot: root)
        #expect(result.ledger.records.map(\.filePath)
            == ["Sources/A.swift", "/old/root", "/elsewhere/deep/x/y.swift", "Gone.swift"])
        #expect(result.rewritten == 2)
        #expect(result.unresolved == ["/old/root", "/elsewhere/deep/x/y.swift"])
    }

    @Test("the longest suffix tried is the whole path below /")
    func wholePathSuffix() throws {
        let root = try Self.root(with: ["Sources/A.swift"])
        defer { try? FileManager.default.removeItem(at: root) } // silent: temporary fixture cleanup
        let result = BaselineLedger(records: [Self.record("1", expiresAt: Self.due, path: "/Sources/A.swift")])
            .relativized(projectRoot: root)
        #expect(result.ledger.records.map(\.filePath) == ["Sources/A.swift"])
        #expect(result.unresolved.isEmpty)
    }

    @Test("a file directly below / resolves by its name")
    func singleComponentSuffix() throws {
        let root = try Self.root(with: ["A.swift"])
        defer { try? FileManager.default.removeItem(at: root) } // silent: temporary fixture cleanup
        let result = BaselineLedger(records: [Self.record("1", expiresAt: Self.due, path: "/A.swift")])
            .relativized(projectRoot: root)
        #expect(result.ledger.records.map(\.filePath) == ["A.swift"])
        #expect(result.rewritten == 1)
    }

    @Test("a debt judged at the instant it expires is still baselined")
    func expiryInstant() {
        let diagnostic = Diagnostic(severity: .warning, message: "m", ruleId: "r")
        let ledger = BaselineLedger(records: [
            Self.record(BaselineLedger.contentHash(for: diagnostic), expiresAt: Self.due),
        ])
        #expect(ledger.disposition(of: diagnostic, now: Self.due) == .baselined(expiresAt: Self.due))
        #expect(ledger.disposition(of: diagnostic, now: Self.due.addingTimeInterval(1))
            == .reVerify(expiredAt: Self.due))
    }

    @Test("the queue holds debts due now, oldest first, equal expiries in ledger order")
    func reVerifyQueueOrder() {
        let earlier = Self.due.addingTimeInterval(-3_600)
        let later = Self.due.addingTimeInterval(3_600)
        let ledger = BaselineLedger(records: [
            Self.record("a", expiresAt: Self.due),
            Self.record("b", expiresAt: Self.due),
            Self.record("c", expiresAt: earlier),
            Self.record("d", expiresAt: later),
        ])
        #expect(ledger.reVerifyQueue(now: Self.due).map(\.contentHash) == ["c", "a", "b"])
    }
}
