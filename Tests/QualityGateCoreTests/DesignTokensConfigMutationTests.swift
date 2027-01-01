import Foundation
import Testing
@testable import QualityGateCore

/// Pins the wording of the design-tokens block's refusal of an unknown key.
@Suite("DesignTokensConfig mutation coverage")
struct DesignTokensConfigMutationTests {

    @Test("An unknown key is named, with every key the block has")
    func unknownKeyMessage() {
        let json = Data(#"{"enabeld": true, "cssPath": []}"#.utf8)
        do {
            _ = try JSONDecoder().decode(DesignTokensConfig.self, from: json)
            Issue.record("an unknown key decoded")
        } catch let DecodingError.dataCorrupted(context) {
            #expect(context.debugDescription
                == "designTokens has no key named 'cssPath', 'enabeld'; the keys are "
                + "cssPaths, enabled, exemptPackagePaths, exemptPaletteFiles, exemptTestPaths, tokenFiles.")
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }
}
