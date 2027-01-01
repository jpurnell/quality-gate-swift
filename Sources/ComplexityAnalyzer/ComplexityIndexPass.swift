import Foundation
import QualityGateCore

/// Cross-module cognitive complexity amplification backed by IndexStoreDB (Pass 2).
///
/// When IndexStoreDB is available, this pass resolves function calls that cross
/// module boundaries and computes an amplified cognitive complexity score that
/// accounts for the callee's cognitive cost. Functions whose amplified score
/// exceeds the configured threshold — but whose local score does not — are grouped by
/// the callee that lifts them, and each group gets one `complexity.cross-module-amplification`
/// warning, at the callee.
///
/// ## Pure analysis design
/// The analysis logic is split into pure static functions (``amplify(records:edges:cognitiveThreshold:amplifiedThreshold:moduleThresholds:maxDepth:)``,
/// ``computeAmplifiedComplexity(localComplexity:edges:complexityMap:maxDepth:visited:)``)
/// so that unit tests can exercise them without a live IndexStoreDB session.
///
/// ## Graceful degradation
/// When the index store is unavailable, the pass emits a single `.note`
/// diagnostic and returns — it never fails the quality gate.
public enum ComplexityIndexPass: Sendable {

    // MARK: - Data types

    /// Inputs required to run the cross-module complexity pass.
    public struct Inputs: Sendable {
        /// Pass 1 function complexity records.
        public let records: [FunctionComplexityRecord]
        /// Cross-module call edges resolved from the index.
        public let edges: [CrossModuleCallEdge]
        /// Maximum transitive depth for cross-module resolution.
        public let crossModuleMaxDepth: Int
        /// Base cognitive complexity threshold (Pass 1).
        public let cognitiveThreshold: Int
        /// Amplified cognitive complexity threshold for cross-module warnings.
        public let amplifiedCognitiveThreshold: Int
        /// Per-module threshold overrides.
        public let moduleThresholds: [String: Int]

        /// Creates inputs for the complexity index pass.
        public init(
            records: [FunctionComplexityRecord],
            edges: [CrossModuleCallEdge],
            crossModuleMaxDepth: Int,
            cognitiveThreshold: Int,
            amplifiedCognitiveThreshold: Int,
            moduleThresholds: [String: Int]
        ) {
            self.records = records
            self.edges = edges
            self.crossModuleMaxDepth = crossModuleMaxDepth
            self.cognitiveThreshold = cognitiveThreshold
            self.amplifiedCognitiveThreshold = amplifiedCognitiveThreshold
            self.moduleThresholds = moduleThresholds
        }
    }

    /// Output from the cross-module complexity pass.
    public struct Output: Sendable {
        /// Updated function records with amplified complexity where applicable.
        public let records: [FunctionComplexityRecord]
        /// Diagnostics emitted by the pass.
        public let diagnostics: [Diagnostic]

        /// Creates an output from the complexity index pass.
        public init(records: [FunctionComplexityRecord], diagnostics: [Diagnostic]) {
            self.records = records
            self.diagnostics = diagnostics
        }
    }

    // MARK: - Entry point

    /// Runs cross-module complexity amplification using pre-resolved edges.
    ///
    /// This is the main orchestrator. It takes Pass 1 records and cross-module
    /// edges (resolved by the caller via IndexStoreDB) and produces updated
    /// records with amplified complexity scores and any resulting diagnostics.
    ///
    /// - Parameter inputs: The inputs for the pass.
    /// - Returns: Updated records and diagnostics.
    public static func run(inputs: Inputs) -> Output {
        return amplify(
            records: inputs.records,
            edges: inputs.edges,
            cognitiveThreshold: inputs.cognitiveThreshold,
            amplifiedThreshold: inputs.amplifiedCognitiveThreshold,
            moduleThresholds: inputs.moduleThresholds,
            maxDepth: inputs.crossModuleMaxDepth
        )
    }

    // MARK: - Caller keys

    /// The `callerUSR` an edge carries to name `record` as its caller:
    /// `Module.function@path:startLine`.
    ///
    /// The file and line are what make it one function. `Module.function` alone names every
    /// overload and every `visit(_:)` override in a module at once, and keying edges that way
    /// handed one function's cross-module calls to all of its namesakes.
    public static func callerKey(for record: FunctionComplexityRecord) -> String {
        "\(legacyCallerKey(for: record))@\(record.filePath):\(record.startLine)"
    }

