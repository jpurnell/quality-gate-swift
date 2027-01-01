import Foundation
import Testing
@testable import QualityGateCore

/// Pins the `budgets:` validation bounds a mutation run found unexamined.
@Suite("CheckerBudgetsConfig mutation coverage")
struct CheckerBudgetsConfigMutationTests {

    private var checker: String { CheckerBudgetsConfig.budgetedCheckers.sorted()[0] }

    @Test("A budget under one second but above zero is accepted")
    func subSecondBudgetAccepted() throws {
        let config = try CheckerBudgetsConfig([checker: 0.5])
        #expect(config.seconds(for: checker).map { abs($0 - 0.5) < 1e-9 } == true)
    }

    @Test("A budget of exactly the maximum is accepted")
    func maximumAccepted() throws {
        let config = try CheckerBudgetsConfig([checker: CheckerBudgetsConfig.maximumSeconds])
        #expect(config.seconds(for: checker).map { abs($0 - CheckerBudgetsConfig.maximumSeconds) < 1e-9 } == true)
    }

    @Test("A budget just over the maximum is refused")
    func overMaximumRefused() {
        let over = CheckerBudgetsConfig.maximumSeconds + 1
        #expect(throws: CheckerBudgetsConfig.Invalid.notABudget(checker: checker, seconds: over)) {
            try CheckerBudgetsConfig([checker: over])
        }
    }
}
