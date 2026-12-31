import SwiftSyntax
import SwiftParser

/// Amplifies per-function complexity estimates using call-graph analysis.
///
/// When function A calls function B inside a loop, A's effective complexity
/// is at least loop_depth * B's complexity. This pass re-evaluates estimates
/// after initial per-function analysis.
struct CallGraphAmplifier {

    /// Analyzes source with call-graph amplification applied.
    static func analyze(source: String, moduleName: String, maxDepth: Int = 1, userCosts: [String: String] = [:]) -> [FunctionComplexityRecord] {
        let analyzer = ComplexityAnalyzer()
        var records = analyzer.analyzeSource(source, moduleName: moduleName, userCosts: userCosts)
        let graph = CallGraphBuilder.build(source: source, moduleName: moduleName)
        let edgesByCaller = Dictionary(grouping: graph.edges, by: \.caller)
        let recordEdges = records.map { edges(of: $0, in: edgesByCaller) }

        let costs = buildCosts(for: records, edges: recordEdges, maxDepth: maxDepth)
        let costByName = costsByName(records, costs)

        for i in records.indices {
            let record = records[i]
            let amplifiedCost = costs[i]
            guard orderOf(amplifiedCost) > orderOf(record.estimatedTimeComplexity) else { continue }
            records[i] = FunctionComplexityRecord(
                functionName: record.functionName,
                moduleName: record.moduleName,
                filePath: record.filePath,
                startLine: record.startLine,
                endLine: record.endLine,
                cognitiveComplexity: record.cognitiveComplexity,
                cognitiveBreakdown: record.cognitiveBreakdown,
                estimatedTimeComplexity: amplifiedCost,
                complexityBasis: amplifiedBasis(
                    edges: recordEdges[i], costByName: costByName, originalBasis: record.complexityBasis),
                confidence: record.confidence,
                detectedPatterns: record.detectedPatterns
            )
        }

        return records
    }

    /// The calls `record` itself makes: edges from its name whose call site lies in its body.
    ///
    /// The graph is keyed by name, so `edges(of:)` by name alone gives every overload — every
    /// `visit(_:)` override in a SyntaxVisitor — the calls of all the others.
    private static func edges(of record: FunctionComplexityRecord, in edgesByCaller: [String: [CallEdge]]) -> [CallEdge] {
        (edgesByCaller[record.functionName] ?? []).filter { edge in
            record.startLine <= edge.line && edge.line <= record.endLine
        }
    }

    /// Each record's cost, by name, for looking up callees. A name shared by several records
    /// takes the last one's, as it always has: a call cannot be resolved to an overload here.
    private static func costsByName(_ records: [FunctionComplexityRecord], _ costs: [String]) -> [String: String] {
        var byName: [String: String] = [:]
        for (record, cost) in zip(records, costs) {
            byName[record.functionName] = cost
        }
        return byName
    }

    /// Iteratively computes each record's effective complexity, up to `maxDepth` rounds.
    private static func buildCosts(
        for records: [FunctionComplexityRecord],
        edges: [[CallEdge]],
        maxDepth: Int
    ) -> [String] {
        let baseCosts = records.map(\.estimatedTimeComplexity)
        var effective = baseCosts

        for _ in 0..<maxDepth {
            let byName = costsByName(records, effective)
            var next = effective
            var updated = false

            for i in records.indices {
                let best = costThroughCallees(edges: edges[i], baseCost: baseCosts[i], effectiveCosts: byName)
                if orderOf(best) > orderOf(next[i]) {
                    next[i] = best
                    updated = true
                }
            }

            effective = next
            if !updated { break }
        }

        return effective
    }

    /// The dearer of `baseCost` and what one round of propagation through `edges` gives: a
    /// callee's cost times n when the call scales with its loop (see ``LoopScaling``), as-is
    /// when it does not — including a call inside a loop that hands over one element.
    private static func costThroughCallees(
        edges: [CallEdge],
        baseCost: String,
        effectiveCosts: [String: String]
    ) -> String {
        var best = baseCost

        for edge in edges where edge.scalesWithLoop {
            guard let calleeCost = effectiveCosts[edge.callee] else { continue }
            let amplified = multiplyByN(calleeCost)
            if orderOf(amplified) > orderOf(best) {
                best = amplified
            }
        }

        for edge in edges where !edge.scalesWithLoop {
            guard let calleeCost = effectiveCosts[edge.callee] else { continue }
            if orderOf(calleeCost) > orderOf(best) {
                best = calleeCost
            }
        }
        return best
    }

    private static func multiplyByN(_ calleeCost: String) -> String {
        let order = orderOf(calleeCost)
        return complexityForOrder(order + 2)
    }

    private static func amplifiedBasis(
        edges: [CallEdge],
        costByName: [String: String],
        originalBasis: [ComplexityBasis]
    ) -> [ComplexityBasis] {
        var basis = originalBasis
        for edge in edges where edge.scalesWithLoop {
            if let calleeCost = costByName[edge.callee], orderOf(calleeCost) > 0 {
                basis.append(.callGraphAmplification(callee: edge.callee, calleeCost: calleeCost))
            }
        }
        return basis
    }

    static func orderOf(_ complexity: String) -> Int {
        switch complexity {
        case "O(1)": return 0
        case "O(log n)": return 1
        case "O(n)": return 2
        case "O(n log n)": return 3
        case "O(n²)": return 4
        case "O(n² log n)": return 5
        case "O(n³)": return 6
        default:
            if complexity.contains("n^") { return 7 }
            return 2
        }
    }

    private static func complexityForOrder(_ order: Int) -> String {
        switch order {
        case 0: return "O(1)"
        case 1: return "O(log n)"
        case 2: return "O(n)"
        case 3: return "O(n log n)"
        case 4: return "O(n²)"
        case 5: return "O(n² log n)"
        case 6: return "O(n³)"
        default: return "O(n^\(order - 2))"
        }
    }
}
