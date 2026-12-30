import Foundation
import SwiftDeterminism
import QualityGateCore
import CorpusKit
import IJSAggregator
import IJSPolicyDiscovery

/// Checks institutional consistency by auditing the most recent telemetry
/// against the latest Pulse from the IJS corpus.
///
/// When the corpus is not configured, does not resolve, or holds nothing to compare
/// against, returns `.skipped` with a "Not checked: …" diagnostic naming the obstacle —
/// never `.passed`, because nothing was compared.
public struct ConsistencyChecker: QualityChecker, Sendable {

    /// Unique identifier for this checker.
    public let id = "consistency"

    /// Human-readable name for this checker.
    public let name = "Institutional Consistency"

    /// One sentence: what this checker finds. The README's description column.
    public let summary = "Institutional consistency scoring via IJS pulse and telemetry"

    /// The README section this checker is documented under.
    public let category = CheckerCategory.specialty

    /// What this checker's findings are about — see `CheckerKind`.
    public let kind = CheckerKind.institutional

    /// What this checker leaves behind — see `CheckerEffect`.
    public let effect = CheckerEffect.readOnly

    /// Analyses source without running it — safe to point at a stranger's package.
    public let executesProjectCode = false
    /// Creates a new consistency checker.
    public init() {}

    /// Which run a consistency result describes.
    ///
    /// The distinction is the point: a score printed inside a run reads as a statement about
    /// that run, and for a long time it was not one.
    enum AuditedRun: Sendable {
        /// The run that just completed, audited from its in-memory results.
        case current([CheckResult])
        /// No current run in scope — `--check consistency` in isolation. Falls back to the
        /// newest persisted telemetry, and says so.
        case newestPersisted
    }

    /// Audits the run that just completed.
    ///
    /// This is the entry point the CLI uses. `QualityChecker.check(configuration:)` receives
    /// only a `Configuration` — by design, and worth keeping — so a checker that needs the
    /// run's results cannot be a checker in the sweep. It becomes a post-run stage instead,
    /// which is the ADR this change carries: *a checker that audits a run must run after it.*
    ///
    /// - Parameters:
    ///   - results: Every `CheckResult` from this run, including skipped checkers.
    ///   - configuration: Project configuration.
    /// - Returns: A `CheckResult` describing this run's consistency with the institutional pulse.
    public func audit(
        results: [CheckResult],
        configuration: Configuration
    ) async throws -> CheckResult {
        try await evaluate(.current(results), configuration: configuration)
    }

    /// Runs the institutional consistency check against the IJS corpus.
    ///
    /// Retained for `--check consistency` in isolation, where there is no current run to audit.
    /// The lag is legitimate here rather than accidental — the caller asked for consistency
    /// alone — and the result says which run it read.
    public func check(configuration: Configuration) async throws -> CheckResult {
        try await evaluate(.newestPersisted, configuration: configuration)
    }

    private func evaluate(
        _ auditedRun: AuditedRun,
        configuration: Configuration
    ) async throws -> CheckResult {
        let startTime = ContinuousClock.now
        let config = configuration.consistency

        // Resolved, never read raw: `config.corpusPath` is what the file says, and the file
        // has said `${ORG_JUDGEMENT_CORPUS:-}`. See `CorpusLocation`.
        let corpusBasePath: String
        switch configuration.corpusLocation() {
        case .unconfigured:
            return notChecked(
                startTime: startTime,
                reason: "no `consistency.corpusPath` is configured.",
                ruleId: "consistency-unconfigured")

        case .rejected(let problem):
            // A warning, unlike its neighbours: this one is a mistake in the file rather
            // than a fact about the machine, and it is the mistake that went unseen.
            return notChecked(
                startTime: startTime,
                severity: .warning,
                message: "Not checked: \(problem.message)",
                ruleId: "consistency-corpus-missing")

        case .usable(let path):
            corpusBasePath = path
        }

        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: corpusBasePath, isDirectory: &isDirectory), // SAFETY: path resolved by CorpusLocation from validated config, not user input
              isDirectory.boolValue else {
            return notChecked(
                startTime: startTime,
                reason: "corpus path '\(corpusBasePath)' does not resolve to a directory.",
                ruleId: "consistency-corpus-missing")
        }

        let projectID = config.projectID
            ?? configuration.resolvedProjectRoot.lastPathComponent
        let corpus = CorpusPath(basePath: corpusBasePath, projectID: projectID)
        let writer = DirectCorpusTransport()

        guard let pulse = try await writer.readLatestPulse(from: corpus, beforeWeek: nil) else {
            return notChecked(
                startTime: startTime,
                reason: "the corpus at '\(corpusBasePath)' holds no institutional pulse.",
                ruleId: "consistency-no-pulse")
        }

