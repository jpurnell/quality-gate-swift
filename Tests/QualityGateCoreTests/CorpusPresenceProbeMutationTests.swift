import Foundation
import Testing
@testable import QualityGateCore

/// ``CorpusPresenceProbe`` at the smallest emission: one byte is emission, zero bytes is not.
@Suite("CorpusPresence size boundary")
struct CorpusPresenceProbeMutationTests {

    private static func probe(fileBytes: Int) throws -> CorpusPresence {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("presence-mutation-\(UUID().uuidString)", isDirectory: true)
        let project = root.appendingPathComponent("telemetry/proj", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try Data(repeating: 0x7B, count: fileBytes).write(to: project.appendingPathComponent("run.json"))
        defer { try? FileManager.default.removeItem(at: root) } // silent: temporary fixture cleanup
        return CorpusPresenceProbe.probe(corpusPath: root.path, projectID: "proj")
    }

    @Test("a one-byte telemetry file is emission")
    func oneByte() throws {
        #expect(try Self.probe(fileBytes: 1) == .emitting)
    }

    @Test("an empty telemetry file is not")
    func empty() throws {
        #expect(try Self.probe(fileBytes: 0) == .absent)
    }
}
