import Foundation
import IJSAggregator
import IJSDashboardCore
import CorpusKit
import JudgmentWorkbench
import QualityGateLogging
import SwiftCLIKit
import Synchronization

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Runs `body` inside an autorelease pool where one exists.
///
/// Objective-C's runtime is a Darwin facility; on Linux there is no pool to drain and the
/// call is the identity function. Written as one helper rather than a `#if` at each call
/// site so the loop below reads the same on both platforms.
/// - Parameter body: The work to perform.
@inline(__always)
private func withAutoreleasePoolIfAvailable(_ body: () -> Void) {
    #if canImport(ObjectiveC)
    autoreleasepool(invoking: body)
    #else
    body()
    #endif
}

private let dashboardShouldExit = Atomic<Bool>(false)

/// Interactive TUI event loop for the IJS dashboard.
public enum DashboardApp: Sendable {

    private static let logger = Logger(subsystem: "com.quality-gate", category: "DashboardApp")
    private static let mouseEnableSequence = MouseMode.enable
    private static let mouseDisableSequence = MouseMode.disable

    private static let reloadIntervalSeconds: Double = 30

    /// Launches the full-screen interactive dashboard with keyboard and mouse navigation.
    /// When a `corpusReader` is provided, data reloads every 30 seconds.
    /// - Parameter initialWeek: If set, start on this week label instead of the latest.
    public static func run(
        portfolio: PortfolioSummary,
        projects: [ProjectSummary],
        allRuns: [String: [TimestampedRun]],
        histories: CorpusHistories? = nil,
        corpusReader: CorpusReader? = nil,
        pulse: InstitutionalPulse? = nil,
        manifest: CorpusManifest = CorpusManifest(),
        corpusPath: String? = nil,
        initialWeek: String? = nil
    ) {
        var loop = EventLoop(
            portfolio: portfolio,
            projects: projects,
            allRuns: allRuns,
            histories: histories,
            corpusReader: corpusReader,
            pulse: pulse,
            manifest: manifest,
            corpusPath: corpusPath,
            initialWeek: initialWeek
        )

        // No `setvbuf(stdout, …)`. It configured a stdio buffer this module never writes
        // through — every frame goes out via `write(1, …)` below, and there is not one
        // `print` in the target — so it was dead configuration. It is also unbuildable on
        // Linux, where Glibc declares `stdout` as a mutable global and naming it from a
        // concurrency-checked context is an error.
        dashboardShouldExit.store(false, ordering: .relaxed)

        signal(SIGINT) { _ in
            let restore = CursorControl.show + MouseMode.disable
            let bytes = Array(restore.utf8)
            bytes.withUnsafeBufferPointer { buffer in
                guard let ptr = buffer.baseAddress else { return }
                _ = write(1, ptr, buffer.count)
            }
            dashboardShouldExit.store(true, ordering: .releasing)
        }

        let screen = AlternateScreen()
        writeToStdout(CursorControl.hide)
        writeToStdout(mouseEnableSequence)

        let terminal = RawTerminal()
        let reader = KeyReader(terminal: terminal)

        while !dashboardShouldExit.load(ordering: .acquiring) && !loop.state.shouldQuit && !loop.eofReached {
            // `autoreleasepool` needs the Objective-C runtime, which Linux has no version
            // of. The pool matters on Darwin: this loop redraws a frame per iteration and
            // the framework objects behind `TerminalSize.current()` accumulate without it.
            // Where there is no such runtime there is nothing to drain, so the body runs
            // directly rather than through a shim that would only pretend to.
            withAutoreleasePoolIfAvailable {
                loop.iterate(keyReader: reader)
            }
        }

        writeToStdout(mouseDisableSequence)
        writeToStdout(CursorControl.show)
        _ = screen
    }

