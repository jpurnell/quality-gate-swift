import Foundation
import Testing
@testable import QualityGateCore

/// ``PBXProjectObjects/absolutePath(of:)`` up a group chain, and around a cycle.
@Suite("PBXProjectObjects path resolution")
struct PBXProjectObjectsMutationTests {

    private static let projectDir = URL(fileURLWithPath: "/project", isDirectory: true)

    @Test("a file's path follows its groups up to the main group")
    func groupChain() {
        let objects: [String: [String: Any]] = [
            "MAIN": ["isa": "PBXGroup", "sourceTree": "<group>", "children": ["SRC"]],
            "SRC": ["isa": "PBXGroup", "path": "Sources", "sourceTree": "<group>", "children": ["FILE"]],
            "FILE": ["isa": "PBXFileReference", "path": "A.swift", "sourceTree": "<group>"],
        ]
        let table = PBXProjectObjects(objects: objects, projectDir: Self.projectDir)
        #expect(table.absolutePath(of: "FILE") == "/project/Sources/A.swift")
    }

    @Test("a cycle of groups is walked once and stops")
    func cycle() {
        let objects: [String: [String: Any]] = [
            "X": ["isa": "PBXGroup", "path": "x", "sourceTree": "<group>", "children": ["Y"]],
            "Y": ["isa": "PBXGroup", "path": "y", "sourceTree": "<group>", "children": ["X"]],
        ]
        let table = PBXProjectObjects(objects: objects, projectDir: Self.projectDir)
        #expect(table.absolutePath(of: "X") == "/project/y/x")
    }
}
