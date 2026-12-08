import Foundation
@testable import CryptoAlgorithmChecker

/// Inventory documents and dates shared by the suites.
enum InventoryFixtures {

    /// One entry as JSON, every field overridable. A `nil` field is left out of the object.
    static func entryJSON(
        id: String? = "apns-auth-key",
        purpose: String? = "APNs provider token",
        algorithm: String? = "ES256",
        location: String? = "provider key file",
        verifier: String? = "Apple",
        dictatedBy: String? = "Apple",
        rotation: String? = "manual, Apple developer portal",
        owner: String? = "PushPackage",
        reviewBy: String? = "2027-06-30",
        sourcePatterns: String? = #"["Sources/PushPackageSender/Credentials.swift"]"#
    ) -> String {
        var fields: [String] = []
        func add(_ key: String, _ value: String?) {
            if let value { fields.append("\"\(key)\": \"\(value)\"") }
        }
        add("id", id)
        add("purpose", purpose)
        add("algorithm", algorithm)
        add("location", location)
        add("verifier", verifier)
        add("dictatedBy", dictatedBy)
        add("rotation", rotation)
        add("owner", owner)
        add("reviewBy", reviewBy)
        if let sourcePatterns { fields.append("\"sourcePatterns\": \(sourcePatterns)") }
        return "{" + fields.joined(separator: ", ") + "}"
    }

    /// A whole inventory document around `entries`.
    static func document(version: String = "1", entries: [String]) -> String {
        "{\"version\": \(version), \"entries\": [" + entries.joined(separator: ", ") + "]}"
    }

    /// A parsed inventory with one entry covering `patterns` until `reviewBy`.
    static func inventory(
        id: String = "apns-auth-key", reviewBy: String = "2027-06-30", patterns: [String]
    ) throws -> CryptographyInventory {
        let quoted = "[" + patterns.map { "\"\($0)\"" }.joined(separator: ", ") + "]"
        let text = document(entries: [entryJSON(id: id, reviewBy: reviewBy, sourcePatterns: quoted)])
        return try CryptographyInventory.parse(Data(text.utf8))
    }

    /// A date known to parse.
    static func date(_ text: String) throws -> InventoryDate {
        guard let date = InventoryDate(text) else { throw FixtureError.badDate(text) }
        return date
    }

    /// The instant `text` (a `YYYY-MM-DD` date) begins in UTC, plus `seconds`.
    static func instant(_ text: String, plus seconds: Double = 0) throws -> Date {
        Date(timeIntervalSince1970: Double(try date(text).dayNumber) * 86_400 + seconds)
    }

    /// A fixture that could not be built.
    enum FixtureError: Error {
        /// The text is not a date.
        case badDate(String)
    }
}
