import Foundation
import QualityGateLogging
import QualityGateCore

/// Generates and applies surgical patches to Master Plan based on diagnostics.
public enum StatusRemediator {
    private static let logger = Logger(subsystem: "com.quality-gate", category: "StatusRemediator")

    /// Apply fixes from diagnostics to the Master Plan file.
    ///
    /// Creates a timestamped backup before modifying any file.
    /// Only patches provably-wrong content — preserves human-authored prose.
    ///
    /// - Parameters:
    ///   - diagnostics: Diagnostics from a prior StatusValidator run.
    ///   - masterPlanPath: Path to the Master Plan file.
    ///   - configuration: Project configuration.
    /// - Returns: Fix result describing changes made and unfixed diagnostics.
    public static func apply(
        diagnostics: [Diagnostic],
        masterPlanPath: String,
        configuration: Configuration
    ) throws -> FixResult {
        let content: String
        do {
            content = try String(contentsOfFile: masterPlanPath, encoding: .utf8)
        } catch {
            logger.warning("Could not read Master Plan at \(masterPlanPath, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return FixResult(modifications: [], unfixed: diagnostics)
        }

        var lines = content.lines
        var linesChanged = 0
        var unfixed: [Diagnostic] = []

        for diag in diagnostics {
            switch patch(for: diag, in: lines) {
            case .replace(let line, let patched):
                lines[line - 1] = patched
                linesChanged += 1
            case .noChange:
                break
            case .unfixed:
                unfixed.append(diag)
            }
        }

        guard linesChanged > 0 else {
            return FixResult(modifications: [], unfixed: unfixed)
        }

        // Create timestamped backup
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withFullDate, .withTime, .withDashSeparatorInDate]
        let timestamp = formatter.string(from: Date.now)
            .replacingOccurrences(of: ":", with: "-")
        let backupPath = "\(masterPlanPath).\(timestamp).backup"
        try content.write(toFile: backupPath, atomically: true, encoding: .utf8)

        // Write patched content
        let patchedContent = lines.joined(separator: "\n")
        try patchedContent.write(toFile: masterPlanPath, atomically: true, encoding: .utf8)

        let modification = FileModification(
            filePath: masterPlanPath,
            description: "Applied \(linesChanged) patches",
            linesChanged: linesChanged,
            backupPath: backupPath
        )

        return FixResult(modifications: [modification], unfixed: unfixed)
    }

    /// What one diagnostic does to the Master Plan.
    private enum PatchOutcome {
        /// Replace the 1-based `line` with `text`; counts as a patch.
        case replace(line: Int, text: String)
        /// The diagnostic was handled but its line needed no change.
        case noChange
        /// The diagnostic cannot be fixed automatically.
        case unfixed
    }

    /// The patch for one diagnostic against the current `lines`.
    private static func patch(for diag: Diagnostic, in lines: [String]) -> PatchOutcome {
        guard let ruleId = diag.ruleId else { return .unfixed }
        // Every fixable rule needs a line inside the file; without one it is unfixed.
        guard let line = diag.lineNumber, line >= 1, line <= lines.count else { return .unfixed }
        let original = lines[line - 1]

        switch ruleId {
        case "status.module-marked-incomplete":
            // Flip [ ] to [x]
            return changed(line, original, original.replacingOccurrences(of: "- [ ]", with: "- [x]"))

        case "status.stub-description-mismatch":
            // Remove "Stub only" or "Not started" from description
            var patched = original
            for stub in ["Stub only", "stub only", "Not started", "not started", "Not implemented", "not implemented"] {
                patched = patched.replacingOccurrences(of: stub, with: "Implemented")
            }
            return changed(line, original, patched)

        case "status.test-count-drift":
            // Update test count in parentheses
            guard let suggestedFix = diag.suggestedFix else { return .unfixed }
            return patchTestCount(line, original, suggestedFix: suggestedFix)

        case "status.roadmap-phase-stale":
            // Replace (CURRENT) with (COMPLETE)
            return changed(line, original, original.replacingOccurrences(of: "(CURRENT)", with: "(COMPLETE)"))

        case "status.last-updated-stale":
            // Update date to today
            return patchLastUpdated(line, original)

        case "status.module-marked-complete-missing",
             "status.phantom-module",
             "status.doc-doc-conflict":
            // These require human judgment — can't safely auto-fix
            return .unfixed

        default:
            return .unfixed
        }
    }

    /// A replacement when the text actually changed, otherwise nothing to do.
    private static func changed(_ line: Int, _ original: String, _ patched: String) -> PatchOutcome {
        patched != original ? .replace(line: line, text: patched) : .noChange
    }

    /// Replaces the `(N tests)` count on the line with the one in `suggestedFix`.
    private static func patchTestCount(_ line: Int, _ original: String, suggestedFix: String) -> PatchOutcome {
        // Extract new count from suggestedFix: "Update test count to (N tests)"
        let pattern = #"\((\d+)\s+tests?\)"#
        let regex: NSRegularExpression
        do {
            regex = try NSRegularExpression(pattern: pattern)
        } catch {
            logger.warning("Failed to compile test-count regex: \(error.localizedDescription, privacy: .public)")
            return .unfixed
        }
        guard let range = regex.firstMatch(
            in: original,
            range: NSRange(original.startIndex..., in: original)
        ) else { return .noChange }
        // Find the new count from suggestedFix
        guard let newMatch = regex.firstMatch(
            in: suggestedFix,
            range: NSRange(suggestedFix.startIndex..., in: suggestedFix)
        ),
              let newRange = Range(newMatch.range, in: suggestedFix),
              let oldRange = Range(range.range, in: original) else { return .noChange }
        var patched = original
        patched.replaceSubrange(oldRange, with: String(suggestedFix[newRange]))
        return .replace(line: line, text: patched)
    }

    /// Replaces the first `YYYY-MM-DD` on the line with today's date.
    private static func patchLastUpdated(_ line: Int, _ original: String) -> PatchOutcome {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withFullDate]
        let today = formatter.string(from: Date.now)
        let datePattern = #"\d{4}-\d{2}-\d{2}"#
        let dateRegex: NSRegularExpression
        do {
            dateRegex = try NSRegularExpression(pattern: datePattern)
        } catch {
            logger.warning("Failed to compile date regex: \(error.localizedDescription, privacy: .public)")
            return .unfixed
        }
        guard let match = dateRegex.firstMatch(
            in: original,
            range: NSRange(original.startIndex..., in: original)
        ),
              let range = Range(match.range, in: original) else { return .noChange }
        var patched = original
        patched.replaceSubrange(range, with: today)
        return .replace(line: line, text: patched)
    }
}
