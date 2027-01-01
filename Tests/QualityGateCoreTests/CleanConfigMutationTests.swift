import Foundation
import Testing
@testable import QualityGateCore

/// Pins which `clean.preserve` paths are refused as leaving the project.
@Suite("CleanConfig mutation coverage")
struct CleanConfigMutationTests {

    private func decode(preserve path: String) throws -> CleanConfig {
        let json = try JSONSerialization.data(withJSONObject: ["preserve": [path]])
        return try JSONDecoder().decode(CleanConfig.self, from: json)
    }

    @Test("A relative path inside the project is kept", arguments: [".build/gallery-shots", "a/b", "a..b/c"])
    func insideAccepted(path: String) throws {
        #expect(try decode(preserve: path) == CleanConfig(preserve: [path]))
    }

    @Test("An absolute, home-relative, empty or parent-escaping path is refused",
          arguments: ["/etc", "~/x", "", "/", "a/../b", ".."])
    func outsideRefused(path: String) {
        #expect(throws: CleanConfig.Invalid.outsideProject(path)) {
            try decode(preserve: path)
        }
    }

    @Test("Refusals explain themselves")
    func messages() {
        #expect(CleanConfig.Invalid.outsideProject("/etc").errorDescription
            == "`clean.preserve` names `/etc`; give a path inside the project, relative to its root.")
        #expect(CleanConfig.Invalid.unknownKey("keep").errorDescription
            == "`clean.keep` is not a key of the clean section. Keys: keepBuild, preserve.")
    }
}
