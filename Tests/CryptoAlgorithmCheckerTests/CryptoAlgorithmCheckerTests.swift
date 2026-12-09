import Foundation
import Testing
import QualityGateCore
@testable import CryptoAlgorithmChecker

/// The `crypto-algorithm` checker: sites against an inventory, and the report-only contract.
///
/// Contract under test: a flagged algorithm outside test code is a note unless an inventory
/// entry whose `sourcePatterns` match the file is still in date; a missing or unusable
/// inventory covers nothing; and no outcome is ever a warning, an error or a failed status.
@Suite("CryptoAlgorithmChecker")
struct CryptoAlgorithmCheckerTests {

    // MARK: - Fixtures

    /// One source per rule, each producing exactly one site of that rule.
    static let fixtures: [(rule: String, source: String)] = [
        (CryptoAlgorithmRule.classicalCurve, "let key = P256.Signing.PrivateKey()"),
        (CryptoAlgorithmRule.classicalCurve, "let key = Curve25519.KeyAgreement.PrivateKey()"),
        (CryptoAlgorithmRule.insecurePrimitive, "let digest = Insecure.SHA1.hash(data: data)"),
        (CryptoAlgorithmRule.tlsClassicalGroup, "configuration.curves = [.x25519_MLKEM768, .x25519]"),
        (CryptoAlgorithmRule.tlsHybridMissing, "configuration.curves = [.secp384r1]"),
        (CryptoAlgorithmRule.rsaKeySize, "let key = try _RSA.Signing.PrivateKey(keySize: .bits2048)"),
    ]

    private static let path = "Sources/App/Keys.swift"
    private static let inventoryPath = "/project/cryptography-inventory.json"

    private func file(_ source: String, at relativePath: String = path) -> CryptoAlgorithmChecker.SourceFile {
        CryptoAlgorithmChecker.SourceFile(
            relativePath: relativePath, absolutePath: "/project/" + relativePath, source: source)
    }

    private func evaluate(
        _ files: [CryptoAlgorithmChecker.SourceFile],
        inventory: InventoryState = .missing,
        today: String = "2026-12-08"
    ) throws -> [Diagnostic] {
        CryptoAlgorithmChecker.evaluate(
            files: files, inventory: inventory, inventoryPath: Self.inventoryPath,
            today: try InventoryFixtures.date(today))
    }

    private func findings(_ diagnostics: [Diagnostic]) -> [Diagnostic] {
        diagnostics.filter { $0.ruleId != CryptoAlgorithmRule.coverage }
    }

    // MARK: - Each flagged pattern

    @Test("each flagged pattern is reported as a note when there is no inventory", arguments: fixtures.indices)
    func flagged(index: Int) throws {
        let fixture = Self.fixtures[index]
        let found = findings(try evaluate([file(fixture.source)]))
        #expect(found.count == 1)
        let diagnostic = try #require(found.first)
        #expect(diagnostic.ruleId == fixture.rule)
        #expect(diagnostic.severity == .note)
        #expect(diagnostic.filePath == "/project/Sources/App/Keys.swift")
        #expect(diagnostic.lineNumber == 1)
        #expect(diagnostic.message.contains("there is no cryptography-inventory.json"))
    }

    // MARK: - Each inventory-matched exception

    @Test("each flagged pattern is covered by an in-date entry naming its file", arguments: fixtures.indices)
    func covered(index: Int) throws {
        let fixture = Self.fixtures[index]
        let inventory = try InventoryFixtures.inventory(patterns: [Self.path])
        let diagnostics = try evaluate([file(fixture.source)], inventory: .loaded(inventory))
        #expect(findings(diagnostics).isEmpty)
        let coverage = try #require(diagnostics.first { $0.ruleId == CryptoAlgorithmRule.coverage })
        #expect(coverage.severity == .note)
        #expect(coverage.message.contains("0 reported"))
        #expect(coverage.message.contains("1 covered"))
    }

    @Test("an entry naming another file does not cover this one")
    func unmatched() throws {
        let inventory = try InventoryFixtures.inventory(patterns: ["Sources/App/Other.swift"])
        let found = findings(try evaluate([file("let key = P256.Signing.PrivateKey()")], inventory: .loaded(inventory)))
        #expect(found.count == 1)
        #expect(try #require(found.first).message.contains("no cryptography-inventory.json entry's sourcePatterns match this file"))
    }

    // MARK: - Expiry

    @Test("an entry covers on its reviewBy date")
    func coversOnReviewBy() throws {
        let inventory = try InventoryFixtures.inventory(reviewBy: "2027-06-30", patterns: [Self.path])
        let diagnostics = try evaluate(
            [file("let key = P256.Signing.PrivateKey()")], inventory: .loaded(inventory), today: "2027-06-30")
        #expect(findings(diagnostics).isEmpty)
    }