    /// The mutable state of one dashboard session, and the steps of a single pass of its
    /// event loop. Each pass sizes the terminal, redraws if needed, reads one key, then
    /// applies whatever the state machine queued (inbox, reviews, acknowledge, calibrate,
    /// tier override, week change, periodic reload) — in that order.
    private struct EventLoop {
        var portfolio: PortfolioSummary
        var projects: [ProjectSummary]
        // When the caller loaded through `CorpusHistories`, the runs carry no diagnostics and
        // the findings for each project's present state are held beside them; a reload then
        // re-reads only the projects that changed. `allRuns` alone is the older calling
        // convention — full runs, replaced wholesale — and still works.
        var histories: CorpusHistories
        var allRuns: [String: [TimestampedRun]]
        var pulse: InstitutionalPulse?
        var manifest: CorpusManifest
        var state: DashboardState
        var lastReloadTime = Date.now
        let corpusReader: CorpusReader?
        let corpusPath: String?

        var lastContent = ""
        var lastWidth = 0
        var lastHeight = 0
        var needsRedraw = true
        var eofReached = false

        init(
            portfolio: PortfolioSummary,
            projects: [ProjectSummary],
            allRuns: [String: [TimestampedRun]],
            histories: CorpusHistories?,
            corpusReader: CorpusReader?,
            pulse: InstitutionalPulse?,
            manifest: CorpusManifest,
            corpusPath: String?,
            initialWeek: String?
        ) {
            let sortedProjects = projects.sorted { $0.projectID < $1.projectID }
            self.portfolio = portfolio
            self.projects = sortedProjects
            self.histories = histories ?? CorpusHistories()
            self.allRuns = histories?.runs ?? allRuns
            self.pulse = pulse
            self.manifest = manifest
            self.corpusReader = corpusReader
            self.corpusPath = corpusPath
            let activeIDs = sortedProjects.filter { $0.lifecycle == .active }.map(\.projectID)
            var state = DashboardState(projectIDs: activeIDs)
            state.updateGroups(manifest.groups)
            if let corpusReader {
                let labels = corpusReader.listAvailableLabels()
                state.setAvailableLabels(labels, selecting: initialWeek)
                if let initialWeek, let loaded = corpusReader.loadPulse(label: initialWeek) {
                    self.pulse = loaded
                }
            }
            self.state = state
        }

        /// One pass of the event loop.
        mutating func iterate(keyReader: KeyReader) {
            let size = TerminalSize.current()
            let cols = max(size.columns, 20)
            let rows = size.rows

            if cols != lastWidth || rows != lastHeight {
                lastContent = ""
                lastWidth = cols
                lastHeight = rows
                needsRedraw = true
            }

            state.terminalHeight = rows
            // The compact pulse line adds a chrome row above the table; keep
            // click/scroll hit-testing aligned with what actually renders.
            state.hasPulseHeader = pulse != nil

            if needsRedraw {
                draw(rows: rows, cols: cols)
            }

            if stdinReady(timeoutMs: 500) {
                guard let key = keyReader.readKey() else {
                    eofReached = true
                    return
                }
                handleKey(key)
            }

            refreshInbox()
            refreshReviews()
            consumePendingRequests()
            applyPendingTierOverride()
            reloadPulseIfLabelChanged()
            reloadIfDue()
        }

        /// The frame for the current view, before scrolling and truncation.
        private func renderFrame(cols: Int) -> String {
            switch state.currentView {
            case .portfolio:
                return PortfolioTUIView.render(
                    portfolio: portfolio,
                    projects: projects,
                    allRuns: allRuns,
                    state: state,
                    width: cols,
                    pulse: pulse
                )
            case .groupDetail:
                guard let groupID = state.selectedGroupID else { return "" }
                let memberIDs = manifest.groups[groupID] ?? []
                let memberProjects = projects.filter { memberIDs.contains($0.projectID) }
                let snapshots = pulse?.groupSnapshots?[groupID]
                return GroupDetailTUIView.render(
                    groupID: groupID,
                    memberProjects: memberProjects,
                    groupSnapshots: snapshots,
                    pulse: pulse,
                    state: state,
                    width: cols,
                    manifest: manifest
                )
            case .reviews:
                return ReviewsTUIView.render(state: state, width: cols)
            case .projectDetail:
                guard let projectID = state.detailProjectID ?? state.selectedProjectID,
                      let project = projects.first(where: { $0.projectID == projectID }) else {
                    return ""
                }
                let runs = allRuns[projectID] ?? []
                let trends = TrendComputer.dailyPassRate(from: runs)
                return ProjectDetailTUIView.render(
                    project: project,
                    trends: trends,
                    runs: runs,
                    state: state,
                    width: cols,
                    pulse: pulse,
                    manifest: manifest
                )
            }
        }

