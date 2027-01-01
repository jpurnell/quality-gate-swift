import Foundation
import Testing
@testable import QualityGateCore

/// Pins the budget arithmetic at the boundaries a mutation run found unexamined.
@Suite("CheckerBudget mutation coverage")
struct CheckerBudgetMutationTests {

    @Test("The documented floor and runner default are 900 and 600 seconds")
    func constants() {
        #expect(abs(CheckerBudget.floor - 900) < 1e-9)
        #expect(abs(CheckerBudget.runnerDefault - 600) < 1e-9)
    }

    @Test("With only a last success given, the budget is three times it, never below the floor")
    func defaultHeadroomAndFloor() {
        #expect(abs(CheckerBudget.seconds(lastSuccess: 400) - 1_200) < 1e-9)
        #expect(abs(CheckerBudget.seconds(lastSuccess: 100) - 900) < 1e-9)
    }

    @Test("With nothing recorded, the default first-run budget is an hour")
    func defaultFirstRun() {
        #expect(abs(CheckerBudget.seconds(lastSuccess: nil) - 3_600) < 1e-9)
    }

    @Test("A sub-second last success is a real record: the floor applies, not the first-run budget")
    func subSecondLastSuccessIsARecord() {
        #expect(abs(CheckerBudget.seconds(lastSuccess: 0.5, floor: 1, headroom: 3, firstRun: 50) - 1.5) < 1e-9)
    }

    @Test("A sub-second last success derives an allowance from that run")
    func subSecondAllowance() {
        let allowance = CheckerBudget.allowance(for: "test", configured: nil, lastSuccess: 0.5)
        #expect(allowance == CheckerBudget.Allowance(checkerId: "test", seconds: 900, source: .lastSuccess(0.5)))
    }
}
