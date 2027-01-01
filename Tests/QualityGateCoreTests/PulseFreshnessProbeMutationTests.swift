import Foundation
import Testing
@testable import QualityGateCore

/// ``PulseFreshnessProbe`` at its boundaries: an age of zero, an age equal to the threshold, a
/// threshold of one hour, and the 48-hour switch from hours to days in the rendered line.
@Suite("PulseFreshness boundaries")
struct PulseFreshnessProbeMutationTests {

    private static let written = Date(timeIntervalSince1970: 1_767_000_000)

    /// A corpus holding one pulse, `pulse/2026-01-10/PULSE_2026-01-10.json`, written at ``written``.
    private static func corpus() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pulse-mutation-\(UUID().uuidString)", isDirectory: true)
        let dir = root.appendingPathComponent("pulse/2026-01-10", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("PULSE_2026-01-10.json")
        try Data("{}".utf8).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: written], ofItemAtPath: file.path)
        return root
    }

    private static func probe(hoursLater hours: Int, staleAfterHours: Int) throws -> PulseFreshness {
        let root = try corpus()
        defer { try? FileManager.default.removeItem(at: root) } // silent: temporary fixture cleanup
        return PulseFreshnessProbe.probe(
            corpusPath: root.path, now: written.addingTimeInterval(Double(hours) * 3_600),
            staleAfterHours: staleAfterHours)
    }

    @Test("a pulse written this instant is zero hours old")
    func ageZero() throws {
        #expect(try Self.probe(hoursLater: 0, staleAfterHours: 36) == .current(ageInHours: 0))
    }

    @Test("an age equal to the threshold is still current; one hour past it is stale")
    func atThreshold() throws {
        #expect(try Self.probe(hoursLater: 5, staleAfterHours: 5) == .current(ageInHours: 5))
        #expect(try Self.probe(hoursLater: 6, staleAfterHours: 5) == .stale(ageInHours: 6, newest: "2026-01-10"))
    }

    @Test("a one-hour threshold is a threshold, not a disabled check")
    func oneHourThreshold() throws {
        #expect(try Self.probe(hoursLater: 5, staleAfterHours: 1) == .stale(ageInHours: 5, newest: "2026-01-10"))
    }

    @Test("48 hours reads as days; 47 reads as hours")
    func renderedAge() {
        let days = PulseFreshness.stale(ageInHours: 48, newest: "2026-01-10").rendered()
        let hours = PulseFreshness.stale(ageInHours: 47, newest: "2026-01-10").rendered()
        #expect(days?.hasPrefix("No pulse since 2026-01-10 (2 days ago).") == true)
        #expect(hours?.hasPrefix("No pulse since 2026-01-10 (47 hours ago).") == true)
    }
}
