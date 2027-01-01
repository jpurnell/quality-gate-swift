import Foundation
import Testing
@testable import QualityGateCore

/// Pins the doc-code run timeout's documented default, constructed and decoded.
@Suite("DocCodeConfig mutation coverage")
struct DocCodeConfigMutationTests {

    @Test("A program is given 30 seconds by default, constructed or decoded")
    func runTimeoutDefault() throws {
        #expect(DocCodeConfig().runTimeoutSeconds == 30)
        let decoded = try JSONDecoder().decode(DocCodeConfig.self, from: Data("{}".utf8))
        #expect(decoded.runTimeoutSeconds == 30)
        #expect(decoded == DocCodeConfig())
    }
}
