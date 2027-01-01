import Foundation
import Testing
@testable import QualityGateCore

/// The advisory block's frame, character for character.
@Suite("CorpusAdvisory block frame")
struct CorpusRegistrationAdvisorMutationTests {

    @Test("the block opens with a rule of 32 box-drawing characters and closes with a newline")
    func frame() {
        let rendered = CorpusAdvisory.corpusUnreachable(path: "/corpus", reason: "offline").rendered()
        #expect(rendered == """

            ── Corpus \(String(repeating: "─", count: 32))
            The corpus at /corpus could not be read (offline).
            Corpus participation could not be checked. This says nothing about
            whether this project is registered.

            """)
    }
}
