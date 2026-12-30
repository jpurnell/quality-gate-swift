import Foundation
import SwiftDeterminism
import BusinessMath
import CorpusKit
import IJSAggregator
import QualityGateLogging

/// Orchestrates Pulse generation from corpus telemetry with statistical analysis.
///
/// The Refiner is purely computational — it reads corpus data via TelemetryWriter
/// and produces model objects. It performs no file I/O directly.
public actor PulseRefiner {

    // Qualified: this file imports BusinessMath and QualityGateLogging, and on Linux both
    // export a public `Logger` — BusinessMath aliases its fallback, QualityGateLogging
    // aliases QGLogger — so the bare name is ambiguous there and resolves fine on Darwin.
    // A name two packages both supply needs saying which one is meant.
    static let logger = QualityGateLogging.Logger(subsystem: "com.quality-gate", category: "PulseRefiner")
    static let minimumConsecutiveAppearances = 3
    static let minimumAffectedProjectsForRecurring = 2

    /// The checker whose diagnostics describe the corpus rather than the code.
    ///
    /// Its id is spelled here rather than imported: `ConsistencyChecker` is downstream of this
    /// module, and depending on it to learn one string would invert the graph. The cost of the
    /// literal is that a rename must update this line, which is why the tests assert on the
    /// behaviour rather than on the constant.
    static let auditorCheckerId = "consistency"
    private let writer: any CorpusTransport

    /// Creates a new pulse refiner.
    /// - Parameter writer: The corpus transport for I/O (Phase 3a seam).
    public init(writer: any CorpusTransport) {
        self.writer = writer
    }

    /// Generates an InstitutionalPulse with full statistical analysis.
    public func refine(
        from corpusPaths: [CorpusPath],
        windowStart: Date,
        windowEnd: Date,
        previousPulse: InstitutionalPulse?,
        lookbackDays: Int = 90,
        manifest: CorpusManifest? = nil,
        label: String? = nil
    ) async throws -> InstitutionalPulse {
        let lookbackStart = Calendar.gregorianUTC.date(
            byAdding: .day, value: -lookbackDays, to: windowStart
        ) ?? windowStart

        var allWindowMetadata: [CheckResultMetadata] = []
        var allWindowCalibrations: [JudgmentCalibration] = []
        var allBaselineMetadata: [CheckResultMetadata] = []
        var projectSnapshots: [String: [DailySnapshot]] = [:]
        var projectTrends: [String: [TrendAnalysis]] = [:]

        for corpus in corpusPaths {
            let windowMeta = try await writer.readMetadata(
                from: corpus, startDate: windowStart, endDate: windowEnd
            )
            let windowCal = try await writer.readCalibrations(
                from: corpus, startDate: windowStart, endDate: windowEnd
            )
            let baselineMeta = try await writer.readMetadata(
                from: corpus, startDate: lookbackStart, endDate: windowStart
            )

            allWindowMetadata.append(contentsOf: windowMeta)
            allWindowCalibrations.append(contentsOf: windowCal)
            allBaselineMetadata.append(contentsOf: baselineMeta)

            let projWindowSnapshots = buildSnapshots(from: windowMeta, scope: corpus.projectID)
            projectSnapshots[corpus.projectID] = projWindowSnapshots

            let allProjectMeta = baselineMeta + windowMeta
            let allProjectSnapshots = buildSnapshots(from: allProjectMeta, scope: corpus.projectID)
            let trends = analyzeTrends(from: allProjectSnapshots)
            projectTrends[corpus.projectID] = trends
        }

        let allMeta = allBaselineMetadata + allWindowMetadata
        let corpusSnapshots = buildSnapshots(from: allMeta, scope: "corpus")
        let corpusTrends = analyzeTrends(from: corpusSnapshots)

        let windowCorpusSnapshots = buildSnapshots(from: allWindowMetadata, scope: "corpus")

        var allAnomalies = projectAnomalies(projectSnapshots: projectSnapshots, projectTrends: projectTrends)
        let corpusAnomalies = detectAnomalies(
            windowSnapshots: windowCorpusSnapshots,
            baselineTrends: corpusTrends
        )
        allAnomalies.append(contentsOf: corpusAnomalies)

        let previousClusters = previousPulse?.violationClusters ?? []
        var clusters = detectClusters(
            from: allWindowMetadata,
            calibrations: allWindowCalibrations,
            previousClusters: previousClusters
        )

        var allComplexityReports: [ComplexityReport] = []
        var projectComplexityReports: [String: [ComplexityReport]] = [:]
        for corpus in corpusPaths {
            let reports = await complexityReports(for: corpus, startDate: lookbackStart, endDate: windowEnd)
            allComplexityReports.append(contentsOf: reports)
            if !reports.isEmpty {
                projectComplexityReports[corpus.projectID] = reports
            }
        }

        let complexityClusters = detectComplexityClusters(
            from: allComplexityReports,
            previousClusters: previousClusters
        )
        clusters.append(contentsOf: complexityClusters)
        clusters.sort { $0.occurrenceCount > $1.occurrenceCount }

        let complexityTrends = allComplexityReports.isEmpty
            ? nil
            : complexityTrends(
                reports: allComplexityReports,
                projectReports: projectComplexityReports,
                windowStart: windowStart,
                scope: corpusPaths.count == 1 ? corpusPaths[0].projectID : "corpus")

        // Build per-project metadata dict for weighted scoring, filtering out
        // partial runs and deduplicating to one run per calendar day
        let projectMetadataByProject = filterMetadataForScoring(
            Dictionary(grouping: allWindowMetadata, by: \.projectID)
        )

        // Tier classification
        let tiers = classifyProjects(projectSnapshots: projectSnapshots, windowEnd: windowEnd, manifest: manifest)

        // Weighted scores
        let weightedScores = computeWeightedScores(projectMetadata: projectMetadataByProject)

        // Trajectories
        let trajectories = computeTrajectories(
            projectWeightedScores: weightedScores,
            projectSnapshots: projectSnapshots,
            projectMetadata: projectMetadataByProject
        )

        // Anomaly gating
        let gatedAnomalies = allAnomalies.map { anomaly in
            AnomalyGate.evaluate(
                anomaly: anomaly,
                baselineValidity: anomaly.baselineValidity
            )
        }

        // Group snapshots
        let groupSnaps = computeGroupSnapshots(
            projectSnapshots: projectSnapshots,
            groups: manifest?.groups ?? [:]
        )

        let result = buildStatistics(
            windowMetadata: allWindowMetadata,
            calibrations: allWindowCalibrations,
            corpusTrends: corpusTrends,
            projectTrends: projectTrends,
            anomalies: allAnomalies,
            corpusSnapshots: windowCorpusSnapshots,
            projectSnapshots: projectSnapshots,
            complexityTrends: complexityTrends,
            weightedScores: weightedScores.isEmpty ? nil : weightedScores,
            gatedAnomalies: gatedAnomalies.isEmpty ? nil : gatedAnomalies
        )

        let weekLabel = isoWeekLabel(for: windowStart)

        return InstitutionalPulse(
            windowStart: windowStart,
            windowEnd: windowEnd,
            weekLabel: weekLabel,
            label: label,
            projects: corpusPaths.map(\.projectID),
            statistics: result.statistics,
            violationClusters: clusters,
            proposedPolicyUpdates: allWindowCalibrations.compactMap(\.proposedPolicyUpdate),
            calibrationSummaries: allWindowCalibrations.map(\.pulseContribution),
            narrative: nil,
            generatedAt: Date(),
            projectTiers: tiers.isEmpty ? nil : tiers,
            projectTrajectories: trajectories.isEmpty ? nil : trajectories,
            groupSnapshots: groupSnaps.isEmpty ? nil : groupSnaps,
            currentSnapshot: result.currentSnapshot
        )
    }

    /// Each project's window anomalies against its own baseline trends.
    private func projectAnomalies(
        projectSnapshots: [String: [DailySnapshot]],
        projectTrends: [String: [TrendAnalysis]]
    ) -> [StatisticalAnomaly] {
        var allAnomalies: [StatisticalAnomaly] = []
        for (projectID, windowSnaps) in projectSnapshots {
            guard let trends = projectTrends[projectID] else { continue }
            let anomalies = detectAnomalies(
                windowSnapshots: windowSnaps,
                baselineTrends: trends
            )
            allAnomalies.append(contentsOf: anomalies)
        }
        return allAnomalies
    }

    /// One project's complexity reports over the lookback, or none (logged) when they cannot be read.
    private func complexityReports(for corpus: CorpusPath, startDate: Date, endDate: Date) async -> [ComplexityReport] {
        do {
            return try await writer.readComplexityReports(
                from: corpus, startDate: startDate, endDate: endDate
            )
        } catch {
            Self.logger.warning("Failed to read complexity reports for \(corpus.projectID, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return []
        }
    }

    /// Complexity trends for the window against its baseline, each enriched with the
    /// patterns emerging across projects.
    private func complexityTrends(
        reports allComplexityReports: [ComplexityReport],
        projectReports projectComplexityReports: [String: [ComplexityReport]],
        windowStart: Date,
        scope: String
    ) -> [ComplexityTrend]? {
        let windowReports = allComplexityReports.filter { $0.timestamp >= windowStart }
        let baselineReports = allComplexityReports.filter { $0.timestamp < windowStart }
        let trends = buildComplexityTrends(
            windowReports: windowReports,
            baselineReports: baselineReports,
            scope: scope
        )

        let crossProjectPatterns = detectCrossProjectPatterns(
            projectReports: projectComplexityReports
        )
        guard !crossProjectPatterns.isEmpty, let trends else { return trends }
        return trends.map { trend in
            ComplexityTrend(
                metricName: trend.metricName,
                trend: trend.trend,
                topDriftingModules: trend.topDriftingModules,
                emergingPatterns: trend.emergingPatterns + crossProjectPatterns.filter {
                    !trend.emergingPatterns.contains($0)
                },
                resolvedPatterns: trend.resolvedPatterns
            )
        }
    }

    /// Builds DailySnapshots from metadata, grouped by date and scope.
    public func buildSnapshots(
        from metadata: [CheckResultMetadata],
        scope: String
    ) -> [DailySnapshot] {
        guard !metadata.isEmpty else { return [] }

        // Pinning the zone onto `Calendar.current` fixed half of this: the calendar *system*
        // stayed the runner's, so a Japanese or Buddhist locale bucketed the same instant into
        // a different year. `gregorianUTC` fixes both.
        let utcCalendar = Calendar.gregorianUTC

        let grouped = Dictionary(grouping: metadata) { meta -> DateComponents in
            utcCalendar.dateComponents([.year, .month, .day], from: meta.timestamp)
        }

        return grouped.compactMap { (components, records) -> DailySnapshot? in
            guard let date = utcCalendar.date(from: components) else { return nil }

            let gateRuns = records.count
            let passedRuns = records.filter { meta in
                meta.results.allSatisfy { $0.status.isPassing }
            }.count
            let failedRuns = gateRuns - passedRuns
            // Use only the latest run's overrides — they're point-in-time, not cumulative.
            let latestRecord = records.max(by: { $0.timestamp < $1.timestamp })
            var overridesByRiskTier: [RiskTier: Int] = [:]
            if let latest = latestRecord {
                for override in latest.overrides {
                    overridesByRiskTier[override.riskTier, default: 0] += 1
                }
            }
            let overrides = latestRecord?.overrides.count ?? 0
            let calibrationCount = 0

            var failuresByChecker: [String: Int] = [:]
            for meta in records {
                for result in meta.results where result.status == .failed {
                    failuresByChecker[result.checkerId, default: 0] += 1
                }
            }

            return DailySnapshot(
                date: date,
                scope: scope,
                gateRuns: gateRuns,
                passedRuns: passedRuns,
                failedRuns: failedRuns,
                overrides: overrides,
                calibrations: calibrationCount,
                failuresByChecker: failuresByChecker,
                overridesByRiskTier: overridesByRiskTier
            )
        }.sorted { $0.date < $1.date }
    }

    /// Computes trend analyses for a set of daily snapshots.
    public func analyzeTrends(
        from snapshots: [DailySnapshot]
    ) -> [TrendAnalysis] {
        guard snapshots.count >= 3 else { return [] }

        let metrics: [(String, (DailySnapshot) -> Double)] = [
            ("passRate", \.passRate),
            ("failureRate", \.failureRate),
            ("overrideRate", \.overrideRate),
            ("calibrationRate", \.calibrationRate),
        ]

        return metrics.compactMap { (name, extractor) in
            let values = snapshots.map(extractor)
            return TrendAnalysis.compute(metric: name, values: values)
        }
    }

    /// Detects statistical anomalies by comparing window snapshots against baseline trends.
    public func detectAnomalies(
        windowSnapshots: [DailySnapshot],
        baselineTrends: [TrendAnalysis],
        threshold: Double = 1.645
    ) -> [StatisticalAnomaly] {
        guard !windowSnapshots.isEmpty, !baselineTrends.isEmpty else { return [] }

        let metricExtractors: [String: (DailySnapshot) -> Double] = [
            "passRate": \.passRate,
            "failureRate": \.failureRate,
            "overrideRate": \.overrideRate,
            "calibrationRate": \.calibrationRate,
        ]

        let positiveMetrics: Set<String> = ["passRate"]

        var anomalies: [StatisticalAnomaly] = []

        for trend in baselineTrends {
            guard trend.standardDeviation > 0,
                  let extractor = metricExtractors[trend.metric] else { continue }
            let isPositiveMetric = positiveMetrics.contains(trend.metric)

            for snapshot in windowSnapshots {
                if let anomaly = Self.anomaly(
                    in: snapshot, against: trend, observed: extractor(snapshot),
                    threshold: threshold, isPositiveMetric: isPositiveMetric) {
                    anomalies.append(anomaly)
                }
            }
        }

        return anomalies
    }

    /// The anomaly `observed` represents against `trend`, or `nil` when its |z| is under `threshold`.
    private static func anomaly(
        in snapshot: DailySnapshot, against trend: TrendAnalysis, observed: Double,
        threshold: Double, isPositiveMetric: Bool
    ) -> StatisticalAnomaly? {
        let z = BusinessMath.standardize(x: observed, mean: trend.mean, stdev: trend.standardDeviation)
        let absZ = abs(z)

        guard absZ >= threshold else { return nil }

        let severity: CorpusKit.AnomalySeverity
        if absZ >= 3.0 {
            severity = .extreme
        } else if absZ >= 1.96 {
            severity = .significant
        } else {
            severity = .notable
        }

        let direction: AnomalyDirection
        if isPositiveMetric {
            direction = z > 0 ? .positive : .negative
        } else {
            direction = z > 0 ? .negative : .positive
        }

        return StatisticalAnomaly(
            metric: trend.metric,
            observedValue: observed,
            expectedValue: trend.mean,
            zScore: z,
            severity: severity,
            date: snapshot.date,
            scope: snapshot.scope,
            direction: direction,
            baselineValidity: trend.validity
        )
    }

    /// Detects violation clusters and marks recurring patterns.
    public func detectClusters(
        from metadata: [CheckResultMetadata],
        calibrations: [JudgmentCalibration],
        previousClusters: [ViolationCluster]
    ) -> [ViolationCluster] {
        let (ruleOccurrences, ruleProjects) = Self.countViolations(in: metadata)

        let previousByRule = Dictionary(
            uniqueKeysWithValues: previousClusters.map { ($0.ruleId, $0) }
        )

        var rootCauseCounts: [String: Int] = [:]
        var failedStepCounts: [FiveStepStage: Int] = [:]
        for cal in calibrations {
            rootCauseCounts[cal.rootCauseAnalysis.rootCause, default: 0] += 1
            failedStepCounts[cal.rootCauseAnalysis.failedStep, default: 0] += 1
        }

        let dominantRootCause = rootCauseCounts
            .sorted { ($0.value, $1.key) > ($1.value, $0.key) }
            .first?.key
        let dominantFailedStep = failedStepCounts
            .sorted { $0.value > $1.value }
            .first?.key

        return ruleOccurrences
            .filter { $0.value >= 2 }
            .map { (ruleId, count) in
                let prior = previousByRule[ruleId]
                let appearances = prior.map { ($0.consecutiveAppearances ?? 1) + 1 } ?? 1
                return ViolationCluster(
                    ruleId: ruleId,
                    occurrenceCount: count,
                    affectedProjectCount: ruleProjects[ruleId]?.count ?? 0,
                    dominantRootCause: dominantRootCause,
                    dominantFailedStep: dominantFailedStep,
                    isRecurring: appearances >= Self.minimumConsecutiveAppearances
                        && (ruleProjects[ruleId]?.count ?? 0) >= Self.minimumAffectedProjectsForRecurring,
                    consecutiveAppearances: appearances
                )
            }
            .sorted { $0.occurrenceCount > $1.occurrenceCount }
    }

    // MARK: - Private Helpers

    /// How often each rule was violated across `metadata`, and in which projects.
    private static func countViolations(
        in metadata: [CheckResultMetadata]
    ) -> (occurrences: [String: Int], projects: [String: Set<String>]) {
        var ruleOccurrences: [String: Int] = [:]
        var ruleProjects: [String: Set<String>] = [:]

        for meta in metadata {
            // The auditor's own output is not evidence about the code it audits. A
            // `consistency-finding.*` diagnostic reports *on* violations; it is not a
            // violation of anything, which is the coverage-note category error one level up.
            //
            // It stayed hidden while counting required a failed checker, because `consistency`
            // reports `passed` or `warning` and never `failed`. The moment warnings from
            // passing checkers began counting, it accumulated 322 occurrences in one pulse —
            // and it inflates monotonically, since every run's telemetry carries the finding
            // and nothing can ever drive it down.
            for result in meta.results where result.checkerId != Self.auditorCheckerId {
                // Severity is the only test, in both directions.
                //
                // A failing checker's notes are not violations: counting them gave
                // `doc-code.coverage` a cluster of 1,903 from a diagnostic that is `note` in
                // all 12,844 recorded occurrences and is emitted when the checker *succeeds*,
                // so no repository could drive it to zero.
                //
                // And a passing checker's warnings *are* violations: `doc-lint` passes while
                // emitting them, and a `status == .failed` filter dropped them with the whole
                // checker — so a rule could be violated every run for weeks and never cluster.
                for diagnostic in result.diagnostics where diagnostic.isViolation {
                    guard let ruleId = diagnostic.ruleId else { continue }
                    ruleOccurrences[ruleId, default: 0] += 1
                    ruleProjects[ruleId, default: []].insert(meta.projectID)
                }
            }
        }
        return (ruleOccurrences, ruleProjects)
    }


    private func buildStatistics(
        windowMetadata: [CheckResultMetadata],
        calibrations: [JudgmentCalibration],
        corpusTrends: [TrendAnalysis],
        projectTrends: [String: [TrendAnalysis]],
        anomalies: [StatisticalAnomaly],
        corpusSnapshots: [DailySnapshot],
        projectSnapshots: [String: [DailySnapshot]],
        complexityTrends: [ComplexityTrend]? = nil,
        weightedScores: [String: Double]? = nil,
        gatedAnomalies: [AnomalyGate]? = nil
    ) -> (statistics: PulseStatistics, currentSnapshot: CurrentSnapshot) {
        let totalGateRuns = windowMetadata.count
        let passedRuns = windowMetadata.filter { meta in
            meta.results.allSatisfy { $0.status.isPassing }
        }.count
        let failedRuns = totalGateRuns - passedRuns
        // Count overrides from the latest run per project only.
        // Overrides are point-in-time annotations — accumulating across
        // all runs inflates the count when line numbers shift between commits.
        let latestByProject = Self.latestRunPerProject(windowMetadata)
        let (totalOverrides, overridesByRiskTier) = Self.uniqueOverrides(in: latestByProject)

        var failuresByChecker: [String: Int] = [:]
        for meta in windowMetadata {
            for result in meta.results where result.status == .failed {
                failuresByChecker[result.checkerId, default: 0] += 1
            }
        }

        var rootCauseDistribution: [String: Int] = [:]
        var failedStepDistribution: [FiveStepStage: Int] = [:]
        for cal in calibrations {
            rootCauseDistribution[cal.rootCauseAnalysis.rootCause, default: 0] += 1
            failedStepDistribution[cal.rootCauseAnalysis.failedStep, default: 0] += 1
        }

        let consistencyScores = windowMetadata.compactMap(\.consistencyScore)
        let meanConsistencyScore: Double? = consistencyScores.isEmpty
            ? nil
            : consistencyScores.reduce(0, +) / Double(consistencyScores.count)

        let snapshot = Self.currentSnapshot(latestByProject: latestByProject, totalOverrides: totalOverrides)

        let statistics = PulseStatistics(
            totalGateRuns: totalGateRuns,
            passedRuns: passedRuns,
            failedRuns: failedRuns,
            totalOverrides: totalOverrides,
            totalCalibrations: calibrations.count,
            overridesByRiskTier: overridesByRiskTier,
            failuresByChecker: failuresByChecker,
            rootCauseDistribution: rootCauseDistribution,
            failedStepDistribution: failedStepDistribution,
            meanConsistencyScore: meanConsistencyScore,
            corpusTrends: corpusTrends,
            projectTrends: projectTrends,
            anomalies: anomalies,
            corpusSnapshots: corpusSnapshots,
            projectSnapshots: projectSnapshots,
            complexityTrends: complexityTrends,
            weightedScores: weightedScores,
            gatedAnomalies: gatedAnomalies
        )

        return (statistics: statistics, currentSnapshot: snapshot)
    }

    /// The newest run of each project in `windowMetadata`.
    private static func latestRunPerProject(_ windowMetadata: [CheckResultMetadata]) -> [String: CheckResultMetadata] {
        var latestByProject: [String: CheckResultMetadata] = [:]
        for meta in windowMetadata {
            if let existing = latestByProject[meta.projectID] {
                if meta.timestamp > existing.timestamp {
                    latestByProject[meta.projectID] = meta
                }
            } else {
                latestByProject[meta.projectID] = meta
            }
        }
        return latestByProject
    }

    /// Distinct overrides (by rule, file and line) across the latest runs, and their count per risk tier.
    private static func uniqueOverrides(
        in latestByProject: [String: CheckResultMetadata]
    ) -> (total: Int, byRiskTier: [RiskTier: Int]) {
        var uniqueOverrideKeys: Set<String> = []
        var overridesByRiskTier: [RiskTier: Int] = [:]
        for meta in latestByProject.values {
            for override in meta.overrides {
                let key = "\(override.diagnosticOverride.ruleId):\(override.diagnosticOverride.filePath ?? ""):\(override.diagnosticOverride.lineNumber ?? 0)"
                if uniqueOverrideKeys.insert(key).inserted {
                    overridesByRiskTier[override.riskTier, default: 0] += 1
                }
            }
        }
        return (uniqueOverrideKeys.count, overridesByRiskTier)
    }

    /// The present state: each project's latest run, and how many projects each checker is failing in.
    private static func currentSnapshot(
        latestByProject: [String: CheckResultMetadata], totalOverrides: Int
    ) -> CurrentSnapshot {
        var snapshotFailingCheckers: [String: Int] = [:]
        let projectStatuses: [CurrentSnapshot.ProjectStatus] = latestByProject.values.map { meta in
            let failed = meta.results.filter { $0.status == .failed }.map(\.checkerId)
            for checker in failed {
                snapshotFailingCheckers[checker, default: 0] += 1
            }
            let allPassed = meta.results.allSatisfy { $0.status.isPassing }
            return CurrentSnapshot.ProjectStatus(
                projectID: meta.projectID,
                allPassed: allPassed,
                failedCheckers: failed,
                lastRunDate: meta.timestamp,
                overrideCount: meta.overrides.count
            )
        }.sorted { $0.projectID < $1.projectID }

        return CurrentSnapshot(
            projects: projectStatuses,
            totalOverrides: totalOverrides,
            totalComplianceCount: latestByProject.values.reduce(0) { $0 + $1.complianceCount },
            failingCheckers: snapshotFailingCheckers
        )
    }

    private func isoWeekLabel(for date: Date) -> String {
        let calendar = Calendar.iso8601UTC
        let year = calendar.component(.yearForWeekOfYear, from: date)
        let week = calendar.component(.weekOfYear, from: date)
        let yearStr = "\(year)"
        let weekStr = week < 10 ? "0\(week)" : "\(week)"
        return "\(yearStr)-W\(weekStr)"
    }
}
