import Foundation
import Testing
@testable import QualityGateCore

/// Pins the wording of the disclosure block's refusals.
@Suite("DisclosureConfig mutation coverage")
struct DisclosureConfigMutationTests {

    @Test("An unknown key lists every key the block has")
    func unknownKeyMessage() throws {
        let json = Data(#"{"enforcment": "advisory"}"#.utf8)
        #expect(throws: DisclosureConfig.Invalid.unknownKey("enforcment")) {
            try JSONDecoder().decode(DisclosureConfig.self, from: json)
        }
        #expect(DisclosureConfig.Invalid.unknownKey("enforcment").errorDescription
            == "`disclosure.enforcment` is not a key of the disclosure block. Keys: "
            + "enforcement, termsPath, derive, trailers, descriptions, allow, fleet.")
    }

    @Test("An unknown derive source lists the required and the optional sources")
    func unknownDeriveSourceMessage() {
        #expect(throws: DisclosureConfig.Invalid.unknownDeriveSource("dns")) {
            try DisclosureConfig(derive: ["dns"])
        }
        #expect(DisclosureConfig.Invalid.unknownDeriveSource("dns").errorDescription
            == "`disclosure.derive` names `dns`, which is not a source. Sources: "
            + "account, hostnames, ssh-hosts, interfaces, git-identities, siblings.")
    }
}
