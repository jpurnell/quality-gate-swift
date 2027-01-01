import Foundation
import Testing
@testable import QualityGateCore

/// Resolution by directory layout, read from a real directory tree, and the tie between two
/// target paths of the same length.
@Suite("TargetTypeMap boundaries")
struct TrapPolicyMutationTests {

    @Test("The layout fallback takes directories under each container and skips files and hidden entries")
    func layoutFallback() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("qg-trap-layout-\(UUID().uuidString)")
        defer {
            do { try FileManager.default.removeItem(at: root) } catch {
                Issue.record("could not remove \(root.path): \(error)")
            }
        }
        let manager = FileManager.default
        for directory in ["Sources/Lib", "Sources/.hidden", "Tests/LibTests", "Plugins/Gen"] {
            try manager.createDirectory(
                at: root.appendingPathComponent(directory), withIntermediateDirectories: true)
        }
        try Data("let x = 1\n".utf8).write(to: root.appendingPathComponent("Sources/main.swift"))

        let map = TargetTypeMap.fromLayout(packageRoot: root.path)
        #expect(map.targetCount == 3)
        #expect(map.target(forFile: "Sources/Lib/A.swift")
            == TargetTypeMap.Target(name: "Lib", type: "library", path: "Sources/Lib"))
        #expect(map.targetType(forFile: "Tests/LibTests/ATests.swift") == .test)
        #expect(map.targetType(forFile: "Plugins/Gen/plugin.swift") == .plugin)
        #expect(map.target(forFile: "Sources/main.swift") == nil)
        #expect(map.target(forFile: "Sources/.hidden/X.swift") == nil)
    }

    @Test("Of two matching targets whose paths are equally long, the first listed wins")
    func equalLengthTieKeepsOrder() {
        let file = "/w/Sources/Ab/Vendor/Tests/Abcd/X.swift"
        let libraryFirst = TargetTypeMap(targets: [
            .init(name: "Ab", type: "library", path: "Sources/Ab"),
            .init(name: "AbTests", type: "test", path: "Tests/Abcd"),
        ])
        #expect(libraryFirst.targetType(forFile: file) == .library)
        let testFirst = TargetTypeMap(targets: [
            .init(name: "AbTests", type: "test", path: "Tests/Abcd"),
            .init(name: "Ab", type: "library", path: "Sources/Ab"),
        ])
        #expect(testFirst.targetType(forFile: file) == .test)
    }
}
