import Foundation
import Testing
@testable import QualityGateCore

/// The ratchet's wording for a configuration entry — its suggested fix, and the count it adds
/// when one entry hides several findings — and the defaults of the two value types.
@Suite("SuppressionLedger boundaries")
struct SuppressionLedgerMutationTests {

    private func result(_ overrides: [DiagnosticOverride]) -> CheckResult {
        CheckResult(checkerId: "logging", status: .passed, diagnostics: [], overrides: overrides, duration: .zero)
    }

    private func configurationRecord(hidden: Int) -> SuppressionRecord {
        SuppressionRecord(
            kind: .suppressed, source: .configuration, form: "config overrides: off", validator: nil,
            rejection: "configuration carries no validated reason", ruleId: "logging.silent-try",
            filePath: "/repo/A.swift", lineNumber: 4, markerLine: nil,
            reason: "overrides: logging.silent-try", hidden: hidden)
    }

    @Test("Totals default to zero everywhere")
    func totalsDefaults() {
        let totals = SuppressionTotals()
        #expect(totals.acknowledged == 0)
        #expect(totals.suppressed == 0)
        #expect(totals.baselined == 0)
        #expect(totals.acknowledgedByForm == [:])
        #expect(totals.suppressedByForm == [:])
        #expect(totals.isEmpty)
    }

    @Test("A record hides one finding and is forwarded to the corpus by default")
    func recordDefaults() {
        let record = SuppressionRecord(
            kind: .suppressed, form: "// silent:", validator: nil, rejection: "no reason given",
            ruleId: "r", filePath: nil, lineNumber: nil, markerLine: nil, reason: "")
        #expect(record.hidden == 1)
        #expect(record.forwardedToCorpus == true)
        #expect(record.source == .marker)
    }

    @Test("A configuration entry's finding says to remove the entry; a marker's says to state a reason")
    func suggestedFixBySource() {
        let marker = DiagnosticOverride.inlineMarker(
            form: "// silent:", ruleId: "logging.silent-try", filePath: "/repo/B.swift",
            findingLine: 9, markerLine: 9, comment: "try? f() // silent: best effort")
        let applied = SuppressionRatchet.apply(
            to: result([configurationRecord(hidden: 1).asOverride, marker]), policy: .warn)
        #expect(applied.diagnostics.map(\.suggestedFix) == [
            "Fix the finding and remove the entry from the configuration.",
            "Fix the finding, or state a specific reason of at least eight words after the marker.",
        ])
    }

    @Test("A configuration entry's message counts its findings only when there is more than one")
    func configurationMessageCount() {
        #expect(SuppressionRatchet.message(for: configurationRecord(hidden: 1))
            == "configuration silences logging.silent-try without a validated reason: overrides: logging.silent-try")
        #expect(SuppressionRatchet.message(for: configurationRecord(hidden: 2))
            == "configuration silences logging.silent-try without a validated reason: overrides: logging.silent-try — 2 findings")
    }
}
