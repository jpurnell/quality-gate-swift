import Foundation
import Testing
@testable import QualityGateCore

/// Pins the JSON summary's total duration, which sums whole and fractional seconds.
@Suite("JSONReporter mutation coverage")
struct JSONReporterMutationTests {

    @Test("totalDuration is the sum of every result's duration, fractions included")
    func totalDuration() throws {
        let results = [
            CheckResult(checkerId: "a", status: .passed, diagnostics: [], duration: .milliseconds(1_500)),
            CheckResult(checkerId: "b", status: .passed, diagnostics: [], duration: .seconds(2)),
        ]
        var output = ""
        try JSONReporter().report(results, to: &output)
        let parsed = try JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any]
        let summary = try #require(parsed?["summary"] as? [String: Any])
        let total = try #require(summary["totalDuration"] as? Double)
        #expect(abs(total - 3.5) < 1e-9)
    }

    @Test("An empty run has a total duration of zero")
    func emptyRunDuration() throws {
        var output = ""
        try JSONReporter().report([], to: &output)
        let parsed = try JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any]
        let summary = try #require(parsed?["summary"] as? [String: Any])
        let total = try #require(summary["totalDuration"] as? Double)
        #expect(abs(total) < 1e-9)
    }
}
