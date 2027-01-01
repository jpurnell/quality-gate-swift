import Foundation
import Testing
@testable import QualityGateCore

/// A passing, parallel-safe checker that does nothing but report its id.
private struct QuietChecker: QualityChecker {
    let id: String
    var name: String { id }
    let summary = "Test double; not a documented checker"
    let category = CheckerCategory.specialty
    let kind = CheckerKind.code
    let effect = CheckerEffect.readOnly
    let executesProjectCode = false

    func check(configuration: Configuration) async throws -> CheckResult {
        CheckResult(checkerId: id, status: .passed, diagnostics: [], duration: .zero)
    }
}

/// Pins the runner's concurrency bound and slot refill, which a mutation run found unexamined.
@Suite("CheckerRunner mutation coverage")
struct CheckerRunnerMutationTests {

    @Test("A concurrency of zero or less is clamped to exactly one")
    func clampsToOne() {
        #expect(CheckerRunner(maxConcurrency: 0).maxConcurrency == 1)
        #expect(CheckerRunner(maxConcurrency: -3).maxConcurrency == 1)
    }

    @Test("With one slot, every parallel checker still runs, each refilling the slot in turn")
    func singleSlotRunsEveryChecker() async {
        let checkers: [any QualityChecker] = ["A", "B", "C", "D"].map { QuietChecker(id: $0) }
        let outcome = await CheckerRunner(maxConcurrency: 1).run(
            checkers: checkers,
            configuration: Configuration(),
            strict: false,
            continueOnFailure: true)
        #expect(outcome.results.map(\.checkerId) == ["A", "B", "C", "D"])
        #expect(outcome.truncation == nil)
    }
}