        /// Renders the current view, clips it to the visible window and writes it if it
        /// differs from the last frame written.
        private mutating func draw(rows: Int, cols: Int) {
            let frame = renderFrame(cols: cols)
            var allLines = frame.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
            while allLines.last?.isEmpty == true { allLines.removeLast() }

            state.clampScroll(contentLines: allLines.count)

            var output = ANSICodes.clearScreen
            let visibleCount = min(rows, allLines.count - state.scrollOffset)
            for i in 0..<visibleCount {
                let line = allLines[state.scrollOffset + i]
                let truncated = ANSIStringMetrics.truncateVisible(line, to: cols)
                output += "\u{001B}[\(i + 1);1H" + truncated
            }

            let maxScroll = allLines.count - rows
            if maxScroll > 0 {
                let pct = Int((Double(state.scrollOffset) / Double(maxScroll) * 100).rounded())
                let indicator = ANSICodes.dim + "[\(pct)%]" + ANSICodes.reset
                let indicatorCol = max(1, cols - 5)
                output += "\u{001B}[\(rows);\(indicatorCol)H" + indicator
            }

            if output != lastContent {
                writeToStdout(output)
                lastContent = output
            }

            needsRedraw = false
        }

        /// Feeds one key to the state machine, re-sorting the project list if the sort changed.
        private mutating func handleKey(_ key: Key) {
            guard let input = mapKey(key, textEntryActive: state.isTextEntryActive) else { return }
            let previousSortKey = state.sortKey
            let previousSortAsc = state.sortAscending
            state.handleInput(input)
            needsRedraw = true

            guard state.sortKey != previousSortKey || state.sortAscending != previousSortAsc else { return }
            let ids = PortfolioTUIView.sortedActiveIDs(
                from: projects,
                sortKey: state.sortKey,
                sortAscending: state.sortAscending
            )
            state.updateProjectIDs(ids)
        }

        /// The findings inbox tracks the detail subject's composite state
        /// — each checker's latest standard-mode run (Phase 3a §7).
        /// Rebuilt when the subject or its runs change.
        private mutating func refreshInbox() {
            guard state.currentView == .projectDetail,
                  let projectID = state.detailProjectID ?? state.selectedProjectID else { return }
            let results = histories.latestResults[projectID]
                ?? TimestampedRun.latestStandardResults(of: allRuns[projectID] ?? [])
            let rows = FindingsInbox.items(fromResults: results).map { item in
                InboxRow(
                    ruleId: item.ruleId ?? "(no rule id)",
                    message: item.message,
                    filePath: item.filePath,
                    lineNumber: item.lineNumber,
                    acknowledgeable: item.isAcknowledgeable)
            }
            if rows != state.inboxRows {
                state.setInboxRows(rows)
                needsRedraw = true
            }
        }

        /// The Reviews view mirrors the shared review store on every
        /// pass (cheap read; corpusd will serve this later).
        private mutating func refreshReviews() {
            guard state.currentView == .reviews, let corpusPath else { return }
            let rows = ReviewStore.pending(corpusPath: corpusPath)
            if rows != state.reviewRows {
                state.setReviewRows(rows)
                needsRedraw = true
            }
        }

