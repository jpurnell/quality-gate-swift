import Foundation
import Testing
@testable import QualityGateCore

/// ``FileTreeWalker``'s entry URLs, its starting level, and how it tells a missing directory
/// from an unreadable one.
@Suite("FileTreeWalker details")
struct FileTreeWalkerMutationTests {

    @Test("a directory's URL is a directory URL and a file's is not")
    func entryURLs() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("walker-mutation-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("d"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: root.appendingPathComponent("f.txt"))
        defer { try? FileManager.default.removeItem(at: root) } // silent: temporary fixture cleanup
        let entries = Array(FileTreeWalker(root: root.path))
        #expect(entries.map(\.relativePath) == ["d", "f.txt"])
        #expect(entries.map(\.url.hasDirectoryPath) == [true, false])
    }

    @Test("the level is zero before the first entry")
    func initialLevel() {
        #expect(FileTreeWalker(root: "/nonexistent-walker-root").level == 0)
    }

    @Test("a missing directory is recognised by either error family", arguments: [
        (POSIXError(.ENOENT) as Error, true),
        (POSIXError(.EACCES) as Error, false),
        (CocoaError(.fileReadNoSuchFile) as Error, true),
        (CocoaError(.fileNoSuchFile) as Error, true),
        (CocoaError(.fileReadNoPermission) as Error, false),
    ])
    func missing(error: Error, expected: Bool) {
        #expect(FileTreeWalker.isMissing(error) == expected)
    }
}
