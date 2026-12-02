import Testing
import Foundation
import QualityGateTypes
@testable import IJSRefiner
import CorpusKit
import IJSAggregator

/// A skipped checker did not run and a warning did not fail: neither makes a run a failed run.
@Suite("PulseRefiner with skipped and warning checkers")
struct PulseSkippedCheckerTests {

    private let refiner = PulseRefiner(writer: DirectCorpusTransport())

    private func run(_ statuses: [CheckResult.Status]) -> CheckResultMetadata {
        CheckResultMetadata(
            projectID: "p",
            timestamp: Date(timeIntervalSince1970: 1_777_300_000),
            environment: .local,
            decisionOwner: "o",
            results: statuses.enumerated().map { index, status in
                CheckResult(checkerId: "c\(index)", status: status, diagnostics: [], overrides: [], duration: .zero)
            },
            overrides: [],
            riskTier: .operational,
            ethicalFlags: [],
            consistencyScore: nil)
    }

    @Test("A run with skips and warnings but no failure passed")
    func passedRuns() async throws {
        let snapshots = await refiner.buildSnapshots(
            from: [run([.passed, .skipped, .warning]), run([.passed, .failed, .skipped])], scope: "p")
        let day = try #require(snapshots.first)
        #expect(day.gateRuns == 2)
        #expect(day.passedRuns == 1)
        #expect(day.failedRuns == 1)
    }

    @Test("A skipped checker does not lower the quality score, and neither does a warning")
    func weightedScore() async throws {
        let scores = await refiner.computeWeightedScores(projectMetadata: ["p": [run([.passed, .skipped, .warning])]])
        let score = try #require(scores["p"])
        #expect(abs(score - 1.0) < 1e-9)
    }
}
