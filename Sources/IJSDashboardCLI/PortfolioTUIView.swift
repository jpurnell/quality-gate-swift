import Foundation
import IJSAggregator
import IJSDashboardCore
import CorpusKit
import SwiftCLIKit

/// Renders the portfolio overview as a box-drawn terminal frame.
public enum PortfolioTUIView: Sendable {

    private static let timelineWidth = 10

    /// Produces a formatted string for the portfolio view with project rows, gauges, and selection highlight.
    public static func render(
        portfolio: PortfolioSummary,
        projects: [ProjectSummary],
        allRuns: [String: [TimestampedRun]],
        state: DashboardState,
        width: Int,
        pulse: InstitutionalPulse? = nil
    ) -> String {
        var buf = ScreenBuffer(width: width)

        let active = projects.filter { $0.lifecycle == .active }
        let sunset = projects.filter { $0.lifecycle == .sunset }

        appendHeader(to: &buf, portfolio: portfolio, state: state, width: width, pulse: pulse)

        let anomalyByScope = buildAnomalyLookup(pulse: pulse)

        appendProjectTable(
            to: &buf, active: active, allRuns: allRuns, state: state,
            anomalyByScope: anomalyByScope, width: width)
        appendWorstCheckers(to: &buf, portfolio: portfolio, width: width)
        appendSunset(to: &buf, sunset: sunset, width: width)
        if let pulse {
            appendPulseSections(to: &buf, pulse: pulse, width: width)
        }

        buf.appendLine(DashboardChrome.sectionRule(width: width))

        let helpLine = ANSICodes.dim + "  \u{2191}\u{2193} Navigate  \u{2190}\u{2192} Expand/Pulse  Enter Select  Scroll/PgUp/PgDn Viewport  s Sort  q Quit" + ANSICodes.reset
        buf.appendLine(helpLine)

        return buf.raw
    }

    /// Title rule, status counts and the compact pulse line with its week navigator.
    private static func appendHeader(
        to buf: inout ScreenBuffer,
        portfolio: PortfolioSummary,
        state: DashboardState,
        width: Int,
        pulse: InstitutionalPulse?
    ) {
        buf.appendLine(DashboardChrome.titleRule(" IJS Portfolio Dashboard ", width: width))
        buf.appendLine(boxRow("", width: width))

        var statusParts = ["\(portfolio.totalProjects) active", "\(portfolio.passingProjects) passing", "\(portfolio.failingProjects) failing"]
        if portfolio.sunsetProjects > 0 {
            statusParts.append("\(portfolio.sunsetProjects) sunset")
        }
        let statusLine = "  " + statusParts.joined(separator: " | ")
        buf.appendLine(boxRow(statusLine, width: width))

        if let pulse {
            let stats = pulse.statistics
            let passRateStr = stats.passRate.formatted(.number.precision(.fractionLength(1)))
            var compactParts = [
                "\(stats.totalGateRuns) runs",
                "\(passRateStr)% pass",
                "\(stats.totalOverrides) overrides",
            ]
            if let score = stats.meanConsistencyScore {
                let scoreStr = score.formatted(.number.precision(.fractionLength(2)))
                compactParts.append("Consistency: \(scoreStr)")
            }
            let displayLabel = pulse.label ?? pulse.weekLabel
            let labelNav = renderLabelNavigator(state: state, label: displayLabel)
            buf.appendLine(boxRow("  " + labelNav + "  " + compactParts.joined(separator: "  "), width: width))
        }

        buf.appendLine(boxRow("", width: width))
    }

    /// The column header row, with the sort indicator on the active sort column.
    private static func tableHeader(state: DashboardState, nameWidth: Int) -> String {
        let sortIndicator = state.sortAscending ? "\u{25B2}" : "\u{25BC}"
        let nameLabel = state.sortKey == .name
            ? "Project \(sortIndicator)" : "Project  "
        let statusLabel = state.sortKey == .status
            ? "Status\(sortIndicator)" : "Status "
        let healthLabel = state.sortKey == .passRate
            ? "Health    \(sortIndicator)" : "Health     "
        let runsLabel = state.sortKey == .runs
            ? "Runs\(sortIndicator)" : "Runs "
        return "  " + nameLabel.padding(toLength: nameWidth + 2, withPad: " ", startingAt: 0)
            + "\(statusLabel)  \(healthLabel) \(runsLabel) Anomaly"
    }

