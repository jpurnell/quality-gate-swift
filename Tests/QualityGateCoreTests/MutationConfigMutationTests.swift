import Foundation
import Testing
@testable import QualityGateCore

/// Pins the mutation block's defaults, exemption matching, and its encoding of `regression`.
@Suite("MutationConfig mutation coverage")
struct MutationConfigMutationTests {

    @Test("The initializer's defaults: changed scope, seed 42, nothing exempt, no regression replay")
    func constructedDefaults() {
        let config = MutationConfig()
        #expect(config.scope == "changed")
        #expect(config.seed == 42)
        #expect(config.exempt == [])
        #expect(config.regressionOnPush == false)
        #expect(config.maxMutantsPerRun == nil)
    }

    @Test("An empty block decodes to seed 42")
    func decodedSeed() throws {
        let config = try JSONDecoder().decode(MutationConfig.self, from: Data("{}".utf8))
        #expect(config.seed == 42)
        #expect(config == MutationConfig())
    }

    @Test("An exemption matches by glob, and a path it does not cover has none")
    func exemptionMatching() {
        let generated = MutationExemption(path: "Sources/*/Generated/*", reason: "generated")
        let config = MutationConfig(seed: 42, exempt: [generated])
        #expect(config.exemption(for: "Sources/App/Generated/Model.swift") == generated)
        #expect(config.exemption(for: "Sources/App/Model.swift") == nil)
    }

    @Test("A backslash in an exemption escapes the next character rather than matching itself")
    func exemptionHonoursEscapes() {
        let literalStar = MutationExemption(path: #"Gen\*"#, reason: "a file literally named Gen*")
        let config = MutationConfig(seed: 42, exempt: [literalStar])
        #expect(config.exemption(for: "Gen*") == literalStar)
        #expect(config.exemption(for: "Generated") == nil)
    }

    @Test("Regression replay off encodes no `regression` key, and round-trips as off")
    func regressionOffEncoding() throws {
        let data = try JSONEncoder().encode(MutationConfig(seed: 42))
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        #expect(object?.keys.sorted() == ["exempt", "scope", "seed"])
        #expect(try JSONDecoder().decode(MutationConfig.self, from: data).regressionOnPush == false)
    }

    @Test("Regression replay on round-trips as on")
    func regressionOnEncoding() throws {
        let data = try JSONEncoder().encode(MutationConfig(seed: 42, regressionOnPush: true))
        #expect(try JSONDecoder().decode(MutationConfig.self, from: data).regressionOnPush == true)
    }
}
