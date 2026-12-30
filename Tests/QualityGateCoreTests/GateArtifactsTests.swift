import Testing
import Foundation
@testable import QualityGateCore

/// The names the gate writes under `.build`, held in one place so that a cleanup can tell a
/// project somebody is working on from one the gate merely looked at.
@Suite("Gate artifacts")
struct GateArtifactsTests {

    @Test("Recognises every name the gate writes under .build", arguments: [
        "quality-gate-cache",
        "legibility",
        "quality-gate-duration-build",
        "quality-gate-duration-doc-lint",
        "quality-gate-indexdb-out",
        "quality-gate-indexdb-out.lock",
        "gate-mutation",
    ])
    func recognisesGateNames(name: String) {
        #expect(GateArtifacts.isGateWritten(name))
    }

    @Test("Leaves SwiftPM's own entries alone", arguments: [
        "debug", "release", "checkouts", "repositories", "workspace-state.json", "legibility-notes", "quality",
    ])
    func ignoresOtherNames(name: String) {
        #expect(!GateArtifacts.isGateWritten(name))
    }

    @Test("The result cache writes under a recognised name")
    func resultCacheName() {
        let url = ResultCache.standard(projectRoot: URL(fileURLWithPath: "/p")).directory
        #expect(url.lastPathComponent == GateArtifacts.resultCache)
        #expect(GateArtifacts.isGateWritten(url.lastPathComponent))
    }

    @Test("A duration record is written under a recognised name")
    func durationRecordName() {
        let url = CheckerBudget.record(named: "build", root: "/p")
        #expect(GateArtifacts.isGateWritten(url.lastPathComponent))
    }
}
