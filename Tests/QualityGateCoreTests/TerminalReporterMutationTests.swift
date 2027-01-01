import Foundation
import Testing
@testable import QualityGateCore

/// Pins the terminal summary's exact layout: durations, the denominator line, the incomplete
/// verdict and the one-of-each suppression counts.
@Suite("TerminalReporter mutation coverage")
struct TerminalReporterMutationTests {

    private static let rule = "==========================================\n"
    private static let header = "\n" + rule + "  Quality Gate Results\n" + rule + "\n"

    private func render(_ results: [CheckResult], _ reporter: TerminalReporter = TerminalReporter()) throws -> String {
        var output = ""
        try reporter.report(results, to: &output)
        return output
    }

    private func passing(_ id: String, _ duration: Duration = .zero) -> CheckResult {
        CheckResult(checkerId: id, status: .passed, diagnostics: [], duration: duration)
    }

    private func seconds(_ value: Double) -> String {
        "\(value.formatted(.number.precision(.fractionLength(2))))s"
    }

    // MARK: - Layout and durations

    @Test("A result with no diagnostics is followed by no blank line")
    func noBlankLineWithoutDiagnostics() throws {
        let output = try render([passing("a", .milliseconds(250))])
        #expect(output == Self.header + "✓ [a] PASSED (250ms)\n" + Self.rule + "✅ Quality Gate: PASSED\n" + Self.rule + "\n")
    }

    @Test("A result with diagnostics is followed by one blank line")
    func blankLineAfterDiagnostics() throws {
        let result = CheckResult(
            checkerId: "a", status: .passed,
            diagnostics: [Diagnostic(severity: .note, message: "hello")], duration: .zero)
        let output = try render([result])
        #expect(output.contains("✓ [a] PASSED (0ms)\n  ℹ️  note: hello\n\n" + Self.rule))
    }

    @Test("Durations under a second print in milliseconds; a second or more in seconds", arguments: [
        (Duration.milliseconds(500), "500ms"),
        (Duration.seconds(1), "1s-exact"),
        (Duration.milliseconds(1_500), "1.5s"),
    ])
    func durations(duration: Duration, label: String) throws {
        let output = try render([passing("a", duration)])
        let expected: String
        switch label {
        case "1s-exact": expected = seconds(1)
        case "1.5s": expected = seconds(1.5)
        default: expected = label
        }
        #expect(output.contains("✓ [a] PASSED (\(expected))\n"))
    }

    // MARK: - Denominator

    @Test("A roster of one still states its denominator")
    func rosterOfOne() throws {
        let output = try render([passing("a")], TerminalReporter(rosterSize: 1))
        #expect(output.contains(Self.rule + "✅ Quality Gate: PASSED\n   1 of 1 checkers\n" + Self.rule))
    }

    @Test("One checker not selected is counted")
    func oneNotSelected() throws {
        let output = try render([passing("a"), passing("b"), passing("c")], TerminalReporter(rosterSize: 4))
        #expect(output.contains("   3 of 4 checkers · 1 not selected\n" + Self.rule))
    }

    @Test("Not selected excludes the unreached; a single unreached checker is reported with the re-run hint")
    func oneUnreached() throws {
        let truncation = RunTruncation(stoppedAt: "a", unreached: ["z"])
        let output = try render([passing("a"), passing("b")], TerminalReporter(rosterSize: 4, truncation: truncation))
        #expect(output.contains(
            "   2 of 4 checkers · 1 not selected · 1 NOT REACHED — 0 findings from them means nothing\n"
            + "   → re-run with --continue-on-failure for the full picture\n" + Self.rule))
    }

    @Test("Ran, not selected and not reached add up to the roster")
    func threePartDenominator() throws {
        let truncation = RunTruncation(stoppedAt: "a", unreached: ["x", "y"])
        let results = [passing("a"), passing("b"), passing("c")]
        let output = try render(results, TerminalReporter(rosterSize: 10, truncation: truncation))
        #expect(output.contains("   3 of 10 checkers · 5 not selected · 2 NOT REACHED"))
    }

    // MARK: - Incomplete

    @Test("An incomplete run names the stop and the count never reached")
    func incompleteVerdict() throws {
        let truncation = RunTruncation(stoppedAt: "b", unreached: ["c", "d", "e"])
        let output = try render([passing("a"), passing("b")], TerminalReporter(truncation: truncation))
        #expect(output.contains("⚠️  Quality Gate: INCOMPLETE (run stopped at [b], 3 checker(s) never ran)\n"))
    }

    // MARK: - Suppressions

    @Test("A single suppressed finding is counted per checker and explained")
    func singleSuppression() throws {
        let result = CheckResult(
            checkerId: "logging", status: .passed, diagnostics: [],
            overrides: [
                .inlineMarker(
                    form: "// silent:", ruleId: "logging.silent-try", filePath: "/repo/A.swift",
                    findingLine: 3, markerLine: 3, comment: "try? f() // silent: best effort")
            ],
            duration: .zero)
        let output = try render([result])
        #expect(output.contains("""
               Silenced findings: 0 acknowledged (reason validated) · 1 suppressed (not validated)
                 suppressed by form: // silent: 1
                 by checker: logging 1 suppressed
                 ℹ️  note: 1 suppressed finding(s) do not gate (suppressions: note). \
            Set `suppressions: warn` in .quality-gate.yml to gate on them; --format json lists each one.

            """))
    }
}