        /// Applies the review action, acknowledge and calibration the state machine queued.
        private mutating func consumePendingRequests() {
            // Approve/reject from the Reviews view — the queue enforces
            // the distinct-second-identity rule; we surface its verdict.
            if let action = state.pendingReviewAction {
                consumeReviewAction(action, corpusPath: corpusPath, state: &state)
                state.clearPendingReviewAction()
                needsRedraw = true
            }

            // Acknowledge-in-place: write the marker at the flagged
            // location. Governed rules (review policy) hold for a second
            // identity instead of writing immediately.
            if let request = state.pendingAcknowledge {
                consumeAcknowledge(
                    request, allRuns: allRuns, reader: corpusReader,
                    corpusPath: corpusPath, state: &state)
                state.clearPendingAcknowledge()
                needsRedraw = true
            }

            // Calibrate wizard completion → a JudgmentCalibration in the
            // corpus, via the same transport every other writer uses.
            if let request = state.pendingCalibration {
                consumeCalibration(request, corpusPath: corpusPath, state: &state)
                state.clearPendingCalibration()
                needsRedraw = true
            }
        }

        /// Records a queued tier override in the manifest and saves it to the corpus.
        private mutating func applyPendingTierOverride() {
            guard let override = state.pendingTierOverride else { return }
            let existing = manifest.projects[override.projectID]
            manifest.projects[override.projectID] = CorpusManifestEntry(
                lifecycle: existing?.lifecycle ?? .active,
                reason: existing?.reason,
                changedAt: existing?.changedAt ?? Date(),
                tierOverride: override.tier
            )
            if let corpusPath {
                let manifestURL = URL(fileURLWithPath: "\(corpusPath)/manifest.yml") // SAFETY: writes to configured corpus path
                do {
                    try manifest.save(to: manifestURL)
                } catch {
                    logger.warning("Failed to save manifest to \(manifestURL.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
                }
            }
            state.clearPendingTierOverride()
            needsRedraw = true
        }

        /// Loads the pulse for a newly selected week label.
        private mutating func reloadPulseIfLabelChanged() {
            guard state.labelChanged, let corpusReader,
                  let selectedLabel = state.selectedLabel else { return }
            pulse = corpusReader.loadPulse(label: selectedLabel)
            state.clearLabelChanged()
            lastContent = ""
            needsRedraw = true
        }

        /// Re-reads the corpus once `reloadIntervalSeconds` have passed since the last read.
        private mutating func reloadIfDue() {
            guard let corpusReader,
                  Date.now.timeIntervalSince(lastReloadTime) >= reloadIntervalSeconds else { return }
            reloadData(
                reader: corpusReader,
                portfolio: &portfolio,
                projects: &projects,
                allRuns: &allRuns,
                histories: &histories,
                state: &state,
                pulse: &pulse,
                manifest: &manifest
            )
            lastReloadTime = Date.now
            lastContent = ""
            needsRedraw = true
        }
    }

    /// Applies a confirmed acknowledge: writes the marker at the flagged
    /// location via the workbench core — unless the rule is governed by the
    /// review policy, in which case the judgment holds for a distinct second
    /// identity first (Phase 3b §3). Witnesses on escape hatches.
    private static func consumeAcknowledge(
        _ request: AcknowledgeRequest,
        allRuns: [String: [TimestampedRun]],
        reader: CorpusReader?,
        corpusPath: String?,
        state: inout DashboardState
    ) {
        guard case .success(let latestRun) = latestRunForAcknowledge(
            request, allRuns: allRuns, reader: reader, state: &state) else { return }
        guard let latest = latestRun else {
            state.statusMessage = "No runs for \(request.projectID) — nothing to acknowledge."
            return
        }
        let items = FindingsInbox.items(from: latest.metadata)
        guard request.itemIndex < items.count else {
            state.statusMessage = "Inbox changed underneath the selection — re-select."
            return
        }
        let item = items[request.itemIndex]

        let decision = GovernedAcknowledge.decide(
            policy: corpusPath.flatMap { ReviewStore.policy(corpusPath: $0) },
            reviews: corpusPath.map { ReviewStore.all(corpusPath: $0) } ?? [],
            ruleId: item.ruleId ?? "",
            reason: request.reason)
        apply(decision, to: item, request: request, corpusPath: corpusPath, state: &state)
    }

