import Foundation
import Testing
@testable import CryptoAlgorithmChecker

/// The inventory file: what parses, what is refused and why, and when an entry covers a file.
@Suite("CryptographyInventory")
struct CryptographyInventoryTests {

    private func parse(_ text: String) throws(InventoryError) -> CryptographyInventory {
        try CryptographyInventory.parse(Data(text.utf8))
    }

    // MARK: - Dates

    @Test("a date parses to its day number and keeps its text")
    func dateParses() throws {
        let epoch = try #require(InventoryDate("1970-01-01"))
        #expect(epoch.dayNumber == 0)
        let later = try #require(InventoryDate("2027-06-30"))
        #expect(later.dayNumber == 20_999)
        #expect(later.text == "2027-06-30")
        #expect(epoch < later)
    }

    @Test("anything that is not a real YYYY-MM-DD date is refused", arguments: [
        "2027-02-30", "2027-13-01", "2027-00-10", "2027-6-30", "27-06-30", "2027/06/30",
        "next year", "", "2027-06-30T00:00:00Z", "2026-02-29",
    ])
    func dateRefused(text: String) {
        #expect(InventoryDate(text) == nil)
    }

    @Test("a leap day is a real date")
    func leapDay() {
        #expect(InventoryDate("2028-02-29")?.dayNumber == 21_243)
    }

    @Test("an instant is read as its UTC date, to the second")
    func utcDateOfInstant() throws {
        let start = try InventoryFixtures.instant("2027-06-30")
        #expect(InventoryDate(utcDateOf: start).text == "2027-06-30")
        #expect(InventoryDate(utcDateOf: start.addingTimeInterval(86_399)).text == "2027-06-30")
        #expect(InventoryDate(utcDateOf: start.addingTimeInterval(86_400)).text == "2027-07-01")
        #expect(InventoryDate(utcDateOf: start.addingTimeInterval(-1)).text == "2027-06-29")
    }

    @Test("an instant that cannot be counted in days is read as the epoch", arguments: [
        Double.nan, .infinity, -.infinity, 1e300, -1e300,
    ])
    func unrepresentableInstant(seconds: Double) {
        let date = InventoryDate(utcDateOf: Date(timeIntervalSince1970: seconds))
        #expect(date.dayNumber == 0)
        #expect(date.text == "1970-01-01")
    }

    // MARK: - Parsing

    @Test("the documented example parses")
    func exampleParses() throws {
        let inventory = try parse(InventoryFixtures.document(entries: [InventoryFixtures.entryJSON()]))
        #expect(inventory.entries.count == 1)
        let entry = try #require(inventory.entries.first)
        #expect(entry.id == "apns-auth-key")
        #expect(entry.purpose == "APNs provider token")
        #expect(entry.algorithm == "ES256")
        #expect(entry.location == "provider key file")
        #expect(entry.verifier == "Apple")
        #expect(entry.dictatedBy == "Apple")
        #expect(entry.rotation == "manual, Apple developer portal")
        #expect(entry.owner == "PushPackage")
        #expect(entry.reviewBy.text == "2027-06-30")
        #expect(entry.sourcePatterns == ["Sources/PushPackageSender/Credentials.swift"])
    }

    @Test("an inventory with no entries is valid and covers nothing")
    func emptyEntries() throws {
        let inventory = try parse(InventoryFixtures.document(entries: []))
        #expect(inventory.entries.isEmpty)
        let today = try InventoryFixtures.date("2026-12-08")
        #expect(inventory.coverage(of: "Sources/App/Keys.swift", on: today) == .unmatched)
    }

    @Test("text that is not JSON is refused as such")
    func notJSON() {
        let error = #expect(throws: InventoryError.self) { try parse("{ version: 1, entries: [") }
        #expect(error?.reason.hasPrefix("the file is not valid JSON") == true)
    }

    @Test("a top level that is not an object is refused")
    func notAnObject() {
        #expect(throws: InventoryError.notAnObject) { try parse("[1, 2, 3]") }
    }