    /// The group and project rows, with the selected one highlighted.
    private static func appendProjectTable(
        to buf: inout ScreenBuffer,
        active: [ProjectSummary],
        allRuns: [String: [TimestampedRun]],
        state: DashboardState,
        anomalyByScope: [String: String],
        width: Int
    ) {
        let visibleRows = state.visibleRows
        guard !visibleRows.isEmpty else { return }
        let nameWidth = min(max(width - 58, 16), 26)
        buf.appendLine(boxRow(tableHeader(state: state, nameWidth: nameWidth), width: width))
        buf.appendLine(DashboardChrome.sectionRule(width: width))

        let activeMap = Dictionary(uniqueKeysWithValues: active.map { ($0.projectID, $0) })

        for (idx, row) in visibleRows.enumerated() {
            let isSelected = idx == state.selectedIndex
            guard let content = rowContent(
                row, isSelected: isSelected, activeMap: activeMap, allRuns: allRuns,
                state: state, anomalyByScope: anomalyByScope, nameWidth: nameWidth) else { continue }
            buf.appendLine(boxRow(content, width: width))
        }
        buf.appendLine(boxRow("", width: width))
    }

    /// The styled content of one table row: a group bold (reversed when selected), a project
    /// plain (reversed when selected). `nil` for a project no longer active.
    private static func rowContent(
        _ row: PortfolioRow,
        isSelected: Bool,
        activeMap: [String: ProjectSummary],
        allRuns: [String: [TimestampedRun]],
        state: DashboardState,
        anomalyByScope: [String: String],
        nameWidth: Int
    ) -> String? {
        switch row {
        case .group(let groupID):
            let groupRow = groupRowText(
                groupID: groupID, state: state, activeMap: activeMap, nameWidth: nameWidth)
            let style = isSelected ? ANSICodes.reverse : ANSICodes.bold
            return style + groupRow + ANSICodes.reset

        case .project(let projectID):
            guard let project = activeMap[projectID] else { return nil }
            let projectRow = projectRowText(
                project: project, state: state, allRuns: allRuns,
                anomalyTag: anomalyByScope[projectID] ?? "", nameWidth: nameWidth)
            return isSelected ? ANSICodes.reverse + projectRow + ANSICodes.reset : projectRow
        }
    }

    /// One group's row: disclosure arrow, elided name, member count, aggregate status and pass rate.
    private static func groupRowText(
        groupID: String,
        state: DashboardState,
        activeMap: [String: ProjectSummary],
        nameWidth: Int
    ) -> String {
        let isExpanded = state.expandedGroups.contains(groupID)
        let arrow = isExpanded ? "\u{25BC}" : "\u{25B6}"
        let members = state.groups[groupID] ?? []
        let memberProjects = members.compactMap { activeMap[$0] }
        let memberCount = memberProjects.count
        let groupPassRate: Double
        if memberProjects.isEmpty {
            groupPassRate = 0
        } else {
            groupPassRate = memberProjects.reduce(0.0) { $0 + $1.passRate } / Double(memberCount)
        }
        // A group is green only if every member passes; it earns the
        // full ✓ only when every member is full-confirmed, else ✓*.
        let groupStatus = ProjectSummary.GateStatus.aggregate(memberProjects.map(\.gateStatus))
        let status = groupStatus.symbol.padding(toLength: 2, withPad: " ", startingAt: 0)
        let pct = formatPercent(groupPassRate)
        // Elide only the group name, always preserving the disclosure
        // arrow and the " (N)" member count so long group names stay
        // legible (SwiftExcel -> SwiftExcel, but a long name middle-elides).
        let arrowPrefix = "\(arrow) "
        let countSuffix = " (\(memberCount))"
        let nameBudget = max(nameWidth - arrowPrefix.count - countSuffix.count, 1)
        let elidedGroup = ANSIStringMetrics.elideMiddle(groupID, to: nameBudget)
        let name = "\(arrowPrefix)\(elidedGroup)\(countSuffix)"
            .padding(toLength: nameWidth, withPad: " ", startingAt: 0)
        return "  \(name)  \(status)             \(pct.padding(toLength: 5, withPad: " ", startingAt: 0))"
    }