    /// The run an acknowledgement is resolved against, or `.failure` once the status message
    /// has been set because the corpus could not be read.
    ///
    /// The held runs carry no diagnostics, and an acknowledgement is about one finding in
    /// the latest run — so that run is read whole, now, from the corpus. Without a reader
    /// the held runs are the caller's full ones and the newest of them is used.
    private static func latestRunForAcknowledge(
        _ request: AcknowledgeRequest,
        allRuns: [String: [TimestampedRun]],
        reader: CorpusReader?,
        state: inout DashboardState
    ) -> Result<TimestampedRun?, any Error> {
        guard let reader else {
            return .success(allRuns[request.projectID]?
                .max(by: { $0.metadata.timestamp < $1.metadata.timestamp }))
        }
        do {
            return .success(try reader.loadLatestRun(for: request.projectID))
        } catch {
            logger.warning("Failed to read the latest run of \(request.projectID, privacy: .public) for an acknowledgement: \(error.localizedDescription, privacy: .public)")
            state.statusMessage = "Could not read the latest run of \(request.projectID) — nothing acknowledged."
            return .failure(error)
        }
    }

    /// Carries out the governed-acknowledge decision for one inbox item.
    private static func apply(
        _ decision: GovernedAcknowledge.Action,
        to item: InboxItem,
        request: AcknowledgeRequest,
        corpusPath: String?,
        state: inout DashboardState
    ) {
        switch decision {
        case .writeMarker:
            do {
                try FindingsInbox.acknowledge(item: item, reason: request.reason)
                let file = (item.filePath as NSString).lastPathComponent
                state.statusMessage = "Marker written at \(file):\(item.lineNumber) — the next gate run records it."
            } catch {
                logger.warning("Acknowledge failed for \(item.ruleId ?? "?", privacy: .public): \(error.localizedDescription, privacy: .public)")
                state.statusMessage = "Acknowledge failed: \(error.localizedDescription)"
            }
        case .submitForReview:
            guard let corpusPath, let ruleId = item.ruleId else {
                state.statusMessage = "Governed rule but no corpus configured — cannot hold for review."
                return
            }
            let owner = ProcessInfo.processInfo.environment["USER"] ?? "unknown"
            state.statusMessage = ReviewStore.submitFromEventLoop(
                corpusPath: corpusPath, ruleId: ruleId,
                justification: request.reason, by: owner)
        case .awaitingSecondIdentity:
            state.statusMessage = "Held — awaiting a second identity in the Reviews view (v)."
        case .rejected(let by, let reason):
            state.statusMessage = "Rejected by \(by): \(reason). The finding stands."
        }
    }

    /// Applies an approve/reject from the Reviews view through the queue,
    /// which enforces the distinct-second-identity rule.
    private static func consumeReviewAction(
        _ action: ReviewActionRequest,
        corpusPath: String?,
        state: inout DashboardState
    ) {
        guard let corpusPath else {
            state.statusMessage = "No corpus configured — reviews unavailable."
            return
        }
        let reviewer = ProcessInfo.processInfo.environment["USER"] ?? "unknown"
        state.statusMessage = ReviewStore.applyFromEventLoop(
            action, corpusPath: corpusPath, reviewer: reviewer)
        state.setReviewRows(ReviewStore.pending(corpusPath: corpusPath))
    }