    /// `Module.function` — the key edges carried before ``callerKey(for:)``. Still accepted,
    /// for edges built by hand, but it cannot tell same-named functions apart.
    public static func legacyCallerKey(for record: FunctionComplexityRecord) -> String {
        "\(record.moduleName).\(record.functionName)"
    }

    // MARK: - Pure analysis

    /// Computes amplified cognitive complexity for each function and emits diagnostics.
    ///
    /// For each function record, adds the costliest straight-line cross-module
    /// callee and three times each callee called inside a loop (see
    /// ``computeAmplifiedComplexity(localComplexity:edges:complexityMap:maxDepth:visited:)``). When the amplified score exceeds
    /// `amplifiedThreshold` but the local score does not exceed the base
    /// threshold, the function is lifted by its dominant callee; each such callee gets one
    /// `complexity.cross-module-amplification` warning (see ``liftedWarning(_:records:amplifiedThreshold:)``).
    ///
    /// - Parameters:
    ///   - records: Pass 1 function complexity records.
    ///   - edges: Cross-module call edges.
    ///   - cognitiveThreshold: Local cognitive threshold from configuration.
    ///   - amplifiedThreshold: Cross-module amplified threshold.
    ///   - moduleThresholds: Per-module overrides for the local threshold.
    ///   - maxDepth: Maximum transitive depth for resolution.
    /// - Returns: Updated records and diagnostics.
    public static func amplify(
        records: [FunctionComplexityRecord],
        edges: [CrossModuleCallEdge],
        cognitiveThreshold: Int,
        amplifiedThreshold: Int,
        moduleThresholds: [String: Int],
        maxDepth: Int
    ) -> Output {
        // Build a lookup from callerUSR to edges.
        var edgesByCallerUSR: [String: [CrossModuleCallEdge]] = [:]
        for edge in edges {
            edgesByCallerUSR[edge.callerUSR, default: []].append(edge)
        }

        // Build a complexity lookup for callees by USR.
        var complexityByUSR: [String: Int] = [:]
        for edge in edges {
            complexityByUSR[edge.calleeUSR] = edge.calleeCognitiveComplexity
        }

        var updatedRecords: [FunctionComplexityRecord] = []
        // Callers lifted over the threshold, grouped by the callee that lifts each most, in first-seen order.
        var lifted: [String: LiftedCallers] = [:]
        var calleeOrder: [String] = []

        for record in records {
            let recordEdges = callerEdges(for: record, in: edgesByCallerUSR)

            guard !recordEdges.isEmpty else {
                updatedRecords.append(record)
                continue
            }

            let amplifiedComplexity = computeAmplifiedComplexity(
                localComplexity: record.cognitiveComplexity,
                edges: recordEdges,
                complexityMap: complexityByUSR,
                maxDepth: maxDepth,
                visited: []
            )

            let contributing = contributions(of: recordEdges, complexityMap: complexityByUSR, visited: [])
            var newBasis = record.complexityBasis
            for contribution in contributing {
                newBasis.append(.crossModuleCognitiveAmplification(
                    callee: contribution.edge.calleeName,
                    module: contribution.edge.calleeModule,
                    calleeCost: contribution.cost
                ))
            }

            let updatedRecord = FunctionComplexityRecord(
                functionName: record.functionName,
                moduleName: record.moduleName,
                filePath: record.filePath,
                startLine: record.startLine,
                endLine: record.endLine,
                cognitiveComplexity: record.cognitiveComplexity,
                cognitiveBreakdown: record.cognitiveBreakdown,
                estimatedTimeComplexity: record.estimatedTimeComplexity,
                complexityBasis: newBasis,
                confidence: record.confidence,
                detectedPatterns: record.detectedPatterns,
                amplifiedCognitiveComplexity: amplifiedComplexity,
                crossModuleCallees: recordEdges
            )
            updatedRecords.append(updatedRecord)

            // A caller over the amplified threshold whose own score is within the local one is lifted by its callees.
            let localThreshold = moduleThresholds[record.moduleName] ?? cognitiveThreshold
            let localExceedsThreshold = record.cognitiveComplexity > localThreshold
            let amplifiedExceedsThreshold = amplifiedComplexity > amplifiedThreshold

            if amplifiedExceedsThreshold && !localExceedsThreshold, let dominant = dominantContribution(contributing) {
                let key = dominant.edge.calleeUSR
                if lifted[key] == nil { calleeOrder.append(key) }
                lifted[key, default: LiftedCallers(callee: dominant)].callers.append(
                    LiftedCallers.Caller(
                        record: record, amplified: amplifiedComplexity,
                        others: contributing.filter { $0.edge.calleeUSR != key }))
            }
        }

        let diagnostics = calleeOrder.compactMap { key in
            lifted[key].map { liftedWarning($0, records: records, amplifiedThreshold: amplifiedThreshold) }
        }
        return Output(records: updatedRecords, diagnostics: diagnostics)
    }