    @Test("an entry past its reviewBy date no longer covers, and the message says so")
    func expired() throws {
        let inventory = try InventoryFixtures.inventory(reviewBy: "2027-06-30", patterns: [Self.path])
        let found = findings(try evaluate(
            [file("let key = P256.Signing.PrivateKey()")], inventory: .loaded(inventory), today: "2027-07-01"))
        #expect(found.count == 1)
        let message = try #require(found.first).message
        #expect(message.contains("'apns-auth-key'"))
        #expect(message.contains("reviewBy date 2027-06-30 has passed"))
        #expect(message.contains("2027-07-01"))
        #expect(message.contains("no longer covers"))
    }

    // MARK: - An inventory that cannot be used

    @Test("a malformed inventory is reported once, by reason, and covers nothing")
    func malformed() throws {
        let diagnostics = try evaluate(
            [file("let key = P256.Signing.PrivateKey()")],
            inventory: .malformed(.fieldMissing(entry: "'apns-auth-key'", field: "owner")))
        let problems = diagnostics.filter { $0.ruleId == CryptoAlgorithmRule.inventoryMalformed }
        #expect(problems.count == 1)
        let problem = try #require(problems.first)
        #expect(problem.severity == .note)
        #expect(problem.filePath == Self.inventoryPath)
        #expect(problem.message.contains("owner"))
        #expect(problem.message.contains("'apns-auth-key'"))

        let sites = diagnostics.filter { $0.ruleId == CryptoAlgorithmRule.classicalCurve }
        #expect(sites.count == 1)
        #expect(try #require(sites.first).message.contains("could not be used"))
    }

    @Test("a malformed inventory is reported even when no site was found")
    func malformedWithoutSites() throws {
        let diagnostics = try evaluate([file("let x = 1")], inventory: .malformed(.notAnObject))
        #expect(diagnostics.contains { $0.ruleId == CryptoAlgorithmRule.inventoryMalformed })
    }

    // MARK: - Test code

    @Test("test code is not reported", arguments: [
        "Tests/AppTests/KeysTests.swift",
        "Tests/Support/Fixtures.swift",
        "Packages/Core/Tests/CoreTests/KeyTests.swift",
        "AppUITests/LoginTests.swift",
        "Sources/AppTests/Helper.swift",
    ])
    func testCodeIsNotReported(path: String) throws {
        #expect(CryptoAlgorithmChecker.isTestCode(path))
        #expect(try evaluate([file("let key = P256.Signing.PrivateKey()", at: path)]).isEmpty)
    }

    @Test("a production path that merely mentions tests is still reported", arguments: [
        "Sources/App/Keys.swift",
        "Sources/TestSupport/Keys.swift",
        "Sources/App/KeysTests.swift",
        "Sources/Attestation/Keys.swift",
    ])
    func productionPath(path: String) throws {
        #expect(!CryptoAlgorithmChecker.isTestCode(path))
        #expect(findings(try evaluate([file("let key = P256.Signing.PrivateKey()", at: path)])).count == 1)
    }

    // MARK: - Shape of a run

    @Test("a project with nothing to say is silent")
    func silentWhenClean() throws {
        #expect(try evaluate([file("let digest = SHA256.hash(data: data)")]).isEmpty)
    }