        let now = Date()
        let thirtyDaysAgo = Calendar.gregorianUTC.date(byAdding: .day, value: -30, to: now) ?? now
        let recentMetadata = try await writer.readMetadata(
            from: corpus,
            startDate: thirtyDaysAgo,
            endDate: now
        )

        let recentCalibrations = try await writer.readCalibrations(
            from: corpus,
            startDate: thirtyDaysAgo,
            endDate: now
        )

        // Which run is being audited, and the note that says so. The current run's telemetry
        // is written *after* every checker completes, so "newest on disk" is always the run
        // before — which is how a clean run reported the previous run's findings and the only
        // workaround was "run it again and believe the second answer".
        guard let audited = auditedRunMetadata(
            auditedRun, recentMetadata: recentMetadata, projectID: projectID, configuration: configuration
        ) else {
            return notChecked(
                startTime: startTime,
                reason: "pulse \(pulse.weekLabel) was found, but the corpus holds no telemetry "
                    + "for '\(projectID)' from the last 30 days.",
                ruleId: "consistency-no-metadata")
        }

        let latestMetadata = audited.metadata
        let provenanceNote = audited.note
        let scorer = Self.scorer(for: config)

        let auditor = PolicyDiscoveryAuditor(writer: writer, scorer: scorer)
        let report = await auditor.audit(metadata: latestMetadata, against: pulse)

        // First, so a reader knows which run the findings below describe before reading them.
        var diagnostics: [Diagnostic] = [provenanceNote]

        for finding in report.findings {
            let severity: Diagnostic.Severity = finding.isRecurringInPulse ? .warning : .note
            diagnostics.append(Diagnostic(
                severity: severity,
                message: finding.explanation,
                ruleId: "consistency-finding.\(finding.matchType.rawValue)"
            ))
        }

        let scoreFormatted = report.consistencyScore.formatted(.number.precision(.fractionLength(2)))
        let thresholdFormatted = config.consistencyThreshold.formatted(.number.precision(.fractionLength(2)))
        diagnostics.append(Diagnostic(
            severity: .note,
            message: "Institutional consistency score: \(scoreFormatted) (threshold: \(thresholdFormatted), pulse: \(report.pulseWeekLabel), validity: \(report.baselineValidity))",
            ruleId: "consistency-score"
        ))

        diagnostics.append(contentsOf: calibrationRecommendations(
            metadata: recentMetadata,
            calibrations: recentCalibrations
        ))

        // The score note above stays a note: telemetry parses the score out of its message.
        // A score below the threshold is this checker's one gating verdict, so it gets a
        // warning of its own — otherwise the status is WARNING while every finding is a
        // note, and a run fails `--strict` over a summary that prints `0 warning(s)`.
        let belowThreshold = report.consistencyScore < config.consistencyThreshold
        if belowThreshold {
            diagnostics.append(Diagnostic(
                severity: .warning,
                message: "Institutional consistency score \(scoreFormatted) is below the threshold \(thresholdFormatted)",
                ruleId: "consistency-below-threshold"
            ))
        }
        let status: CheckResult.Status = belowThreshold ? .warning : .passed

