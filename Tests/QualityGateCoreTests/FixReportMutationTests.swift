import Foundation
import Testing
@testable import QualityGateCore

/// ``FixReport``'s declined files: each named once, in first-seen order, reasons beneath.
@Suite("FixReport declined files")
struct FixReportMutationTests {

    private static func explanation(_ file: String, line: Int, _ message: String) -> Diagnostic {
        Diagnostic(severity: .warning, message: message, filePath: file, lineNumber: line, ruleId: "fix.declined")
    }

    @Test("two declined files each get a heading, in the order first seen")
    func twoFiles() {
        let result = FixResult(modifications: [], unfixed: [
            Self.explanation("B.swift", line: 2, "second"),
            Self.explanation("A.swift", line: 1, "first"),
            Self.explanation("B.swift", line: 3, "third"),
        ])
        #expect(FixReport.applied(result, given: []) == [
            "  ✗ B.swift — not changed:",
            "      line 2: second",
            "      line 3: third",
            "  ✗ A.swift — not changed:",
            "      line 1: first",
        ])
    }
}