    @Test("findings are ordered by file then line, with the coverage note last")
    func ordering() throws {
        let diagnostics = try evaluate([
            file("let a = 1\nlet key = P256.Signing.PrivateKey()", at: "Sources/B/Second.swift"),
            file("let digest = Insecure.MD5.hash(data: data)\nlet key = Curve25519.Signing.PrivateKey()",
                 at: "Sources/A/First.swift"),
        ])
        #expect(diagnostics.map(\.ruleId) == [
            CryptoAlgorithmRule.insecurePrimitive, CryptoAlgorithmRule.classicalCurve,
            CryptoAlgorithmRule.classicalCurve, CryptoAlgorithmRule.coverage,
        ])
        #expect(diagnostics.prefix(3).map(\.lineNumber) == [1, 2, 2])
        let coverage = try #require(diagnostics.last)
        #expect(coverage.message.contains("2 Swift files"))
        #expect(coverage.message.contains("3 reported"))
        #expect(coverage.message.contains("0 covered"))
    }

    // MARK: - The fenced ES256

    /// One source per form of the fenced ES256, each producing exactly one site.
    static let fencedFixtures: [(subject: String, source: String)] = [
        ("DictatedES256Signer", "let signer = try DictatedES256Signer(pemRepresentation: issued)"),
        ("SignatureAlgorithm.ecdsaP256SHA256", "let algorithm = SignatureAlgorithm.ecdsaP256SHA256"),
        (".ecdsaP256SHA256", "import SwiftSigning; let policy = Policy(algorithm: .ecdsaP256SHA256)"),
    ]

    @Test("each form of the fenced ES256 is a classical-curve note that says what it is", arguments: fencedFixtures.indices)
    func fencedIsReported(index: Int) throws {
        let fixture = Self.fencedFixtures[index]
        let found = findings(try evaluate([file(fixture.source)]))
        #expect(found.count == 1)
        let diagnostic = try #require(found.first)
        #expect(diagnostic.ruleId == CryptoAlgorithmRule.classicalCurve)
        #expect(diagnostic.severity == .note)
        #expect(diagnostic.message.contains("`\(fixture.subject)`"))
        #expect(diagnostic.message.contains("fenced ES256"))
        #expect(diagnostic.message.contains("a counterparty dictates"))
        #expect(diagnostic.message.contains("needs an inventory entry with a review date"))
        #expect(diagnostic.message.contains("there is no cryptography-inventory.json"))
        let fix = try #require(diagnostic.suggestedFix)
        #expect(fix.contains("cryptography-inventory.json"))
        #expect(fix.contains("reviewBy"))
    }

    @Test("each form is covered by an in-date entry naming its file, as any other finding is", arguments: fencedFixtures.indices)
    func fencedIsCovered(index: Int) throws {
        let inventory = try InventoryFixtures.inventory(patterns: [Self.path])
        let diagnostics = try evaluate([file(Self.fencedFixtures[index].source)], inventory: .loaded(inventory))
        #expect(findings(diagnostics).isEmpty)
        let coverage = try #require(diagnostics.first { $0.ruleId == CryptoAlgorithmRule.coverage })
        #expect(coverage.message.contains("0 reported"))
        #expect(coverage.message.contains("1 covered"))
    }

    @Test("an entry naming another file does not cover the fenced signer")
    func fencedNeedsItsOwnEntry() throws {
        let inventory = try InventoryFixtures.inventory(patterns: ["Sources/Other/**"])
        let found = findings(try evaluate([file(Self.fencedFixtures[0].source)], inventory: .loaded(inventory)))
        #expect(found.count == 1)
        #expect(try #require(found.first).message.contains("sourcePatterns match this file"))
    }

    @Test("the fenced signer in test code is not reported")
    func fencedInTestsIsNotReported() throws {
        let found = findings(try evaluate([
            file(Self.fencedFixtures[0].source, at: "Tests/AppTests/SigningTests.swift"),
        ]))
        #expect(found.isEmpty)
    }

    @Test("every message names what was written")
    func messagesNameTheSubject() throws {
        let expected = ["`P256.Signing`", "`Curve25519.KeyAgreement`", "`Insecure.SHA1`", "`.x25519`",
                        "`.x25519_MLKEM768`", "2048"]
        for (fixture, subject) in zip(Self.fixtures, expected) {
            let found = findings(try evaluate([file(fixture.source)]))
            #expect(try #require(found.first).message.contains(subject))
        }
    }

    @Test("every finding suggests the remedy for its rule and the inventory")
    func suggestedFixes() throws {
        let expected = ["post-quantum or hybrid", "post-quantum or hybrid", "SHA-256", "`.x25519_MLKEM768`",
                        "`.x25519_MLKEM768`", "3072 bits"]
        for (fixture, remedy) in zip(Self.fixtures, expected) {
            let finding = try #require(findings(try evaluate([file(fixture.source)])).first)
            let fix = try #require(finding.suggestedFix)
            #expect(fix.contains(remedy))
            #expect(fix.contains("cryptography-inventory.json"))
        }
    }

    // MARK: - The checker, on disk

    /// Writes `files` (relative path → contents) into a fresh directory and runs the checker
    /// there with the clock held at `today`.
    private func run(_ files: [String: String], today: String = "2026-12-08") async throws -> CheckResult {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crypto-algorithm-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            do {
                try FileManager.default.removeItem(at: root)
            } catch {
                Issue.record("could not remove \(root.path): \(error)")
            }
        }
        for (relative, contents) in files {
            let url = root.appendingPathComponent(relative)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(contents.utf8).write(to: url)
        }
        let instant = try InventoryFixtures.instant(today, plus: 43_200)
        var configuration = Configuration()
        configuration.projectRoot = root
        return try await CryptoAlgorithmChecker(now: { instant }).check(configuration: configuration)
    }

    private static let production = "import Crypto\nlet key = P256.Signing.PrivateKey()\n"

    @Test("with no inventory file every site is reported, and the run still passes")
    func onDiskMissingInventory() async throws {
        let result = try await run([
            "Sources/App/Keys.swift": Self.production,
            "Tests/AppTests/KeysTests.swift": Self.production,
        ])
        #expect(result.checkerId == "crypto-algorithm")
        #expect(result.status == .passed)
        let found = findings(result.diagnostics)
        #expect(found.count == 1)
        let diagnostic = try #require(found.first)
        #expect(diagnostic.ruleId == CryptoAlgorithmRule.classicalCurve)
        #expect(diagnostic.lineNumber == 2)
        #expect(try #require(diagnostic.filePath).hasSuffix("/Sources/App/Keys.swift"))
    }

    @Test("an inventory at the project root covers the file it names")
    func onDiskCovered() async throws {
        let inventory = InventoryFixtures.document(entries: [
            InventoryFixtures.entryJSON(sourcePatterns: "[\"Sources/App/*.swift\"]"),
        ])
        let result = try await run([
            "Sources/App/Keys.swift": Self.production,
            "cryptography-inventory.json": inventory,
        ])
        #expect(result.status == .passed)
        #expect(findings(result.diagnostics).isEmpty)
    }

    @Test("the same inventory stops covering the day after reviewBy")
    func onDiskExpired() async throws {
        let inventory = InventoryFixtures.document(entries: [
            InventoryFixtures.entryJSON(reviewBy: "2027-06-30", sourcePatterns: "[\"Sources/App/*.swift\"]"),
        ])
        let files = ["Sources/App/Keys.swift": Self.production, "cryptography-inventory.json": inventory]
        #expect(findings(try await run(files, today: "2027-06-30").diagnostics).isEmpty)
        let after = try await run(files, today: "2027-07-01")
        #expect(after.status == .passed)
        #expect(findings(after.diagnostics).count == 1)
    }

    @Test("a malformed inventory on disk is a note, not a crash or a failure")
    func onDiskMalformed() async throws {
        let result = try await run([
            "Sources/App/Keys.swift": Self.production,
            "cryptography-inventory.json": "{ this is not json",
        ])
        #expect(result.status == .passed)
        #expect(result.diagnostics.contains { $0.ruleId == CryptoAlgorithmRule.inventoryMalformed })
        #expect(result.diagnostics.contains { $0.ruleId == CryptoAlgorithmRule.classicalCurve })
    }

    @Test("the inventory is found only at the project root")
    func onDiskInventoryElsewhere() async throws {
        let inventory = InventoryFixtures.document(entries: [
            InventoryFixtures.entryJSON(sourcePatterns: "[\"**\"]"),
        ])
        let result = try await run([
            "Sources/App/Keys.swift": Self.production,
            "Sources/App/cryptography-inventory.json": inventory,
        ])
        #expect(findings(result.diagnostics).count == 1)
    }

    // MARK: - Report-only

    @Test("no outcome is a warning or an error, and a strict run still passes")
    func reportOnly() async throws {
        let sources = Self.fixtures.map(\.source).joined(separator: "\n")
        let cases: [[String: String]] = [
            ["Sources/App/Keys.swift": sources],
            ["Sources/App/Keys.swift": sources, "cryptography-inventory.json": "[]"],
            ["Sources/App/Keys.swift": sources, "cryptography-inventory.json": InventoryFixtures.document(
                entries: [InventoryFixtures.entryJSON(reviewBy: "2020-01-01", sourcePatterns: "[\"**\"]")])],
        ]
        for files in cases {
            let result = try await run(files)
            #expect(result.status == .passed)
            #expect(!result.diagnostics.isEmpty)
            #expect(result.diagnostics.allSatisfy { $0.severity == .note })
            let tally = RunTally([result])
            #expect(tally.errors == 0)
            #expect(tally.warnings == 0)
            #expect(tally.verdict(strict: true, truncated: false) == .passed)
        }
    }

    @Test("the checker declares what the runner and the profiles read")
    func declarations() {
        let checker = CryptoAlgorithmChecker()
        #expect(checker.id == "crypto-algorithm")
        #expect(checker.hermeticity == .temporal)
        #expect(checker.category == .safetySecurity)
        #expect(checker.kind == .code)
        #expect(checker.effect == .readOnly)
        #expect(!checker.executesProjectCode)
        #expect(checker.cacheInputs(configuration: Configuration()) == nil)
        #expect(CheckerProfile.code.includes(checker))
    }
}
