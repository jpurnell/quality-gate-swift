import Testing
@testable import QualityGateCore

/// The word-count threshold as a number, and each denylist shape on its own: a stock phrase
/// followed by a full stop or a comma is still the stock phrase, however long the rest is.
@Suite("JustificationValidator boundaries")
struct JustificationValidatorMutationTests {

    private let validator = JustificationValidator()

    @Test("Seven words are too short and eight are enough")
    func eightWordThreshold() {
        #expect(validator.validate("Justification: the buffer is owned by this actor")
            == .tooShort(wordCount: 7))
        #expect(validator.validate("Justification: the buffer is owned by this actor alone") == .valid)
    }

    @Test("A stock phrase ending in a full stop, then a long sentence, is still generic")
    func phraseThenFullStop() {
        #expect(validator.validate("Justification: safe. The buffer is owned by this actor alone")
            == .generic(matchedPhrase: "safe"))
    }

    @Test("A stock phrase ending in a comma, then a long sentence, is still generic")
    func phraseThenComma() {
        #expect(validator.validate("Justification: safe, the buffer is owned by this actor alone")
            == .generic(matchedPhrase: "safe"))
    }
}
