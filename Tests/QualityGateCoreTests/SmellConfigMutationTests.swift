import Foundation
import Testing
@testable import QualityGateCore

/// Pins the smell thresholds' documented defaults, constructed and decoded.
@Suite("SmellConfig mutation coverage")
struct SmellConfigMutationTests {

    @Test("The initializer's defaults, and an empty block decoded, are 5, 4, 30, 500 and 50")
    func documentedDefaults() throws {
        for config in [SmellConfig(), try JSONDecoder().decode(SmellConfig.self, from: Data("{}".utf8))] {
            #expect(config.maxParameterCount == 5)
            #expect(config.maxNestingDepth == 4)
            #expect(config.maxTypeMemberCount == 30)
            #expect(config.maxTypeBodyLength == 500)
            #expect(config.maxClosureLength == 50)
        }
    }
}
