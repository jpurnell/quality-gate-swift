import Foundation
import Testing
@testable import QualityGateCore

/// ``SourceFileReader/contentsOfDirectory(atPath:checker:)``: an absent directory is empty,
/// a present one is listed.
@Suite("SourceFileReader directory listing")
struct SourceFileReaderMutationTests {

    @Test("an absent directory lists as empty")
    func absent() {
        #expect(SourceFileReader.contentsOfDirectory(atPath: "/nonexistent-reader-\(UUID().uuidString)", checker: "test") == [])
    }

    @Test("a present directory lists its entries")
    func present() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("reader-mutation-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: root.appendingPathComponent("only.swift"))
        defer { try? FileManager.default.removeItem(at: root) } // silent: temporary fixture cleanup
        #expect(SourceFileReader.contentsOfDirectory(atPath: root.path, checker: "test") == ["only.swift"])
    }
}