    /// Writes the calibrate wizard's result to the corpus as a
    /// JudgmentCalibration — the MCP tool's exact artifact, human-reached.
    private static func consumeCalibration(
        _ request: CalibrationRequest,
        corpusPath: String?,
        state: inout DashboardState
    ) {
        guard let corpusPath else {
            state.statusMessage = "No corpus configured — calibration not recorded."
            return
        }
        let fields = request.fields
        guard let ruleId = fields[.ruleId], let rationale = fields[.rationale],
              let proximate = fields[.proximateCause], let root = fields[.rootCause],
              let stepText = fields[.failedStep], let dissent = fields[.dissent] else {
            state.statusMessage = "Calibration incomplete — discarded."
            return
        }
        guard let failedStep = FiveStepStage(rawValue: stepText.lowercased()) else {
            state.statusMessage = "Unknown 5-step stage '\(stepText)' — use goals/problems/diagnosis/design/doing."
            return
        }
        let tierRaw = Int(fields[.riskTier] ?? "") ?? 2
        let riskTier = RiskTier(rawValue: tierRaw) ?? .operational
        let owner = ProcessInfo.processInfo.environment["USER"] ?? "unknown"
        let calibration = JudgmentCalibration(
            date: Date(),
            decisionOwner: owner,
            practitioner: owner,
            riskTier: riskTier,
            rootCauseAnalysis: RootCauseAnalysis(
                proximateCause: proximate,
                chainOfInquiry: [rationale],
                rootCause: root,
                failedStep: failedStep,
                isRecurringPattern: false
            ),
            redTeamDissent: dissent,
            proposedPolicyUpdate: nil,
            pulseContribution: "Override of \(ruleId) at tier \(tierRaw): \(rationale)"
        )
        let metadata = CheckResultMetadata(
            projectID: request.projectID,
            timestamp: calibration.date,
            environment: .local,
            decisionOwner: owner,
            results: [],
            overrides: [],
            riskTier: riskTier,
            ethicalFlags: [],
            consistencyScore: nil
        )
        let corpus = CorpusPath(basePath: corpusPath, projectID: request.projectID)
        let writer = DirectCorpusTransport()
        let semaphore = DispatchSemaphore(value: 0)
        let outcome = Mutex<String?>(nil)
        Task {
            do {
                try await writer.write(metadata: metadata, calibrations: [calibration], to: corpus)
                outcome.withLock { $0 = "Calibration recorded for \(ruleId) (tier \(tierRaw))." }
            } catch {
                logger.warning("Calibration write failed: \(error.localizedDescription, privacy: .public)")
                outcome.withLock { $0 = "Calibration write failed: \(error.localizedDescription)" }
            }
            semaphore.signal()
        }
        // The write reaches git through the corpus transport, and that path reads a subprocess
        // pipe without a deadline of its own. Waiting here with no bound therefore freezes the
        // whole TUI on a hang two layers down, with no message and no way out. The deadline does
        // not repair the read — it stops this thread being the second casualty.
        if semaphore.wait(timeout: .now() + Self.corpusWriteDeadline) == .timedOut {
            logger.warning("Calibration write exceeded \(Self.corpusWriteDeadline, privacy: .public)s; the task continues in the background.")
            state.statusMessage = "Calibration write is taking longer than \(Int(Self.corpusWriteDeadline))s — still running in the background."
            return
        }
        state.statusMessage = outcome.withLock { $0 }
    }

    /// How long the synchronous event loop will wait on an async corpus write before telling the
    /// user it is still running.
    ///
    /// Generous rather than tight: a first write to a cold corpus does real git work, and a
    /// deadline that fires during normal operation trains people to ignore it.
    private static let corpusWriteDeadline: TimeInterval = 30

    private static func stdinReady(timeoutMs: Int32) -> Bool {
        #if canImport(Darwin) || canImport(Glibc)
        var pfd = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
        return poll(&pfd, 1, timeoutMs) > 0 && (pfd.revents & Int16(POLLIN)) != 0
        #else
        return true
        #endif
    }

