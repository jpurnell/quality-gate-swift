import Foundation
import Testing
@testable import QualityGateCore

/// Pins the documented defaults of the configuration sections, and the worker floor, which a
/// mutation run found no test depending on.
@Suite("Configuration mutation coverage")
struct ConfigurationMutationTests {

    @Test("Consistency defaults: risk tier 2, pulse stale after 36 hours")
    func consistencyDefaults() {
        let config = ConsistencyCheckerConfig()
        #expect(config.defaultRiskTier == 2)
        #expect(config.pulseStaleAfterHours == 36)
        #expect(abs(config.consistencyThreshold - 0.7) < 1e-9)
    }

    @Test("Status auditor defaults: 50-line stubs, 10% drift, 90 stale days")
    func statusDefaults() {
        let config = StatusAuditorConfig()
        #expect(config.stubThresholdLines == 50)
        #expect(config.testCountDriftPercent == 10)
        #expect(config.lastUpdatedStaleDays == 90)
    }

    @Test("Dependency auditor defaults: two majors behind, a 14-day snapshot")
    func dependencyDefaults() {
        let config = DependencyAuditorConfig()
        #expect(config.maxMajorVersionsBehind == 2)
        #expect(config.advisorySnapshotMaxAgeDays == 14)
    }

    @Test("Stress test defaults to a single run")
    func stressTestDefaults() throws {
        #expect(StressTestConfig().runs == 1)
        let decoded = try JSONDecoder().decode(StressTestConfig.self, from: Data("{}".utf8))
        #expect(decoded.runs == 1)
    }

    @Test("MCP and App Intents readiness both default to a ten-character description minimum")
    func readinessDefaults() {
        #expect(MCPReadinessConfig().minDescriptionLength == 10)
        #expect(AppIntentsReadinessConfig().minDescriptionLength == 10)
    }

    @Test("Complexity defaults: 15 cognitive, top 10, depth 1 and 1, amplified 30")
    func complexityDefaults() {
        let config = ComplexityAnalyzerConfig()
        #expect(config.cognitiveThreshold == 15)
        #expect(config.reportTopN == 10)
        #expect(config.callGraphMaxDepth == 1)
        #expect(config.crossModuleMaxDepth == 1)
        #expect(config.amplifiedCognitiveThreshold == 30)
    }

    @Test("Legibility defaults: top 10 central unoriented, fan-in of 3")
    func legibilityDefaults() {
        let config = LegibilityAnalyzerConfig()
        #expect(config.centralUnorientedTopN == 10)
        #expect(config.minFanInForCentral == 3)
    }

    @Test("A plugin's timeout defaults to 60 seconds, constructed or decoded")
    func pluginTimeoutDefault() throws {
        #expect(PluginConfig(name: "x").timeoutSeconds == 60)
        let decoded = try JSONDecoder().decode(PluginConfig.self, from: Data(#"{"name":"x"}"#.utf8))
        #expect(decoded.timeoutSeconds == 60)
    }

    @Test("A configured worker count below one is raised to exactly one")
    func configuredWorkersFloor() {
        #expect(Configuration(parallelWorkers: 0).effectiveWorkers == 1)
        #expect(Configuration.effectiveWorkers(configured: -2, processorCount: 8) == 1)
    }

    @Test("Without a configured count, workers are 80% of processors, never fewer than one")
    func derivedWorkers() {
        #expect(Configuration.effectiveWorkers(configured: nil, processorCount: 1) == 1)
        #expect(Configuration.effectiveWorkers(configured: nil, processorCount: 10) == 8)
        #expect(Configuration.effectiveWorkers(configured: 3, processorCount: 10) == 3)
    }
}
