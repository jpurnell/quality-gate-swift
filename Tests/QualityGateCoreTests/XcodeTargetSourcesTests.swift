import Foundation
import QualityGateCore
import QualityGateTestKit
import Testing

/// Which targets of an Xcode project compile a file, read from the project rather than guessed.
@Suite("Xcode target sources")
struct XcodeTargetSourcesTests {

    @Test("a file listed in a target's Sources phase is compiled by that target, and a stray file by none")
    func explicitMembership() throws {
        let tree = try XcodeProjectFixture(
            project: .explicit(targets: [
                .init(name: "Spinner Mac", sdk: "macosx", files: ["Mac/MacApp.swift"]),
                .init(name: "Spinner", sdk: "iphoneos", files: ["App/App.swift"]),
            ]),
            sources: ["Mac/MacApp.swift", "App/App.swift", "Scripts/Stray.swift"])
        defer { tree.remove() }

        let sources = XcodeTargetSources.discover(under: tree.root)
        #expect(sources.targets(compiling: tree.path("Mac/MacApp.swift")) == ["Spinner Mac"])
        #expect(sources.targets(compiling: tree.path("App/App.swift")) == ["Spinner"])
        #expect(sources.targets(compiling: tree.path("Scripts/Stray.swift")).isEmpty)
        #expect(sources.projectCount == 1)
    }

    @Test("a file two targets share names both, once each, in order")
    func sharedFile() throws {
        let tree = try XcodeProjectFixture(
            project: .explicit(targets: [
                .init(name: "Spinner TV", sdk: "appletvos", files: ["Shared/Row.swift"]),
                .init(name: "Spinner Mac", sdk: "macosx", files: ["Shared/Row.swift", "Shared/Row.swift"]),
            ]),
            sources: ["Shared/Row.swift"])
        defer { tree.remove() }

        let sources = XcodeTargetSources.discover(under: tree.root)
        #expect(sources.targets(compiling: tree.path("Shared/Row.swift")) == ["Spinner Mac", "Spinner TV"])
    }

    @Test("a synchronized folder compiles every file in it but the target's exceptions")
    func synchronizedFolder() throws {
        let tree = try XcodeProjectFixture(
            project: .synchronized(targets: [.init(name: "TV", sdk: "appletvos", files: [])],
                                   folder: "TV", exceptions: ["Skip/Hidden.swift"]),
            sources: ["TV/TVApp.swift", "TV/Skip/Hidden.swift"])
        defer { tree.remove() }

        let sources = XcodeTargetSources.discover(under: tree.root)
        #expect(sources.targets(compiling: tree.path("TV/TVApp.swift")) == ["TV"])
        #expect(sources.targets(compiling: tree.path("TV/Skip/Hidden.swift")).isEmpty)
    }

    @Test("test bundles are not counted: they compile test sources, not the app's")
    func testBundlesSkipped() throws {
        let tree = try XcodeProjectFixture(
            project: .explicit(targets: [
                .init(name: "App", sdk: "iphoneos", files: ["A/App.swift"]),
                .init(name: "AppTests", sdk: "iphoneos", files: ["A/App.swift", "T/AppTests.swift"],
                      productType: "com.apple.product-type.bundle.unit-test"),
            ]),
            sources: ["A/App.swift", "T/AppTests.swift"])
        defer { tree.remove() }

        let sources = XcodeTargetSources.discover(under: tree.root)
        #expect(sources.targets(compiling: tree.path("A/App.swift")) == ["App"])
        #expect(sources.targets(compiling: tree.path("T/AppTests.swift")).isEmpty)
    }

    @Test("an unreadable project is counted, not fatal, and claims no files")
    func unreadableProject() throws {
        let tree = try XcodeProjectFixture(project: .raw("this is not a plist {{{"), sources: ["A.swift"])
        defer { tree.remove() }

        let sources = XcodeTargetSources.discover(under: tree.root)
        #expect(sources.unreadableProjectCount == 1)
        #expect(sources.targets(compiling: tree.path("A.swift")).isEmpty)
    }
}
