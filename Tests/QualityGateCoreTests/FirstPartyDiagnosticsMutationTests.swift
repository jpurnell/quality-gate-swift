// FirstPartyDiagnosticsMutationTests.swift
// QualityGateCoreTests

import Testing
import QualityGateTypes
@testable import QualityGateCore

/// The parts of first-party scoping the mutation run found unpinned: relativising a message by
/// the project root, the per-origin counts when there are exactly two origins, the order of
/// origins when count and name disagree, and scope equality.
@Suite("First-party scoping boundaries")
struct FirstPartyDiagnosticsMutationTests {

    private func warning(_ path: String) -> Diagnostic {
        Diagnostic(severity: .warning, message: "w", filePath: path, lineNumber: 1, ruleId: "r")
    }

    /// A package that is itself checked out under `.build/checkouts/` owns its sources, and a
    /// message naming one of them must be judged after the root is removed.
    @Test("A message naming a file inside the project root is judged by what follows the root")
    func messageIsRelativisedByRoot() {
        let root = "/work/.build/checkouts/App"
        let message = "missing creator for '/work/.build/checkouts/App/Sources/App/Model.swift'"
        #expect(DependencyOrigin.of(message: message, projectRoot: root) == nil)
        #expect(DependencyOrigin.of(message: message, projectRoot: root + "/") == nil)
        #expect(DependencyOrigin.of(message: message, projectRoot: nil) == .package("App"))
        #expect(DependencyOrigin.of(message: message, projectRoot: "") == .package("App"))
    }

    @Test("Two origins each carry their count, larger first even when its name sorts later")
    func twoOriginsLargerFirst() {
        let scope = [
            warning("/repo/.build/checkouts/alpha/A.swift"),
            warning("/repo/.build/checkouts/zeta/Z1.swift"),
            warning("/repo/.build/checkouts/zeta/Z2.swift"),
        ].firstPartyScope()
        #expect(scope.origins.map(\.origin) == [.package("zeta"), .package("alpha")])
        #expect(scope.origins.map(\.count) == [2, 1])
        #expect(scope.note?.message
            == "3 warnings in dependencies zeta (2) and alpha (1) were not counted; they are not this package's source")
    }

    @Test("Origins with equal counts are ordered by name, packages before the build directory")
    func tiesByName() {
        let scope = [
            warning("/repo/.build/debug/Gen.swift"),
            warning("/repo/.build/checkouts/zeta/Z.swift"),
            warning("/repo/.build/checkouts/alpha/A.swift"),
        ].firstPartyScope()
        #expect(scope.origins.map(\.origin) == [.package("alpha"), .package("zeta"), .buildDirectory])
    }

    @Test("Scopes are equal exactly when both halves are equal")
    func scopeEquality() {
        let first = warning("/repo/Sources/A.swift")
        let dependency = warning("/repo/.build/checkouts/dep/B.swift")
        let scope = [first, dependency].firstPartyScope()

        #expect(scope == [first, dependency].firstPartyScope())
        #expect(!(scope == [first].firstPartyScope()))
        #expect(!(scope == [dependency].firstPartyScope()))
        #expect(!(scope == [warning("/repo/Sources/C.swift"), dependency].firstPartyScope()))
        #expect(!(scope == [first, warning("/repo/.build/checkouts/other/B.swift")].firstPartyScope()))
    }
}
