import Foundation
import Testing
@testable import QualityGateCore

/// Where a marker is looked for, line by line, and how repeated identical findings are
/// matched between the real and the shadow run.
@Suite("MarkerShadow boundaries")
struct MarkerShadowMutationTests {

    private func finding(_ rule: String, line: Int) -> Diagnostic {
        Diagnostic(severity: .warning, message: "m \(rule)", filePath: "/repo/A.swift", lineNumber: line, columnNumber: 1, ruleId: rule)
    }

    private static let form = "lifecycle:exempt"

    @Test("Two identical findings in both runs silence nothing")
    func identicalFindingsCancelOneForOne() {
        let records = MarkerShadow.silenced(
            real: [finding("r", line: 2), finding("r", line: 2)],
            shadow: [finding("r", line: 2), finding("r", line: 2)],
            form: Self.form, sourceLines: ["a", "b // lifecycle:exempt"], filePath: "/repo/A.swift")
        #expect(records == [])
    }

    @Test("A third identical finding only the shadow run raised is the one silenced")
    func extraIdenticalFindingIsSilenced() {
        let records = MarkerShadow.silenced(
            real: [finding("r", line: 2), finding("r", line: 2)],
            shadow: [finding("r", line: 2), finding("r", line: 2), finding("r", line: 2)],
            form: Self.form, sourceLines: ["a", "b // lifecycle:exempt"], filePath: "/repo/A.swift"
        ).map(SuppressionRecord.init)
        #expect(records.map(\.markerLine) == [2])
    }

    @Test("By default the marker may sit one line above the finding, and no further")
    func defaultReachIsOneLine() {
        let oneAbove = MarkerShadow.silenced(
            real: [], shadow: [finding("r", line: 3)], form: Self.form,
            sourceLines: ["a", "// lifecycle:exempt reason", "c"], filePath: "/repo/A.swift"
        ).map(SuppressionRecord.init)
        #expect(oneAbove.map(\.markerLine) == [2])

        let twoAbove = MarkerShadow.silenced(
            real: [], shadow: [finding("r", line: 3)], form: Self.form,
            sourceLines: ["// lifecycle:exempt reason", "b", "c"], filePath: "/repo/A.swift"
        ).map(SuppressionRecord.init)
        #expect(twoAbove.map(\.markerLine) == [nil])
    }

    @Test("Reach zero looks only at the finding's own line")
    func reachZero() {
        let lines = ["// lifecycle:exempt reason", "b"]
        #expect(MarkerShadow.nearestMarker(Self.form, atOrAbove: 2, reach: 0, in: lines) == nil)
        #expect(MarkerShadow.nearestMarker(Self.form, atOrAbove: 1, reach: 0, in: lines)
            == InlineMarker.Location(line: 1, text: "// lifecycle:exempt reason"))
    }

    @Test("A marker below the finding is not its marker")
    func markerBelowIsIgnored() {
        let lines = ["a", "b", "// lifecycle:exempt reason"]
        #expect(MarkerShadow.nearestMarker(Self.form, atOrAbove: 2, reach: 1, in: lines) == nil)
    }

    @Test("A marker on the first line and one on the last line are both found")
    func firstAndLastLines() {
        let lines = ["x // lifecycle:exempt first", "b", "y // lifecycle:exempt last"]
        #expect(MarkerShadow.nearestMarker(Self.form, atOrAbove: 1, reach: 1, in: lines)
            == InlineMarker.Location(line: 1, text: "x // lifecycle:exempt first"))
        #expect(MarkerShadow.nearestMarker(Self.form, atOrAbove: 3, reach: 1, in: lines)
            == InlineMarker.Location(line: 3, text: "y // lifecycle:exempt last"))
    }

    @Test("A finding past the last line finds the marker within reach above it")
    func findingPastTheEnd() {
        let lines = ["a", "y // lifecycle:exempt last"]
        #expect(MarkerShadow.nearestMarker(Self.form, atOrAbove: 3, reach: 1, in: lines)
            == InlineMarker.Location(line: 2, text: "y // lifecycle:exempt last"))
    }
}
