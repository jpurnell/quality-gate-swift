import Foundation
import Testing
@testable import QualityGateCore

// The disclosure block carries paths and levels, never values. A `terms:` list that decoded would publish an index of
// the names being hidden, so it must be a configuration error, not a convenience.

@Suite("disclosure: configuration")
struct DisclosureConfigTests {

    @Test("an absent block is off, so no existing repository's gate changes")
    func absentIsOff() throws {
        let configuration = try Configuration.from(yaml: "enabledCheckers: []\n")
        #expect(configuration.disclosure == .default)
        #expect(configuration.disclosure.enforcement == .off)
        #expect(configuration.disclosure.forbiddenTrailers == ["Claude-Session", "Co-Authored-By"])
    }

    @Test("every key is read")
    func everyKey() throws {
        let configuration = try Configuration.from(yaml: """
            disclosure:
              enforcement: advisory
              termsPath: ../Thing-project/disclosure-terms.txt
              derive: [account, hostnames]
              trailers:
                forbid: [Claude-Session]
              descriptions: ../Thing-project/descriptions.txt
              allow:
                - path: Tests/FooTests/PathFixtureTests.swift
                  reason: synthetic paths under test
              fleet:
                roots: [..]
            """)
        let d = configuration.disclosure
        #expect(d.enforcement == .advisory)
        #expect(d.termsPath == "../Thing-project/disclosure-terms.txt")
        #expect(d.derive == ["account", "hostnames"])
        #expect(d.forbiddenTrailers == ["Claude-Session"])
        #expect(d.descriptionsPath == "../Thing-project/descriptions.txt")
        #expect(d.allow == [.init(path: "Tests/FooTests/PathFixtureTests.swift", reason: "synthetic paths under test")])
        #expect(d.fleetRoots == [".."])
    }

    @Test("a terms list is a configuration error, and the error does not echo it")
    func termsListIsRefused() {
        do {
            _ = try Configuration.from(yaml: "disclosure:\n  terms: [SecretClient]\n")
            Issue.record("a terms: list was accepted")
        } catch {
            #expect(error as? DisclosureConfig.Invalid == .valueNotPermitted("terms"))
            let text = (error as? LocalizedError)?.errorDescription ?? ""
            #expect(text.contains("termsPath"))
            #expect(!text.contains("SecretClient"))
        }
    }

    @Test("a misspelt key is refused rather than dropped")
    func unknownKey() {
        #expect(throws: DisclosureConfig.Invalid.unknownKey("enforcment")) {
            try Configuration.from(yaml: "disclosure:\n  enforcment: enforce\n")
        }
    }

    @Test("an unknown level is refused")
    func unknownLevel() {
        #expect(throws: DisclosureConfig.Invalid.unknownEnforcement("strict")) {
            try Configuration.from(yaml: "disclosure:\n  enforcement: strict\n")
        }
    }

    @Test("an unknown derive source is refused")
    func unknownSource() {
        #expect(throws: DisclosureConfig.Invalid.unknownDeriveSource("telepathy")) {
            try DisclosureConfig(derive: ["telepathy"])
        }
    }

    @Test("an allow entry needs a reason")
    func allowNeedsReason() {
        #expect(throws: DisclosureConfig.Invalid.allowWithoutReason(path: "a.swift")) {
            try DisclosureConfig(allow: [.init(path: "a.swift", reason: "  ")])
        }
    }
}