    @Test("a version other than 1 is refused, naming what was found", arguments: [
        ("2", "2"), ("\"1\"", "\"1\""), ("1.5", "1.5"), ("true", "true"),
    ])
    func unsupportedVersion(written: String, reported: String) {
        #expect(throws: InventoryError.unsupportedVersion(reported)) {
            try parse(InventoryFixtures.document(version: written, entries: []))
        }
    }

    @Test("a missing version is refused")
    func missingVersion() {
        #expect(throws: InventoryError.unsupportedVersion("nothing")) { try parse("{\"entries\": []}") }
    }

    @Test("missing or mistyped entries is refused", arguments: [
        "{\"version\": 1}", "{\"version\": 1, \"entries\": {}}",
    ])
    func entriesMissing(text: String) {
        #expect(throws: InventoryError.entriesMissing) { try parse(text) }
    }

    @Test("an entry that is not an object is refused by position")
    func entryNotAnObject() {
        #expect(throws: InventoryError.entryNotAnObject(2)) {
            try parse(InventoryFixtures.document(entries: [InventoryFixtures.entryJSON(), "\"oops\""]))
        }
    }

    @Test("every string field is required", arguments: [
        "purpose", "algorithm", "location", "verifier", "dictatedBy", "rotation", "owner", "reviewBy",
    ])
    func fieldRequired(field: String) {
        let entry = InventoryFixtures.entryJSON(
            purpose: field == "purpose" ? nil : "p",
            algorithm: field == "algorithm" ? nil : "a",
            location: field == "location" ? nil : "l",
            verifier: field == "verifier" ? nil : "v",
            dictatedBy: field == "dictatedBy" ? nil : "d",
            rotation: field == "rotation" ? nil : "r",
            owner: field == "owner" ? nil : "o",
            reviewBy: field == "reviewBy" ? nil : "2027-06-30")
        #expect(throws: InventoryError.fieldMissing(entry: "'apns-auth-key'", field: field)) {
            try parse(InventoryFixtures.document(entries: [entry]))
        }
    }

    @Test("an entry without an id is named by position")
    func idRequired() {
        #expect(throws: InventoryError.fieldMissing(entry: "entry 1", field: "id")) {
            try parse(InventoryFixtures.document(entries: [InventoryFixtures.entryJSON(id: nil)]))
        }
    }

    @Test("an empty owner is as missing as an absent one")
    func emptyOwner() {
        #expect(throws: InventoryError.fieldMissing(entry: "'apns-auth-key'", field: "owner")) {
            try parse(InventoryFixtures.document(entries: [InventoryFixtures.entryJSON(owner: "")]))
        }
    }

    @Test("sourcePatterns must be a non-empty array of non-empty strings", arguments: [
        "[]", "\"Sources/A.swift\"", "[\"\"]", "[1]",
    ])
    func sourcePatternsRequired(written: String) {
        #expect(throws: InventoryError.fieldMissing(entry: "'apns-auth-key'", field: "sourcePatterns")) {
            try parse(InventoryFixtures.document(
                entries: [InventoryFixtures.entryJSON(sourcePatterns: written)]))
        }
    }

    @Test("a reviewBy that is not a date is refused with the value")
    func invalidReviewBy() {
        #expect(throws: InventoryError.invalidReviewBy(entry: "'apns-auth-key'", value: "2027-02-30")) {
            try parse(InventoryFixtures.document(
                entries: [InventoryFixtures.entryJSON(reviewBy: "2027-02-30")]))
        }
    }

    @Test("two entries with one id are refused")
    func duplicateID() {
        #expect(throws: InventoryError.duplicateID("apns-auth-key")) {
            try parse(InventoryFixtures.document(
                entries: [InventoryFixtures.entryJSON(), InventoryFixtures.entryJSON()]))
        }
    }

    @Test("every refusal states a reason", arguments: [
        InventoryError.unreadable("permission denied"), .notJSON("unexpected end"), .notAnObject,
        .unsupportedVersion("2"), .entriesMissing, .entryNotAnObject(3),
        .fieldMissing(entry: "'k'", field: "owner"), .invalidReviewBy(entry: "'k'", value: "soon"),
        .duplicateID("k"),
    ])
    func reasons(error: InventoryError) {
        #expect(error.reason.count > 10)
    }

    @Test("a reason names the entry and the field")
    func reasonNamesTheField() {
        let reason = InventoryError.fieldMissing(entry: "'apns-auth-key'", field: "owner").reason
        #expect(reason.contains("'apns-auth-key'"))
        #expect(reason.contains("owner"))
        let dated = InventoryError.invalidReviewBy(entry: "'apns-auth-key'", value: "soon").reason
        #expect(dated.contains("soon"))
        #expect(dated.contains("YYYY-MM-DD"))
    }

    // MARK: - Coverage

    @Test("an entry in date covers the file its pattern names")
    func covers() throws {
        let inventory = try InventoryFixtures.inventory(patterns: ["Sources/App/Keys.swift"])
        let today = try InventoryFixtures.date("2026-12-08")
        #expect(inventory.coverage(of: "Sources/App/Keys.swift", on: today) == .covered(by: "apns-auth-key"))
        #expect(inventory.coverage(of: "Sources/App/Other.swift", on: today) == .unmatched)
    }

    @Test("an entry covers through its reviewBy date and not the day after")
    func reviewByIsInclusive() throws {
        let inventory = try InventoryFixtures.inventory(
            reviewBy: "2027-06-30", patterns: ["Sources/App/Keys.swift"])
        let lastDay = try InventoryFixtures.date("2027-06-30")
        let dayAfter = try InventoryFixtures.date("2027-07-01")
        #expect(inventory.coverage(of: "Sources/App/Keys.swift", on: lastDay) == .covered(by: "apns-auth-key"))
        #expect(inventory.coverage(of: "Sources/App/Keys.swift", on: dayAfter)
            == .expired([CryptographyInventory.Lapsed(id: "apns-auth-key", reviewBy: "2027-06-30")]))
    }

    @Test("a file matched by a lapsed entry and a current one is covered by the current one")
    func currentEntryWins() throws {
        let text = InventoryFixtures.document(entries: [
            InventoryFixtures.entryJSON(id: "old", reviewBy: "2026-01-31", sourcePatterns: "[\"Sources/**\"]"),
            InventoryFixtures.entryJSON(id: "new", reviewBy: "2027-01-31", sourcePatterns: "[\"Sources/App/Keys.swift\"]"),
        ])
        let inventory = try parse(text)
        let today = try InventoryFixtures.date("2026-12-08")
        #expect(inventory.coverage(of: "Sources/App/Keys.swift", on: today) == .covered(by: "new"))
        #expect(inventory.coverage(of: "Sources/App/Other.swift", on: today)
            == .expired([CryptographyInventory.Lapsed(id: "old", reviewBy: "2026-01-31")]))
    }

    // MARK: - Patterns

    @Test("patterns match as documented", arguments: [
        ("Sources/A/B.swift", "Sources/A/B.swift", true),
        ("Sources/A/B.swift", "Sources/A/C.swift", false),
        ("Sources/A/B.swift", "Other/Sources/A/B.swift", false),
        ("./Sources/A/B.swift", "Sources/A/B.swift", true),
        ("/Sources/A/B.swift", "Sources/A/B.swift", false),
        ("sources/a/b.swift", "Sources/A/B.swift", false),
        ("Sources/A/*.swift", "Sources/A/B.swift", true),
        ("Sources/A/*.swift", "Sources/A/C/D.swift", false),
        ("Sources/*/B.swift", "Sources/A/B.swift", true),
        ("Sources/*/B.swift", "Sources/A/C/B.swift", false),
        ("*.swift", "Package.swift", true),
        ("*.swift", "Sources/A/B.swift", false),
        ("**/*.swift", "Sources/A/B.swift", true),
        ("**/*.swift", "Package.swift", true),
        ("Sources/**/Credentials.swift", "Sources/Credentials.swift", true),
        ("Sources/**/Credentials.swift", "Sources/X/Y/Credentials.swift", true),
        ("Sources/**/Credentials.swift", "Tests/X/Credentials.swift", false),
        ("Sources/A/**", "Sources/A/B.swift", true),
        ("Sources/A/**", "Sources/A/C/D.swift", true),
        ("Sources/A/**", "Sources/AB/C.swift", false),
        ("Sources/A", "Sources/A/C/D.swift", true),
        ("Sources/A/", "Sources/A/B.swift", true),
        ("Sources/A", "Sources/AB/C.swift", false),
        ("Sources/A/Key?.swift", "Sources/A/Keys.swift", true),
        ("Sources/A/Key?.swift", "Sources/A/Key.swift", false),
        ("Sources/A/Key?.swift", "Sources/A/Key/.swift", false),
        ("Sources/A/K*s.swift", "Sources/A/Keys.swift", true),
        ("Sources/A/*Key*", "Sources/A/APNsKeyLoader.swift", true),
        ("", "Sources/A/B.swift", false),
        ("**", "Sources/A/B.swift", true),
    ])
    func patternMatches(pattern: String, path: String, expected: Bool) {
        #expect(SourcePattern.matches(pattern, path: path) == expected)
    }
}