    /// The callers one callee lifts over the amplified threshold.
    struct LiftedCallers: Sendable {
        /// A lifted caller, its amplified score, and the callees besides the group's that add to it.
        struct Caller: Sendable {
            let record: FunctionComplexityRecord
            let amplified: Int
            let others: [Contribution]

            /// `name score`, then the other callees in its score, if any.
            var label: String {
                let head = "\(record.functionName) \(amplified)"
                return others.isEmpty ? head : "\(head) (with \(others.map(\.label).joined(separator: ", ")))"
            }
        }

        /// The callee that adds most to each of these callers' scores.
        let callee: Contribution
        /// The callers, in the order the records list them.
        var callers: [Caller] = []
    }

    /// The contribution that adds most to a score; the first, on a tie.
    static func dominantContribution(_ contributions: [Contribution]) -> Contribution? {
        contributions.reduce(nil) { best, next in
            guard let best, best.weightedCost >= next.weightedCost else { return next }
            return best
        }
    }

    /// One warning for a callee, naming every caller it lifts.
    ///
    /// The warning was each caller's, one per caller, and no caller could act on it: across the corpus every firing
    /// traced to the callee (ApplesoftBASIC's `tokenize`, cognitive 37, gave three warnings to three simple
    /// callers), and both fixes were made by splitting the callee. So the warning is put on the callee when the
    /// project defines it, once, and on its first caller when it does not (a callee in a dependency).
    ///
    /// - Parameters:
    ///   - group: The callee and the callers it lifts.
    ///   - records: Every function record, to find the callee's own location.
    ///   - amplifiedThreshold: The threshold the callers exceed.
    /// - Returns: A warning-severity diagnostic.
    static func liftedWarning(
        _ group: LiftedCallers, records: [FunctionComplexityRecord], amplifiedThreshold: Int
    ) -> Diagnostic {
        let edge = group.callee.edge
        let definitions = records.filter { $0.moduleName == edge.calleeModule && $0.functionName == edge.calleeName }
        let anchor = definitions.count == 1 ? definitions.first : group.callers.first?.record
        let count = group.callers.count
        let callers = group.callers.map(\.label).joined(separator: "; ")
        return Diagnostic(
            severity: .warning,
            message: "\(group.callee.label) lifts \(count) caller\(count == 1 ? "" : "s") over the amplified cognitive complexity threshold (\(amplifiedThreshold)): \(callers)",
            filePath: anchor?.filePath,
            lineNumber: anchor?.startLine,
            ruleId: "complexity.cross-module-amplification",
            suggestedFix: "Split \(edge.calleeModule).\(edge.calleeName): it is what these callers have in common, and they need no change. If its complexity is justified, raise `complexity.amplifiedCognitiveThreshold`."
        )
    }

    /// The edges keyed to `record` exactly, else those carrying its legacy module-and-name key.
    private static func callerEdges(
        for record: FunctionComplexityRecord, in edgesByCallerUSR: [String: [CrossModuleCallEdge]]
    ) -> [CrossModuleCallEdge] {
        edgesByCallerUSR[callerKey(for: record)] ?? edgesByCallerUSR[legacyCallerKey(for: record)] ?? []
    }

