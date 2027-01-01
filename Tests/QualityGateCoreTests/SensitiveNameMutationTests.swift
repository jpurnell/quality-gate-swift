import Testing
@testable import QualityGateCore

/// The matcher's edges that the mutation run found unpinned: an acronym boundary at the
/// second-to-last character, a configured term that collides with a built-in one, the longest
/// run length, plural ranges, single-character terms, a name made only of a carrier word, the
/// longest head match, and descriptors on one-word names.
@Suite("SensitiveName boundaries")
struct SensitiveNameMutationTests {

    @Test("An acronym boundary just before the last character still splits")
    func acronymBoundaryAtTheEnd() {
        #expect(SensitiveName.words("ABc") == ["a", "bc"])
        #expect(SensitiveName.words("xABc") == ["x", "a", "bc"])
    }

    @Test("A configured term does not replace a built-in term of the same spelling")
    func configuredTermDoesNotOverrideBuiltIn() {
        let classification = SensitiveName.classify(
            "token", additionalTerms: [SensitiveName.customTerm("token", category: .personalData)])
        #expect(classification.matches.map(\.term.category) == [.credential])
        #expect(classification.matches.map(\.term.origins)
            == [[.hardcodedSecretRule, .keychainSecretsRule, .publicIsAClaim, .aSeed]])
    }

    @Test("A configured term that normalises to nothing matches nothing, not even a lone s")
    func emptyConfiguredTerm() {
        let classification = SensitiveName.classify("s", additionalTerms: [SensitiveName.customTerm("!!")])
        #expect(classification.matches == [])
        #expect(SensitiveName.classify("s").matches == [])
    }

    @Test("A term may span four words, and not five")
    func longestRun() {
        let four = SensitiveName.classify(
            "alpha_beta_gamma_delta", additionalTerms: [SensitiveName.customTerm("alphabetagammadelta")])
        #expect(four.matches.map(\.wordRange) == [0..<4])
        let five = SensitiveName.classify(
            "alpha_beta_gamma_delta_epsilon",
            additionalTerms: [SensitiveName.customTerm("alphabetagammadeltaepsilon")])
        #expect(five.matches == [])
    }

    @Test("A plural match covers exactly the words that spell it")
    func pluralRange() {
        let tokens = SensitiveName.classify("tokens")
        #expect(tokens.matches.map(\.wordRange) == [0..<1])
        #expect(tokens.matches.map(\.isPlural) == [true])

        let apiKeys = SensitiveName.classify("apiKeys")
        #expect(apiKeys.matches.map(\.term.spelling) == ["key", "apikey"])
        #expect(apiKeys.matches.map(\.wordRange) == [1..<2, 0..<2])
        #expect(apiKeys.matches.map(\.isPlural) == [true, true])
    }

    @Test("A one-letter configured term matches its plural")
    func oneLetterTermPlural() {
        let classification = SensitiveName.classify("xs", additionalTerms: [SensitiveName.customTerm("x")])
        #expect(classification.matches.map(\.term.spelling) == ["x"])
        #expect(classification.matches.map(\.isPlural) == [true])
    }

    @Test("A one-word name is its own head, even when the word is a carrier")
    func oneWordCarrierIsItsOwnHead() {
        let classification = SensitiveName.classify(
            "data", additionalTerms: [SensitiveName.customTerm("data", category: .password)])
        #expect(classification.headCategory == .password)
    }

    @Test("The longest strong run ending at the head decides its category")
    func longestHeadMatchWins() {
        let terms = [
            SensitiveName.customTerm("b", category: .password),
            SensitiveName.customTerm("ab", category: .personalData),
        ]
        #expect(SensitiveName.classify("aB", additionalTerms: terms).headCategory == .personalData)
        #expect(SensitiveName.classify("cB", additionalTerms: terms).headCategory == .password)
    }

    @Test("A one-word name is never a descriptor, even when the word is one", arguments: [
        ("name", nil), ("max", nil), ("tokenName", "name"), ("maxTokens", "max"),
    ] as [(String, String?)])
    func descriptorNeedsTwoWords(identifier: String, expected: String?) {
        #expect(SensitiveName.classify(identifier).descriptor == expected)
    }
}
