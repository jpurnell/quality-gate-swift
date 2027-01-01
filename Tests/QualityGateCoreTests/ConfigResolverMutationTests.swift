import Foundation
import Testing
@testable import QualityGateCore

/// Pins the exact layout of `config --explain`'s table.
@Suite("ConfigResolver mutation coverage")
struct ConfigResolverMutationTests {

    @Test("An empty provenance renders the built-in line and three unconsulted files")
    func emptyTable() {
        #expect(ConfigProvenance().renderTable() == """
            Section  Origin
            (all sections at built-in defaults)

            Consulted files:
              repo:        (none)
              overlay:     (none)
              user-global: (none)
            """)
    }

    @Test("Sections pad to the longest name plus two, sorted, with no built-in line")
    func populatedTable() {
        let provenance = ConfigProvenance(
            sections: ["vendorPaths": .userGlobal, "idiom": .repo, "legibility": .overlay],
            repoConfigPath: "/r/.quality-gate.yml")
        #expect(provenance.renderTable() == """
            Section      Origin
            idiom        repo
            legibility   overlay
            vendorPaths  user-global

            Consulted files:
              repo:        /r/.quality-gate.yml
              overlay:     (none)
              user-global: (none)
            """)
    }
}
