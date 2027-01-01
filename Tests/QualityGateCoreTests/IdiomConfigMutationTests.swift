import Foundation
import Testing
@testable import QualityGateCore

/// Pins the idiom knobs' documented defaults, constructed and decoded.
@Suite("IdiomConfig mutation coverage")
struct IdiomConfigMutationTests {

    @Test("The initializer's defaults, and an empty block decoded, are the documented values")
    func documentedDefaults() throws {
        for config in [IdiomConfig(), try JSONDecoder().decode(IdiomConfig.self, from: Data("{}".utf8))] {
            #expect(config.escalateToWarning == false)
            #expect(config.minIdentifierLength == 2)
            #expect(config.allowedShortIdentifiers == ["i", "j", "k", "x", "y", "z", "id", "to", "at", "in", "dx", "dy"])
            #expect(config.todoTicketPattern == "[A-Z]+-[0-9]+|#[0-9]+")
            #expect(config.maxFileLength == 1000)
            #expect(config.maxFunctionBodyLength == 100)
            #expect(config.maxLineLength == 200)
            #expect(config.maxConsecutiveBlankLines == 2)
            #expect(config.maxTypeNameLength == 50)
        }
    }
}
