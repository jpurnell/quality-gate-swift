import Foundation
import Testing
@testable import QualityGateCore

/// Pins selection edge cases and the typo-suggestion arithmetic a mutation run found unexamined.
@Suite("CheckerSelection mutation coverage")
struct CheckerSelectionMutationTests {

    // MARK: - Empty selections

    @Test("`--profile` matching nothing, with `--check all`, is an empty profile, not a configuration fault")
    func emptyProfileWithAll() {
        #expect(throws: CheckerSelectionError.emptySelection(.profile)) {
            try CheckerSelection.select(
                CheckerSelection.Request(requested: ["all"], profileBase: []), allIDs: ["alpha", "beta"])
        }
    }

    @Test("`enabledCheckers: [all]` keeps every ordinary checker even though none is named")
    func configuredAllKeepsUnnamedCheckers() {
        let ids = CheckerSelection.resolve(
            requested: [], excluded: [], configuredEnabled: ["all"], full: false,
            allIDs: ["alpha", "beta", "mutation"])
        #expect(ids == ["alpha", "beta"])
    }

    @Test("Each empty-selection cause prints its own message")
    func emptySelectionMessages() {
        #expect(CheckerSelectionError.emptySelection(.allExcluded).message
            == "ERROR: --exclude removes every checker this run selected. Nothing was run, "
            + "and a run that examined nothing has not passed.")
        #expect(CheckerSelectionError.emptySelection(.configuration).message
            == "ERROR: configuration: the checkers it enables are all excluded by "
            + "excludedCheckers. Nothing was run, and a run that examined nothing has not passed.")
        #expect(CheckerSelectionError.emptySelection(.profile).message
            == "ERROR: --profile selects no checker in this binary's registry. Nothing was "
            + "run, and a run that examined nothing has not passed.")
    }

    // MARK: - Suggestion bounds

    @Test("A short typo (under six characters) allows one edit, not two")
    func shortTypoAllowsOneEdit() {
        #expect(CheckerSelection.suggestions(for: ["abcd"], among: ["abxy"]) == [:])
        #expect(CheckerSelection.suggestions(for: ["abcd"], among: ["abcx"]) == ["abcd": "abcx"])
    }

    @Test("A six-character typo allows two edits")
    func sixCharacterTypoAllowsTwoEdits() {
        #expect(CheckerSelection.suggestions(for: ["abcdef"], among: ["abcdxy"]) == ["abcdef": "abcdxy"])
    }

    @Test("A long typo is still capped at two edits")
    func longTypoCappedAtTwo() {
        #expect(CheckerSelection.suggestions(for: ["abcdefghi"], among: ["abcdefxyz"]) == [:])
    }

    @Test("The nearest candidate wins over an earlier, farther one")
    func nearestWins() {
        #expect(CheckerSelection.suggestions(for: ["abcdef"], among: ["abcdxy", "abcdex"]) == ["abcdef": "abcdex"])
    }

    @Test("Between equally near candidates, the first in registry order wins")
    func firstOfEqualsWins() {
        #expect(CheckerSelection.suggestions(for: ["abcdef"], among: ["abcdex", "abcdey"]) == ["abcdef": "abcdex"])
    }

    // MARK: - Edit distance

    @Test("Levenshtein distance over representative pairs", arguments: [
        ("", "", 0), ("", "abc", 3), ("abc", "", 3), ("a", "a", 0), ("a", "b", 1),
        ("abc", "abc", 0), ("abc", "abd", 1), ("abc", "ab", 1), ("ab", "abc", 1),
        ("abc", "xbc", 1), ("kitten", "sitting", 3), ("flaw", "lawn", 2),
        ("recursoin", "recursion", 2), ("abcd", "dcba", 4), ("xabc", "abc", 1), ("abc", "abcx", 1),
    ])
    func editDistance(lhs: String, rhs: String, expected: Int) {
        #expect(CheckerSelection.editDistance(lhs, rhs) == expected)
    }
}