    private static func reloadData(
        reader: CorpusReader,
        portfolio: inout PortfolioSummary,
        projects: inout [ProjectSummary],
        allRuns: inout [String: [TimestampedRun]],
        histories: inout CorpusHistories,
        state: inout DashboardState,
        pulse: inout InstitutionalPulse?,
        manifest: inout CorpusManifest
    ) {
        // Only the projects whose history changed are re-read; the rest are kept. This used to
        // be `loadAll()` — the whole corpus, findings included, every thirty seconds.
        do {
            try histories.refresh(from: reader)
        } catch {
            logger.warning("Failed to reload corpus data: \(error.localizedDescription, privacy: .public)")
            return
        }
        let freshRuns = histories.runs
        allRuns = freshRuns
        do {
            manifest = try reader.loadManifest()
        } catch {
            logger.warning("Failed to reload manifest: \(error.localizedDescription, privacy: .public)")
            manifest = CorpusManifest()
        }
        var orientationCards: [String: ModuleOrientationCard] = [:]
        do {
            orientationCards = PortfolioOrientation.cards(
                from: try reader.loadAllOrientationReports(),
                knownProjects: Set(freshRuns.keys)
            )
        } catch {
            logger.warning("Failed to load orientation reports: \(error.localizedDescription, privacy: .public)")
        }
        let freshProjects = freshRuns.map { (projectID, runs) in
            let lifecycle = manifest.lifecycle(for: projectID)
            return ProjectSummary.compute(
                projectID: projectID,
                from: runs,
                lifecycle: lifecycle,
                orientation: orientationCards[projectID]
            )
        }.sorted { $0.projectID < $1.projectID }
        projects = freshProjects
        portfolio = PortfolioSummary.compute(from: freshProjects)
        let sortedIDs = PortfolioTUIView.sortedActiveIDs(
            from: freshProjects,
            sortKey: state.sortKey,
            sortAscending: state.sortAscending
        )
        state.updateProjectIDs(sortedIDs)
        state.updateGroups(manifest.groups)

        let currentLabel = state.selectedLabel
        let labels = reader.listAvailableLabels()
        state.setAvailableLabels(labels, selecting: currentLabel)

        if let selectedLabel = state.selectedLabel {
            pulse = reader.loadPulse(label: selectedLabel)
        } else {
            pulse = reader.loadLatestPulse()
        }
    }

    private static func writeToStdout(_ string: String) {
        let bytes = Array(string.utf8)
        bytes.withUnsafeBufferPointer { buffer in
            guard let ptr = buffer.baseAddress else { return }
            _ = write(1, ptr, buffer.count)
        }
    }

    private static func mapKey(_ key: Key, textEntryActive: Bool) -> DashboardInput? {
        // A text-entry session (acknowledge reason, calibrate wizard) takes
        // every printable key as content — "q" must type, not quit.
        if textEntryActive {
            switch key {
            case .character(let ch):
                return .character(ch)
            case .backspace:
                return .backspace
            case .enter:
                return .enter
            case .escape:
                return .escape
            default:
                return nil
            }
        }
        switch key {
        case .arrowUp:
            return .arrowUp
        case .arrowDown:
            return .arrowDown
        case .arrowLeft:
            return .arrowLeft
        case .arrowRight:
            return .arrowRight
        case .enter:
            return .enter
        case .escape:
            return .escape
        case .pageUp:
            return .pageUp
        case .pageDown:
            return .pageDown
        case .character("q"), .character("Q"):
            return .quit
        case .character("s"):
            return .cycleSort
        case .character("S"):
            return .reverseSort
        case .character("c"), .character("C"):
            return .calibrate
        case .character("v"), .character("V"):
            return .reviews
        case .character("a"), .character("A"):
            return .approve
        case .character("x"), .character("X"):
            return .reject
        case .character("r"), .character("R"):
            return .reverseSort
        case .mouse(let event):
            return mapMouse(event)
        default:
            return nil
        }
    }

    private static func mapMouse(_ event: MouseEvent) -> DashboardInput? {
        switch event.button {
        case .scrollUp:
            return .scrollUp
        case .scrollDown:
            return .scrollDown
        case .left:
            return .click(row: event.row, column: event.column)
        default:
            return nil
        }
    }
}
