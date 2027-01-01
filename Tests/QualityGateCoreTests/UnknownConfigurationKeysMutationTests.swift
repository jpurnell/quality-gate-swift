import Foundation
import Testing
@testable import QualityGateCore

/// Pins equality, the message, and the nearest-key bounds a mutation run found unexamined.
@Suite("UnknownConfigurationKeys mutation coverage")
struct UnknownConfigurationKeysMutationTests {

    // MARK: - Equality

    @Test("Values that differ only in what was written are not equal")
    func writtenDiffers() {
        let lhs = UnknownConfigurationKeys(keys: ["k"], suggestions: [(written: "a", suggested: "s")])
        let rhs = UnknownConfigurationKeys(keys: ["k"], suggestions: [(written: "b", suggested: "s")])
        #expect((lhs == rhs) == false)
    }

    @Test("Values that differ only in their keys are not equal")
    func keysDiffer() {
        let lhs = UnknownConfigurationKeys(keys: ["k"], suggestions: [(written: "a", suggested: "s")])
        let rhs = UnknownConfigurationKeys(keys: ["j"], suggestions: [(written: "a", suggested: "s")])
        #expect((lhs == rhs) == false)
    }

    @Test("Values that differ only in what was suggested are not equal")
    func suggestedDiffers() {
        let lhs = UnknownConfigurationKeys(keys: ["k"], suggestions: [(written: "a", suggested: "s")])
        let rhs = UnknownConfigurationKeys(keys: ["k"], suggestions: [(written: "a", suggested: "t")])
        #expect((lhs == rhs) == false)
    }

    @Test("Identical values are equal")
    func identical() {
        let lhs = UnknownConfigurationKeys(keys: ["k"], suggestions: [(written: "a", suggested: "s")])
        let rhs = UnknownConfigurationKeys(keys: ["k"], suggestions: [(written: "a", suggested: "s")])
        #expect(lhs == rhs)
    }

    // MARK: - Message

    @Test("The message for one key, with a suggestion")
    func messageSingular() {
        let error = UnknownConfigurationKeys(
            keys: ["checkers"], suggestions: [(written: "checkers", suggested: "enabledCheckers")])
        #expect(error.message == """
            `.quality-gate.yml` sets 1 key this version does not recognise.
              · `checkers` — did you mean `enabledCheckers`?
            Unknown keys are not applied. Remove them, or correct them, before the gate can say what it checked.
            """)
    }

    @Test("The message for two keys, one without a suggestion")
    func messagePlural() {
        let error = UnknownConfigurationKeys(
            keys: ["alpha", "beta"], suggestions: [(written: "beta", suggested: "betas")])
        #expect(error.message == """
            `.quality-gate.yml` sets 2 keys this version does not recognise.
              · `alpha`
              · `beta` — did you mean `betas`?
            Unknown keys are not applied. Remove them, or correct them, before the gate can say what it checked.
            """)
    }

    // MARK: - Nearest key

    @Test("A single containment match is returned")
    func singleContainment() {
        #expect(UnknownConfigurationKeys.nearestKey(to: "verbose", in: ["verboseOutput", "quiet"]) == "verboseOutput")
    }

    @Test("Two containment matches are refused, not settled by edit distance")
    func twoContainmentsRefused() {
        #expect(UnknownConfigurationKeys.nearestKey(to: "abc", in: ["abcx", "abcyy"]) == nil)
    }

    @Test("A short key accepts a candidate exactly two edits away")
    func distanceTwoAccepted() {
        #expect(UnknownConfigurationKeys.nearestKey(to: "abcd", in: ["abxy"]) == "abxy")
    }

    @Test("A key under nine characters refuses a candidate three edits away")
    func distanceThreeRefused() {
        #expect(UnknownConfigurationKeys.nearestKey(to: "abcdef", in: ["abcxyz"]) == nil)
    }

    @Test("A twelve-character key accepts a candidate four edits away")
    func longKeyAcceptsFour() {
        #expect(UnknownConfigurationKeys.nearestKey(to: "abcdefghijkl", in: ["abcdefghwxyz"]) == "abcdefghwxyz")
    }

    @Test("The nearest candidate wins, and a tie goes to the alphabetically first key")
    func nearestThenAlphabetical() {
        #expect(UnknownConfigurationKeys.nearestKey(to: "abcdef", in: ["abcdxy", "abcdex"]) == "abcdex")
        #expect(UnknownConfigurationKeys.nearestKey(to: "abcdef", in: ["abcdey", "abcdex"]) == "abcdex")
    }
}