    /// One project's row: elided name, status, health timeline, pass rate, run count and anomaly tag.
    private static func projectRowText(
        project: ProjectSummary,
        state: DashboardState,
        allRuns: [String: [TimestampedRun]],
        anomalyTag: String,
        nameWidth: Int
    ) -> String {
        let projectID = project.projectID
        let isGroupMember = state.groups.values.contains { $0.contains(projectID) }
        let indent = isGroupMember ? "    " : "  "
        let effectiveNameWidth = isGroupMember ? nameWidth - 2 : nameWidth
        let status = project.gateStatus.symbol.padding(toLength: 2, withPad: " ", startingAt: 0)
        let pct = formatPercent(project.passRate)
        // Middle-elide so both the head and the identity-bearing suffix
        // survive (HarborKit -> Ha…Kit, HarborUI -> Har…UI), keeping
        // sibling modules distinguishable in tight columns.
        let name = ANSIStringMetrics.elideMiddle(project.projectID, to: effectiveNameWidth)
            .padding(toLength: effectiveNameWidth, withPad: " ", startingAt: 0)

        let runs = allRuns[project.projectID] ?? []
        let timeline = renderHealthTimeline(runs: runs)

        return "\(indent)\(name)  \(status)    \(timeline) \(pct.padding(toLength: 5, withPad: " ", startingAt: 0))  \(String(describing: project.runCount).padding(toLength: 4, withPad: " ", startingAt: 0)) \(anomalyTag)"
    }

    /// The five worst checkers across the portfolio.
    private static func appendWorstCheckers(to buf: inout ScreenBuffer, portfolio: PortfolioSummary, width: Int) {
        guard !portfolio.worstCheckers.isEmpty else { return }
        buf.appendLine(DashboardChrome.sectionRule(width: width))
        buf.appendLine(boxRow("  Worst Checkers:", width: width))
        for checker in portfolio.worstCheckers.prefix(5) {
            buf.appendLine(boxRow("    - \(checker)", width: width))
        }
        buf.appendLine(boxRow("", width: width))
    }

    /// Sunset project names, dimmed, three to a line.
    private static func appendSunset(to buf: inout ScreenBuffer, sunset: [ProjectSummary], width: Int) {
        guard !sunset.isEmpty else { return }
        buf.appendLine(DashboardChrome.sectionRule(width: width))
        let dimOn = ANSICodes.dim
        let dimOff = ANSICodes.reset
        buf.appendLine(boxRow("  \(dimOn)Sunset Projects (\(sunset.count)):\(dimOff)", width: width))
        let names = sunset.sorted { $0.projectID < $1.projectID }.map(\.projectID)
        let nameWidth = min(max(width - 10, 16), 30)
        for chunk in stride(from: 0, to: names.count, by: 3) {
            let end = min(chunk + 3, names.count)
            let line = names[chunk..<end].map { String($0.prefix(nameWidth)) }.joined(separator: ", ")
            buf.appendLine(boxRow("    \(dimOn)\(line)\(dimOff)", width: width))
        }
        buf.appendLine(boxRow("", width: width))
    }

    /// Corpus trend, stratification, trajectories, groups, clusters and narrative.
    private static func appendPulseSections(to buf: inout ScreenBuffer, pulse: InstitutionalPulse, width: Int) {
        buf.appendLine(DashboardChrome.sectionRule(width: width))
        let stats = pulse.statistics
        var sections: [[String]] = [PulseSectionRenderer.renderCorpusTrend(stats.corpusSnapshots, width: width)]
        if let tiers = pulse.projectTiers {
            sections.append(PulseSectionRenderer.renderStratification(tiers, width: width))
        }
        if let trajectories = pulse.projectTrajectories {
            sections.append(PulseSectionRenderer.renderTrajectories(trajectories, width: width))
        }
        if let groupSnapshots = pulse.groupSnapshots {
            sections.append(PulseSectionRenderer.renderGroupSummary(groupSnapshots, width: width))
        }
        sections.append(PulseSectionRenderer.renderClusters(pulse.violationClusters, width: width))
        sections.append(PulseSectionRenderer.renderNarrative(pulse.narrative, width: width))
        for line in sections.joined() {
            buf.appendLine(line)
        }
    }

    private static func boxRow(_ content: String, width: Int) -> String {
        DashboardChrome.contentRow(content, width: width)
    }

    private static func renderHealthTimeline(runs: [TimestampedRun]) -> String {
        let sortedRuns = runs.sorted { $0.metadata.timestamp < $1.metadata.timestamp }
        let recentRuns = Array(sortedRuns.suffix(timelineWidth))

        var cells = ""
        let padding = max(0, timelineWidth - recentRuns.count)
        if padding > 0 {
            let bar = String(repeating: "\u{2500}", count: padding)
            cells += colorEnabled ? ANSICodes.dim + bar + ANSICodes.reset : bar
        }
        for run in recentRuns {
            let results = run.metadata.results
            guard !results.isEmpty else {
                cells += colorEnabled ? ANSICodes.dim + "\u{2591}" + ANSICodes.reset : "\u{2591}"
                continue
            }
            let passingCount = results.filter { $0.status.isPassing }.count
            let rate = Double(passingCount) / Double(results.count)
            cells += colorEnabled ? healthColor(rate) + "\u{2588}" + ANSICodes.reset : "\u{2588}"
        }
        return cells
    }