    /// Computes the amplified cognitive complexity for a single function.
    ///
    /// The function's own complexity, plus its costliest straight-line cross-module callee,
    /// plus three times each callee it calls inside a loop. A reader takes sequential steps
    /// one at a time and must hold the hardest of them, not their total; a call inside a
    /// loop is repeated work defined elsewhere, and each one is its own hidden cost.
    /// The reasoning is in `project/plans/proposals/CrossModuleAmplificationScore.md`.
    ///
    /// - Parameters:
    ///   - localComplexity: The function's own cognitive complexity.
    ///   - edges: Cross-module call edges from this function.
    ///   - complexityMap: USR-keyed lookup of callee complexities.
    ///   - maxDepth: Maximum transitive depth (0 = no cross-module contribution).
    ///   - visited: Set of already-visited USRs to prevent cycles.
    /// - Returns: The amplified cognitive complexity score.
    public static func computeAmplifiedComplexity(
        localComplexity: Int,
        edges: [CrossModuleCallEdge],
        complexityMap: [String: Int],
        maxDepth: Int,
        visited: Set<String>
    ) -> Int {
        guard maxDepth > 0 else { return localComplexity }
        let contributions = contributions(of: edges, complexityMap: complexityMap, visited: visited)
        return contributions.reduce(localComplexity) { $0 + $1.weightedCost }
    }

    /// A callee's share of an amplified score.
    struct Contribution: Sendable {
        /// The call edge, one per distinct callee.
        let edge: CrossModuleCallEdge
        /// The callee's cognitive complexity.
        let cost: Int

        /// Loop multiplier applied to a callee called inside a loop.
        static let loopFactor = 3

        /// What the callee adds: three times its cost inside a loop, its cost otherwise.
        var weightedCost: Int { edge.insideLoop ? cost * Self.loopFactor : cost }

        /// The callee as a warning names it.
        var label: String {
            let name = "\(edge.calleeModule).\(edge.calleeName)"
            return edge.insideLoop
                ? "\(name) in a loop (cognitive: \(cost) × \(Self.loopFactor))"
                : "\(name) (cognitive: \(cost))"
        }
    }

    /// The callees that make a function's amplified score: every distinct loop callee, and
    /// the costliest straight-line one (the first, on a tie). Callees already visited are skipped.
    static func contributions(
        of edges: [CrossModuleCallEdge], complexityMap: [String: Int], visited: Set<String>
    ) -> [Contribution] {
        var loopCallees: [Contribution] = []
        var costliestStep: Contribution?
        for edge in distinctCallees(edges) where !visited.contains(edge.calleeUSR) {
            let contribution = Contribution(
                edge: edge, cost: complexityMap[edge.calleeUSR] ?? edge.calleeCognitiveComplexity)
            if edge.insideLoop {
                loopCallees.append(contribution)
            } else if contribution.cost > (costliestStep?.cost ?? -1) {
                costliestStep = contribution
            }
        }
        return (costliestStep.map { [$0] } ?? []) + loopCallees
    }

    /// One edge per callee, in first-call order: a reader learns a function once, however often the caller
    /// calls it. The kept edge is inside a loop when any call to that callee is.
    ///
    /// Each call site used to add the callee's whole cost again, so a command that rendered its report on two
    /// paths was charged for `render` twice — 16 for a function of 8.
    static func distinctCallees(_ edges: [CrossModuleCallEdge]) -> [CrossModuleCallEdge] {
        var order: [String] = []
        var byCallee: [String: CrossModuleCallEdge] = [:]
        for edge in edges {
            guard let seen = byCallee[edge.calleeUSR] else {
                order.append(edge.calleeUSR)
                byCallee[edge.calleeUSR] = edge
                continue
            }
            if edge.insideLoop && !seen.insideLoop {
                byCallee[edge.calleeUSR] = edge
            }
        }
        return order.compactMap { byCallee[$0] }
    }

    // MARK: - Graceful degradation

    /// Returns a note diagnostic indicating that the complexity index pass was skipped.
    ///
    /// Used when the index store is unavailable, misconfigured, or the
    /// `useIndexStore` configuration option is disabled. This ensures the quality
    /// gate never fails solely because of a missing index.
    ///
    /// - Returns: A `.note` severity diagnostic.
    public static func unavailableNote() -> Diagnostic {
        Diagnostic(
            severity: .note,
            message: "Complexity Pass 2 skipped: index store unavailable. Build the project to enable cross-module complexity analysis.",
            ruleId: "complexity.index-pass.skipped"
        )
    }
}
