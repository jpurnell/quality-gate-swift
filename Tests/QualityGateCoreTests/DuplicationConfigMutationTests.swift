import Foundation
import Testing
@testable import QualityGateCore

/// Pins the duplication window's documented defaults, constructed and decoded.
@Suite("DuplicationConfig mutation coverage")
struct DuplicationConfigMutationTests {

    @Test("The initializer defaults to a 175-token window and a 12-token diversity floor")
    func constructedDefaults() {
        let config = DuplicationConfig()
        #expect(config.minTokens == 175)
        #expect(config.minDistinctTokens == 12)
        #expect(config.warnOnClones == false)
        #expect(config.excludeTests == true)
    }

    @Test("An empty block decodes to the same defaults")
    func decodedDefaults() throws {
        let config = try JSONDecoder().decode(DuplicationConfig.self, from: Data("{}".utf8))
        #expect(config == DuplicationConfig(minTokens: 175, minDistinctTokens: 12, warnOnClones: false, excludeTests: true))
    }
}