        return makeResult(startTime: startTime, status: status, diagnostics: diagnostics)
    }

    /// The run being audited and the note that says which one it is, or `nil` when the
    /// newest persisted run was asked for and the corpus holds none.
    private func auditedRunMetadata(
        _ auditedRun: AuditedRun,
        recentMetadata: [CheckResultMetadata],
        projectID: String,
        configuration: Configuration
    ) -> (metadata: CheckResultMetadata, note: Diagnostic)? {
        let config = configuration.consistency
        switch auditedRun {
        case .current(let results):
            let latestMetadata = CheckResultMetadata(
                projectID: projectID,
                timestamp: Date(),
                environment: ProcessInfo.processInfo.environment["CI"] != nil ? .ci : .local,
                // Both this audit and the record `TelemetryEmission` persists resolve ownership
                // through `IJSConfig.resolvedOwner`, so they cannot name different owners.
                decisionOwner: configuration.ijs.resolvedOwner(),
                results: results,
                overrides: [],
                riskTier: RiskTier(rawValue: config.defaultRiskTier) ?? .operational,
                ethicalFlags: [],
                consistencyScore: nil
            )
            return (latestMetadata, Diagnostic(
                severity: .note,
                message: "Auditing the current run.",
                ruleId: "consistency-audited-run"
            ))

        case .newestPersisted:
            guard let newest = recentMetadata.sorted(by: { $0.timestamp > $1.timestamp }).first else {
                return nil
            }
            return (newest, Diagnostic(
                severity: .note,
                message: "Auditing previous run \(ISO8601DateFormatter().string(from: newest.timestamp)) — no current run in scope.",
                ruleId: "consistency-audited-run"
            ))
        }
    }

    /// The scorer, with the configured weights when there are any.
    private static func scorer(for config: ConsistencyCheckerConfig) -> ConsistencyScorer {
        guard let weights = config.scorerWeights else { return ConsistencyScorer() }
        return ConsistencyScorer(weights: ScorerWeights(
            clusterMatch: weights.clusterMatch,
            anomalyPattern: weights.anomalyPattern,
            unaddressedPolicy: weights.unaddressedPolicy,
            recurrenceBonus: weights.recurrenceBonus,
            suppressionPattern: weights.suppressionPattern
        ))
    }

    private static let minimumSampleCount = 30
    private static let falsePositiveThreshold = 0.5

    private func calibrationRecommendations(
        metadata: [CheckResultMetadata],
        calibrations: [JudgmentCalibration]
    ) -> [Diagnostic] {
        var samplesByChecker: [String: Int] = [:]
        for entry in metadata {
            for result in entry.results {
                samplesByChecker[result.checkerId, default: 0] += 1
            }
        }

        var totalByChecker: [String: Int] = [:]
        var impreciseByChecker: [String: Int] = [:]

        for calibration in calibrations {
            guard let checkerId = Self.overriddenCheckerID(calibration) else { continue }

            totalByChecker[checkerId, default: 0] += 1
            if calibration.rootCauseAnalysis.rootCause == "imprecise" {
                impreciseByChecker[checkerId, default: 0] += 1
            }
        }

        var results: [Diagnostic] = []

        for (checkerId, sampleCount) in samplesByChecker where sampleCount >= Self.minimumSampleCount {
            guard let total = totalByChecker[checkerId], total > 0 else { continue }
            let imprecise = impreciseByChecker[checkerId] ?? 0
            let fpRate = Double(imprecise) / Double(total)
            guard fpRate > Self.falsePositiveThreshold else { continue }

            let fpPercent = Int((fpRate * 100).rounded())
            results.append(Diagnostic(
                severity: .note,
                message: "Checker '\(checkerId)' has a \(fpPercent)% false positive rate across \(sampleCount) runs. Consider tuning the checker or adding exemption patterns.",
                ruleId: "calibration-recommended"
            ))
        }

        return results
    }

    /// The checker whose rule a calibration's override silenced, from a proximate cause of the
    /// form `Override of <checker>.<rule>:…`; `nil` for any other calibration.
    private static func overriddenCheckerID(_ calibration: JudgmentCalibration) -> String? {
        let proximate = calibration.rootCauseAnalysis.proximateCause
        guard proximate.hasPrefix("Override of ") else { return nil }
        let afterPrefix = proximate.dropFirst("Override of ".count)
        guard let colonIndex = afterPrefix.firstIndex(of: ":") else { return nil }
        let ruleId = String(afterPrefix[afterPrefix.startIndex..<colonIndex])
        guard let dotIndex = ruleId.firstIndex(of: ".") else { return nil }
        return String(ruleId[ruleId.startIndex..<dotIndex])
    }

    /// The result for "nothing was compared" — `.skipped`, never `.passed`.
    ///
    /// Each of these used to return `.passed` under a note that read "consistency check
    /// skipped": a message and a status that disagreed, where the status is what the summary
    /// counts and what a reader of a green run sees. Two repositories reported consistency
    /// as passing for three weeks while it was reading a directory that was not the corpus.
    /// `StatusAuditor` already answers a missing plan this way, for the same reason.
    private func notChecked(
        startTime: ContinuousClock.Instant,
        reason: String,
        ruleId: String
    ) -> CheckResult {
        notChecked(
            startTime: startTime,
            severity: .note,
            message: "Not checked: \(reason) Nothing was compared; this is not a pass.",
            ruleId: ruleId)
    }

    private func notChecked(
        startTime: ContinuousClock.Instant,
        severity: Diagnostic.Severity,
        message: String,
        ruleId: String
    ) -> CheckResult {
        makeResult(
            startTime: startTime,
            status: .skipped,
            diagnostics: [Diagnostic(severity: severity, message: message, ruleId: ruleId)])
    }

    private func makeResult(
        startTime: ContinuousClock.Instant,
        status: CheckResult.Status,
        diagnostics: [Diagnostic]
    ) -> CheckResult {
        CheckResult(
            checkerId: id,
            status: status,
            diagnostics: diagnostics,
            duration: ContinuousClock.now - startTime
        )
    }
}