    /// False when the user opted out of color via the NO_COLOR convention (no-color.org).
    private static var colorEnabled: Bool {
        ProcessInfo.processInfo.environment["NO_COLOR"] == nil
    }

    private static func healthColor(_ rate: Double) -> String {
        // An unknown rate is neither healthy nor unhealthy, so it gets neither colour.
        guard let pct = WholePercent.value(of: rate) else { return ANSICodes.dim }
        if pct >= 90 {
            return ANSICodes.fg(.green)
        } else if pct >= 75 {
            return ANSICodes.fg(.yellow)
        } else if pct >= 60 {
            return ANSICodes.fgRGB(255, 165, 0)
        } else {
            return ANSICodes.fg(.red)
        }
    }

    /// Returns active project IDs in the order defined by the current sort key.
    public static func sortedActiveIDs(
        from projects: [ProjectSummary],
        sortKey: SortKey,
        sortAscending: Bool
    ) -> [String] {
        let active = projects.filter { $0.lifecycle == .active }
        let sorted: [ProjectSummary]
        switch sortKey {
        case .name:
            sorted = sortAscending
                ? active.sorted { $0.projectID < $1.projectID }
                : active.sorted { $0.projectID > $1.projectID }
        case .status:
            sorted = sortAscending
                ? active.sorted { lhs, rhs in
                    if lhs.latestPassed != rhs.latestPassed { return !lhs.latestPassed }
                    return lhs.projectID < rhs.projectID
                  }
                : active.sorted { lhs, rhs in
                    if lhs.latestPassed != rhs.latestPassed { return lhs.latestPassed }
                    return lhs.projectID < rhs.projectID
                  }
        case .passRate:
            sorted = sortAscending
                ? active.sorted { $0.passRate < $1.passRate }
                : active.sorted { $0.passRate > $1.passRate }
        case .runs:
            sorted = sortAscending
                ? active.sorted { $0.runCount < $1.runCount }
                : active.sorted { $0.runCount > $1.runCount }
        }
        return sorted.map(\.projectID)
    }

    private static func renderLabelNavigator(state: DashboardState, label: String) -> String {
        guard !state.availableLabels.isEmpty, let idx = state.selectedLabelIndex else {
            return "Pulse \(label):"
        }
        let left = idx > 0
            ? ANSICodes.bold + "\u{25C0}" + ANSICodes.reset
            : ANSICodes.dim + "\u{25C0}" + ANSICodes.reset
        let right = idx < state.availableLabels.count - 1
            ? ANSICodes.bold + "\u{25B6}" + ANSICodes.reset
            : ANSICodes.dim + "\u{25B6}" + ANSICodes.reset
        let position = "\(idx + 1)/\(state.availableLabels.count)"
        return "\(left) Pulse \(label) \(right)  (\(position))"
    }

    private static func buildAnomalyLookup(pulse: InstitutionalPulse?) -> [String: String] {
        guard let pulse else { return [:] }
        let anomalies = pulse.statistics.anomalies
        guard !anomalies.isEmpty else { return [:] }

        let grouped = Dictionary(grouping: anomalies, by: \.scope)
        var result: [String: String] = [:]

        for (scope, items) in grouped {
            let top = items.max { a, b in
                if a.severity != b.severity { return a.severity < b.severity }
                return abs(a.zScore) < abs(b.zScore)
            }
            guard let top else { continue }

            result[scope] = anomalyTag(for: top)
        }

        return result
    }

    /// The compact anomaly cell: good/bad icon, short metric name, |z| and direction.
    private static func anomalyTag(for top: StatisticalAnomaly) -> String {
        let upIsGood = top.metric == "passRate"
        let isUp = top.direction == .positive
        let isGood = upIsGood ? isUp : !isUp
        let arrow = isUp ? "\u{2191}" : "\u{2193}"
        let zStr = abs(top.zScore).formatted(.number.precision(.fractionLength(1)))
        let icon: String
        if isGood {
            icon = ANSICodes.fg(.green) + "\u{2713}" + ANSICodes.reset
        } else {
            let z = abs(top.zScore)
            let color = ZScoreSeverity(magnitude: z).colour
            icon = color + "\u{26A0}" + ANSICodes.reset
        }
        let metricShort: String = switch top.metric {
        case "passRate": "pass"
        case "failureRate": "fail"
        case "overrideRate": "ovrd"
        case "calibrationRate": "cal"
        default: String(top.metric.prefix(4))
        }
        return "\(icon)\(metricShort) z\(zStr)\(arrow)"
    }

    private static func formatPercent(_ value: Double) -> String {
        WholePercent.text(of: value)
    }
}
