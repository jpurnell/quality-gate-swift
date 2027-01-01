import Foundation
import Testing
@testable import QualityGateCore

/// The coverage line at the counts where its clauses switch on: one exempt, one unanalyzed,
/// one found.
@Suite("AnalysisCoverage boundaries")
struct AnalysisOutcomeMutationTests {

    @Test("one exempt unit is stated")
    func oneExempt() {
        let coverage = AnalysisCoverage(unit: "fence", found: 3, examined: 2, exempt: 1)
        #expect(coverage.summary == "fences: 3 found · 2 examined · 1 exempt · 0 not analyzed")
    }

    @Test("one unanalyzed unit is stated with its reason")
    func oneUnanalyzed() {
        let coverage = AnalysisCoverage(unit: "fence", found: 2, examined: 1, unanalyzed: ["no build": 1])
        #expect(coverage.summary == "fences: 2 found · 1 examined · 1 not analyzed: no build (1)")
    }

    @Test("exempt defaults to zero")
    func exemptDefault() {
        #expect(AnalysisCoverage(unit: "target", found: 1, examined: 1).exempt == 0)
        #expect([AnalysisOutcome.analyzed].coverage(unit: "target").exempt == 0)
        #expect([AnalysisOutcome.analyzed].coverage(unit: "target").summary
            == "targets: 1 found · 1 examined · 0 not analyzed")
    }

    @Test("one unit found is coverage, not an empty run")
    func oneFound() {
        let diagnostic = AnalysisCoverage(unit: "article", found: 1, examined: 1)
            .diagnostic(checkerId: "doc-run")
        #expect(diagnostic.severity == .note)
        #expect(diagnostic.ruleId == "doc-run.coverage")
        #expect(diagnostic.message == "articles: 1 found · 1 examined · 0 not analyzed")
    }
}
