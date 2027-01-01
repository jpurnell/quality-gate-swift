import Foundation
import Testing
@testable import QualityGateCore

/// Pins the soak block's calibrated defaults, its validation bounds, and its refusals' wording.
@Suite("SoakConfig mutation coverage")
struct SoakConfigMutationTests {

    // MARK: - Defaults

    @Test("The static default, the no-argument initializer and an empty block decoded are the calibrated rule")
    func calibratedDefaults() throws {
        for config in [SoakConfig.default, try SoakConfig(), try JSONDecoder().decode(SoakConfig.self, from: Data("{}".utf8))] {
            #expect(config.requiredFor == [])
            #expect(config.minSeconds == 5_400)
            #expect(config.maxAgeDays == 14)
            #expect(config.intervalSeconds == 30)
            #expect(config.requireDrain == true)
            #expect(config.sources == ["Sources/**", "Package.swift", "Package.resolved"])
            #expect(abs(config.preWarmMinutes - 30) < 1e-9)
            #expect(abs(config.windowMinutes - 60) < 1e-9)
            #expect(abs(config.slopeLimitMBPerHour - 2) < 1e-9)
            #expect(config.descriptorDriftLimit == 8)
            #expect(config.waiver == nil)
        }
    }

    @Test("The longest accepted period is a year of minutes")
    func maximumMinutes() {
        #expect(abs(SoakConfig.maximumMinutes - 525_600) < 1e-9)
    }

    // MARK: - Bounds

    @Test("A pre-warm period under a minute but not negative is accepted")
    func fractionalPreWarmAccepted() throws {
        let config = try SoakConfig(preWarmMinutes: 0.5)
        #expect(abs(config.preWarmMinutes - 0.5) < 1e-9)
        #expect(config.minSeconds == 3_630)
    }

    @Test("A window under a minute but above zero is accepted")
    func fractionalWindowAccepted() throws {
        let config = try SoakConfig(windowMinutes: 0.5)
        #expect(abs(config.windowMinutes - 0.5) < 1e-9)
        #expect(config.minSeconds == 1_830)
    }

    @Test("A pre-warm period of exactly the maximum is accepted")
    func preWarmAtMaximumAccepted() throws {
        let config = try SoakConfig(preWarmMinutes: SoakConfig.maximumMinutes)
        #expect(config.minSeconds == 31_539_600)
    }

    @Test("A descriptor drift limit of zero is accepted")
    func zeroDriftAccepted() throws {
        #expect(try SoakConfig(descriptorDriftLimit: 0).descriptorDriftLimit == 0)
    }

    @Test("A negative descriptor drift limit is refused")
    func negativeDriftRefused() {
        #expect(throws: SoakConfig.Invalid.notPositive(key: "descriptorDriftLimit", value: -1)) {
            try SoakConfig(descriptorDriftLimit: -1)
        }
    }

    // MARK: - Messages

    @Test("An unknown key lists every key the block has")
    func unknownKeyMessage() {
        #expect(throws: SoakConfig.Invalid.unknownKey("minSecond")) {
            try JSONDecoder().decode(SoakConfig.self, from: Data(#"{"minSecond": 10}"#.utf8))
        }
        #expect(SoakConfig.Invalid.unknownKey("minSecond").errorDescription
            == "`soak.minSecond` is not a key of the soak block. A misspelt key would leave the requirement it names "
            + "unenforced. Keys: requiredFor, minSeconds, maxAgeDays, intervalSeconds, requireDrain, sources, "
            + "preWarmMinutes, windowMinutes, slopeLimitMBPerHour, descriptorDriftLimit, waiver.")
    }

    @Test("An unknown tag class lists the classes")
    func unknownTagClassMessage() {
        #expect(throws: SoakConfig.Invalid.unknownTagClass("mayor")) {
            try SoakConfig(requiredFor: ["mayor"])
        }
        #expect(SoakConfig.Invalid.unknownTagClass("mayor").errorDescription
            == "`soak.requiredFor` names `mayor`, which is not a tag class. Classes: major, minor, patch, prerelease.")
    }

    @Test("A minimum below the window says what the window needs")
    func minSecondsBelowWindowMessage() {
        #expect(throws: SoakConfig.Invalid.minSecondsBelowWindow(minSeconds: 60, needed: 5_400)) {
            try SoakConfig(minSeconds: 60)
        }
        #expect(SoakConfig.Invalid.minSecondsBelowWindow(minSeconds: 60, needed: 5_400).errorDescription
            == "`soak.minSeconds` is 60, but the pre-warm period and the window need 5400: "
            + "a soak shorter than that cannot be judged.")
    }
}
