import Testing
@testable import QualityGateCore

/// What makes a name a security scope, at the edges: a strong term must also be security
/// relevant, a weak security term alone is not enough, and a scope word split across the
/// last two words of a name is still found.
@Suite("SecurityContext scope boundaries")
struct SecurityContextMutationTests {

    @Test("A strong personal-data term is not a security scope")
    func strongButNotSecurityRelevant() {
        #expect(SecurityContext.isSecurityScope("emailFormatter") == false)
    }

    @Test("A weak security term alone is not a security scope")
    func weakSecurityTerm() {
        #expect(SecurityContext.isSecurityScope("stateReducer") == false)
    }

    @Test("A scope word spelled across the last two words is found", arguments: [
        ("enCrypt", true),
        ("DeCrypt", true),
        ("fileEnCrypt", true),
        ("enCryptFile", true),
        ("enCryptic", false),
    ])
    func scopeWordAcrossTheLastTwoWords(name: String, expected: Bool) {
        #expect(SecurityContext.isSecurityScope(name) == expected)
    }
}
