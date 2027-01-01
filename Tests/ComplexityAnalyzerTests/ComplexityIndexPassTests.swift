import Foundation
import Testing
@testable import ComplexityAnalyzer
@testable import QualityGateCore

@Suite("ComplexityAnalyzer: Index-backed Pass 2 cross-module amplification")
struct ComplexityIndexPassTests {

    // MARK: - Helpers

    /// Creates a minimal FunctionComplexityRecord for testing.
    private func makeRecord(
        functionName: String = "doWork",
        moduleName: String = "ModuleA",
        filePath: String = "Sources/ModuleA/Worker.swift",
        startLine: Int = 1,
        cognitiveComplexity: Int = 10
    ) -> FunctionComplexityRecord {
        FunctionComplexityRecord(
            functionName: functionName,
            moduleName: moduleName,
            filePath: filePath,
            startLine: startLine,
            endLine: startLine + 10,
            cognitiveComplexity: cognitiveComplexity,
            cognitiveBreakdown: []
        )
    }

    /// Creates a CrossModuleCallEdge for testing.
    private func makeEdge(
        callerUSR: String = "ModuleA.doWork",
        calleeUSR: String = "s:7ModuleB9heavyFuncyyF",
        calleeName: String = "heavyFunc",
        calleeModule: String = "ModuleB",
        calleeCognitiveComplexity: Int = 20,
        insideLoop: Bool = false,
        line: Int = 5
    ) -> CrossModuleCallEdge {
        CrossModuleCallEdge(
            callerUSR: callerUSR,
            calleeUSR: calleeUSR,
            calleeName: calleeName,
            calleeModule: calleeModule,
            calleeCognitiveComplexity: calleeCognitiveComplexity,
            insideLoop: insideLoop,
            line: line
        )
    }

    // MARK: - Cross-module amplification adds callee cognitive complexity

    @Test("Amplification adds callee cognitive complexity to caller")
    func amplificationAddsCalleeComplexity() {
        let record = makeRecord(cognitiveComplexity: 10)
        let edge = makeEdge(calleeCognitiveComplexity: 20)

        let output = ComplexityIndexPass.amplify(
            records: [record],
            edges: [edge],
            cognitiveThreshold: 15,
            amplifiedThreshold: 25,
            moduleThresholds: [:],
            maxDepth: 1
        )

        #expect(output.records.count == 1)
        let amplified = output.records[0].amplifiedCognitiveComplexity
        #expect(amplified == 30) // 10 (local) + 20 (callee)
    }

    // MARK: - Amplification inside loop multiplies complexity

    @Test("Amplification inside loop triples callee cost")
    func amplificationInsideLoopMultiplies() {
        let record = makeRecord(cognitiveComplexity: 5)
        let edge = makeEdge(calleeCognitiveComplexity: 10, insideLoop: true)

        let output = ComplexityIndexPass.amplify(
            records: [record],
            edges: [edge],
            cognitiveThreshold: 15,
            amplifiedThreshold: 25,
            moduleThresholds: [:],
            maxDepth: 1
        )

        #expect(output.records.count == 1)
        let amplified = output.records[0].amplifiedCognitiveComplexity
        #expect(amplified == 35) // 5 (local) + 10 * 3 (loop amplification)
    }

    // MARK: - Emits diagnostic when amplified exceeds threshold but local does not

    @Test("Emits warning when amplified exceeds threshold but local does not")
    func emitsDiagnosticWhenAmplifiedExceedsThreshold() {
        let record = makeRecord(cognitiveComplexity: 10)
        let edge = makeEdge(calleeCognitiveComplexity: 25)

        let output = ComplexityIndexPass.amplify(
            records: [record],
            edges: [edge],
            cognitiveThreshold: 15,
            amplifiedThreshold: 30,
            moduleThresholds: [:],
            maxDepth: 1
        )

        #expect(output.diagnostics.count == 1)
        let diag = output.diagnostics[0]
        #expect(diag.severity == .warning)
        #expect(diag.ruleId == "complexity.cross-module-amplification")
        #expect(diag.message.contains("doWork 35"))
        #expect(diag.message.contains("ModuleB.heavyFunc"))
    }

    // MARK: - One warning per callee, at the callee

    /// In ApplesoftBASIC three simple callers of `tokenize` (cognitive 37) each got this warning, and none of them
    /// could fix it: the cost was `tokenize`'s. Across the corpus every firing traced to the callee, and both fixes
    /// were made there. So the warning is the callee's, once, naming the callers it lifts.
    @Test("Callers lifted by one callee get one warning, at the callee, naming every caller and its score")
    func oneWarningPerCalleeAtTheCallee() throws {
        let callee = makeRecord(
            functionName: "tokenize", moduleName: "Lib", filePath: "Sources/Lib/Lexer.swift", startLine: 26,
            cognitiveComplexity: 37)
        let callers = [("runFile", 4), ("runProgram", 3), ("executeDirect", 2)].enumerated().map { index, pair in
            makeRecord(
                functionName: pair.0, moduleName: "CLI", filePath: "Sources/CLI/Main.swift",
                startLine: 10 * (index + 1), cognitiveComplexity: pair.1)
        }
        let edges = callers.map {
            makeEdge(callerUSR: "CLI.\($0.functionName)", calleeUSR: "s:3Lib8tokenize", calleeName: "tokenize",
                     calleeModule: "Lib", calleeCognitiveComplexity: 37)
        }

        let output = ComplexityIndexPass.amplify(
            records: [callee] + callers, edges: edges, cognitiveThreshold: 15, amplifiedThreshold: 30,
            moduleThresholds: [:], maxDepth: 1)

        #expect(output.diagnostics.count == 1)
        let diag = try #require(output.diagnostics.first)
        #expect(diag.severity == .warning)
        #expect(diag.ruleId == "complexity.cross-module-amplification")
        #expect(diag.filePath == "Sources/Lib/Lexer.swift")
        #expect(diag.lineNumber == 26)
        #expect(diag.message.contains("Lib.tokenize"))
        #expect(diag.message.contains("runFile 41"))
        #expect(diag.message.contains("runProgram 40"))
        #expect(diag.message.contains("executeDirect 39"))
        #expect(output.records.first { $0.functionName == "runFile" }?.amplifiedCognitiveComplexity == 41,
                "each caller's record still carries its own amplified score")
    }

    @Test("Callers lifted by different callees get a warning per callee")
    func aWarningPerDistinctCallee() {
        let a = makeRecord(functionName: "a", startLine: 1, cognitiveComplexity: 10)
        let b = makeRecord(functionName: "b", startLine: 20, cognitiveComplexity: 10)
        let edges = [
            makeEdge(callerUSR: "ModuleA.a", calleeUSR: "s:x", calleeName: "parse", calleeCognitiveComplexity: 25),
            makeEdge(callerUSR: "ModuleA.b", calleeUSR: "s:y", calleeName: "render", calleeCognitiveComplexity: 25),
        ]
        let output = ComplexityIndexPass.amplify(
            records: [a, b], edges: edges, cognitiveThreshold: 15, amplifiedThreshold: 30,
            moduleThresholds: [:], maxDepth: 1)

        #expect(output.diagnostics.count == 2)
        #expect(output.diagnostics.contains { $0.message.contains("ModuleB.parse") && $0.message.contains("a 35") })
        #expect(output.diagnostics.contains { $0.message.contains("ModuleB.render") && $0.message.contains("b 35") })
    }

    /// A callee in a dependency has no record here, so there is nowhere in the project to put its warning but a
    /// caller. It is still one warning for the callee, at the first caller.
    @Test("A callee outside the project is reported once, at its first caller")
    func calleeOutsideTheProjectAtFirstCaller() throws {
        let first = makeRecord(functionName: "first", filePath: "Sources/ModuleA/A.swift", startLine: 7, cognitiveComplexity: 10)
        let second = makeRecord(functionName: "second", filePath: "Sources/ModuleA/B.swift", startLine: 9, cognitiveComplexity: 10)
        let edges = [makeEdge(callerUSR: "ModuleA.first"), makeEdge(callerUSR: "ModuleA.second")].map {
            makeEdge(callerUSR: $0.callerUSR, calleeCognitiveComplexity: 25)
        }
        let output = ComplexityIndexPass.amplify(
            records: [first, second], edges: edges, cognitiveThreshold: 15, amplifiedThreshold: 30,
            moduleThresholds: [:], maxDepth: 1)

        #expect(output.diagnostics.count == 1)
        let diag = try #require(output.diagnostics.first)
        #expect(diag.filePath == "Sources/ModuleA/A.swift")
        #expect(diag.lineNumber == 7)
        #expect(diag.message.contains("first 35"))
        #expect(diag.message.contains("second 35"))
    }

    // MARK: - No diagnostic when local already exceeds threshold

    @Test("No diagnostic when local complexity already exceeds threshold")
    func noDiagnosticWhenLocalExceedsThreshold() {
        let record = makeRecord(cognitiveComplexity: 20)
        let edge = makeEdge(calleeCognitiveComplexity: 25)

        let output = ComplexityIndexPass.amplify(
            records: [record],
            edges: [edge],
            cognitiveThreshold: 15,
            amplifiedThreshold: 30,
            moduleThresholds: [:],
            maxDepth: 1
        )

        // Local (20) > threshold (15), so no cross-module warning emitted.
        #expect(output.diagnostics.isEmpty)
    }

    // MARK: - No diagnostic when below threshold

    @Test("No diagnostic when amplified is below threshold")
    func noDiagnosticWhenBelowThreshold() {
        let record = makeRecord(cognitiveComplexity: 5)
        let edge = makeEdge(calleeCognitiveComplexity: 3)

        let output = ComplexityIndexPass.amplify(
            records: [record],
            edges: [edge],
            cognitiveThreshold: 15,
            amplifiedThreshold: 30,
            moduleThresholds: [:],
            maxDepth: 1
        )

        // Amplified (5 + 3 = 8) < threshold (30), so no warning.
        #expect(output.diagnostics.isEmpty)
    }

    // MARK: - Respects maxDepth limit

    @Test("Depth limit 0 cuts off all cross-module contribution")
    func depthZeroCutsOffCrossModule() {
        let edge = makeEdge(calleeCognitiveComplexity: 50)

        let amplified = ComplexityIndexPass.computeAmplifiedComplexity(
            localComplexity: 10,
            edges: [edge],
            complexityMap: [:],
            maxDepth: 0,
            visited: []
        )

        #expect(amplified == 10) // No cross-module contribution at depth 0
    }

    @Test("Depth 1 includes direct cross-module calls")
    func depthOneIncludesDirectCalls() {
        let edge = makeEdge(calleeCognitiveComplexity: 20)

        let amplified = ComplexityIndexPass.computeAmplifiedComplexity(
            localComplexity: 10,
            edges: [edge],
            complexityMap: [:],
            maxDepth: 1,
            visited: []
        )

        #expect(amplified == 30) // 10 + 20
    }

    // MARK: - Cyclic call graph terminates

    @Test("Cyclic call graph terminates via visited set")
    func cyclicCallGraphTerminates() {
        // Simulate: A calls B, B calls A (but B's USR is already visited)
        let edgeAtoB = makeEdge(
            callerUSR: "ModuleA.doWork",
            calleeUSR: "ModuleB.helper",
            calleeCognitiveComplexity: 15
        )

        // When "ModuleB.helper" is already in the visited set, it should be skipped
        let amplified = ComplexityIndexPass.computeAmplifiedComplexity(
            localComplexity: 10,
            edges: [edgeAtoB],
            complexityMap: [:],
            maxDepth: 1,
            visited: ["ModuleB.helper"] // Already visited
        )

        #expect(amplified == 10) // Callee skipped due to cycle
    }

    // MARK: - Graceful degradation

    @Test("Emits note diagnostic when index store is unavailable")
    func gracefulDegradationWhenNoIndex() {
        let diag = ComplexityIndexPass.unavailableNote()
        #expect(diag.severity == .note)
        #expect(diag.ruleId == "complexity.index-pass.skipped")
        #expect(diag.message.contains("Complexity Pass 2 skipped"))
    }

    // MARK: - Pass 1 results unchanged in degradation scenarios

    @Test("Pass 1 records unchanged when no edges exist")
    func pass1ResultsUnchangedWithNoEdges() {
        let records = [
            makeRecord(functionName: "foo", cognitiveComplexity: 12),
            makeRecord(functionName: "bar", cognitiveComplexity: 8),
        ]

        let output = ComplexityIndexPass.amplify(
            records: records,
            edges: [],
            cognitiveThreshold: 15,
            amplifiedThreshold: 30,
            moduleThresholds: [:],
            maxDepth: 1
        )

        #expect(output.records.count == 2)
        #expect(output.records[0].cognitiveComplexity == 12)
        #expect(output.records[0].amplifiedCognitiveComplexity == nil)
        #expect(output.records[1].cognitiveComplexity == 8)
        #expect(output.records[1].amplifiedCognitiveComplexity == nil)
        #expect(output.diagnostics.isEmpty)
    }

    // MARK: - Configuration tests

    @Test("Config defaults useIndexStore to true")
    func configDefaultsUseIndexStore() {
        let config = ComplexityAnalyzerConfig.default
        #expect(config.useIndexStore == true)
    }

    @Test("Config defaults crossModuleAmplification to true")
    func configDefaultsCrossModuleAmplification() {
        let config = ComplexityAnalyzerConfig.default
        #expect(config.crossModuleAmplification == true)
    }

    @Test("Config defaults crossModuleMaxDepth to 1")
    func configDefaultsCrossModuleMaxDepth() {
        let config = ComplexityAnalyzerConfig.default
        #expect(config.crossModuleMaxDepth == 1)
    }

    @Test("Config defaults amplifiedCognitiveThreshold to 30")
    func configDefaultsAmplifiedCognitiveThreshold() {
        let config = ComplexityAnalyzerConfig.default
        #expect(config.amplifiedCognitiveThreshold == 30)
    }

    @Test("Config decodes new fields from YAML")
    func configDecodesNewFieldsFromYAML() throws {
        let yaml = """
        complexity:
          useIndexStore: false
          crossModuleAmplification: false
          crossModuleMaxDepth: 3
          amplifiedCognitiveThreshold: 50
        """
        let config = try Configuration.from(yaml: yaml)
        #expect(config.complexity.useIndexStore == false)
        #expect(config.complexity.crossModuleAmplification == false)
        #expect(config.complexity.crossModuleMaxDepth == 3)
        #expect(config.complexity.amplifiedCognitiveThreshold == 50)
    }

    @Test("Config decodes with defaults when new fields omitted")
    func configDecodesWithDefaultsWhenFieldsOmitted() throws {
        let yaml = """
        complexity:
          cognitiveThreshold: 20
        """
        let config = try Configuration.from(yaml: yaml)
        #expect(config.complexity.cognitiveThreshold == 20)
        #expect(config.complexity.useIndexStore == true)
        #expect(config.complexity.crossModuleAmplification == true)
        #expect(config.complexity.crossModuleMaxDepth == 1)
        #expect(config.complexity.amplifiedCognitiveThreshold == 30)
    }

    // MARK: - run(inputs:) entry point

    @Test("run(inputs:) delegates to amplify correctly")
    func runDelegatesToAmplify() {
        let record = makeRecord(cognitiveComplexity: 8)
        let edge = makeEdge(calleeCognitiveComplexity: 25)

        let inputs = ComplexityIndexPass.Inputs(
            records: [record],
            edges: [edge],
            crossModuleMaxDepth: 1,
            cognitiveThreshold: 15,
            amplifiedCognitiveThreshold: 30,
            moduleThresholds: [:]
        )

        let output = ComplexityIndexPass.run(inputs: inputs)

        #expect(output.records.count == 1)
        #expect(output.records[0].amplifiedCognitiveComplexity == 33) // 8 + 25
        #expect(output.diagnostics.count == 1)
        #expect(output.diagnostics[0].ruleId == "complexity.cross-module-amplification")
    }

    // MARK: - Module threshold overrides

    @Test("Per-module threshold override suppresses diagnostic when local exceeds module threshold")
    func moduleThresholdOverrideSuppressesDiagnostic() {
        let record = makeRecord(
            functionName: "process",
            moduleName: "Parser",
            cognitiveComplexity: 12
        )
        let edge = CrossModuleCallEdge(
            callerUSR: "Parser.process",
            calleeUSR: "s:7ModuleB4helpyyF",
            calleeName: "help",
            calleeModule: "ModuleB",
            calleeCognitiveComplexity: 25,
            insideLoop: false,
            line: 5
        )

        let output = ComplexityIndexPass.amplify(
            records: [record],
            edges: [edge],
            cognitiveThreshold: 15,
            amplifiedThreshold: 30,
            moduleThresholds: ["Parser": 10], // Parser threshold is 10, local 12 > 10
            maxDepth: 1
        )

        // Local (12) > module threshold (10), so no cross-module warning emitted.
        #expect(output.diagnostics.isEmpty)
    }

    // MARK: - CrossModuleCallEdge Codable

    @Test("CrossModuleCallEdge is Codable round-trip")
    func crossModuleCallEdgeCodable() throws {
        let edge = makeEdge()
        let encoder = JSONEncoder()
        let data = try encoder.encode(edge)
        let decoder = JSONDecoder()
        let decoded = try decoder.decode(CrossModuleCallEdge.self, from: data)
        #expect(decoded == edge)
    }

    // MARK: - ComplexityBasis cross-module case

    @Test("CrossModuleCognitiveAmplification basis has correct description")
    func crossModuleBasisDescription() {
        let basis = ComplexityBasis.crossModuleCognitiveAmplification(
            callee: "heavyFunc",
            module: "ModuleB",
            calleeCost: 20
        )
        #expect(basis.description == "cross-module heavyFunc in ModuleB (complexity 20)")
    }

    // MARK: - Multiple edges from same caller

    @Test("Straight-line callees contribute their costliest, not their sum")
    func straightLineCalleesContributeTheirMax() {
        let edge1 = makeEdge(
            calleeUSR: "s:7ModuleB4funcyyF",
            calleeName: "func1",
            calleeCognitiveComplexity: 10
        )
        let edge2 = CrossModuleCallEdge(
            callerUSR: "ModuleA.doWork",
            calleeUSR: "s:7ModuleC4funcyyF",
            calleeName: "func2",
            calleeModule: "ModuleC",
            calleeCognitiveComplexity: 8,
            insideLoop: false,
            line: 7
        )

        let amplified = ComplexityIndexPass.computeAmplifiedComplexity(
            localComplexity: 5,
            edges: [edge1, edge2],
            complexityMap: [:],
            maxDepth: 1,
            visited: []
        )

        #expect(amplified == 15) // 5 + max(10, 8)
    }

    // MARK: - Same-named functions in one module

    /// A module full of `visit(_:)` overrides is the ordinary case for a SwiftSyntax checker.
    /// Keying edges by "module.name" handed one override's cross-module calls to all of them.
    @Test("An edge keyed to one record does not amplify a same-named sibling")
    func sameNamedSiblingIsNotAmplified() {
        let first = makeRecord(functionName: "visit", filePath: "Sources/ModuleA/A.swift", startLine: 10)
        let second = makeRecord(functionName: "visit", filePath: "Sources/ModuleA/A.swift", startLine: 40)
        let edge = makeEdge(callerUSR: ComplexityIndexPass.callerKey(for: first), calleeCognitiveComplexity: 20)

        let output = ComplexityIndexPass.amplify(
            records: [first, second],
            edges: [edge],
            cognitiveThreshold: 15,
            amplifiedThreshold: 25,
            moduleThresholds: [:],
            maxDepth: 1
        )

        #expect(output.records[0].amplifiedCognitiveComplexity == 30)
        #expect(output.records[1].amplifiedCognitiveComplexity == nil)
        #expect(output.diagnostics.map(\.lineNumber) == [10])
    }

    @Test("Caller keys distinguish records by file and line")
    func callerKeysAreRecordSpecific() {
        let first = makeRecord(functionName: "visit", filePath: "Sources/ModuleA/A.swift", startLine: 10)
        let second = makeRecord(functionName: "visit", filePath: "Sources/ModuleA/A.swift", startLine: 40)
        #expect(ComplexityIndexPass.callerKey(for: first) == "ModuleA.visit@Sources/ModuleA/A.swift:10")
        #expect(ComplexityIndexPass.callerKey(for: first) != ComplexityIndexPass.callerKey(for: second))
    }

    // MARK: - A callee is understood once, however often it is called

    @Test("A callee called twice adds its complexity once")
    func repeatedCalleeCountsOnce() {
        let first = makeEdge(calleeCognitiveComplexity: 8, line: 5)
        let second = makeEdge(calleeCognitiveComplexity: 8, line: 9)

        let amplified = ComplexityIndexPass.computeAmplifiedComplexity(
            localComplexity: 10, edges: [first, second], complexityMap: [:], maxDepth: 1, visited: [])

        #expect(amplified == 18) // 10 + 8, not 10 + 8 + 8
    }

    @Test("A callee called both in and out of a loop counts once, at its loop cost")
    func repeatedCalleeTakesLoopCost() {
        let outside = makeEdge(calleeCognitiveComplexity: 4, insideLoop: false, line: 5)
        let inside = makeEdge(calleeCognitiveComplexity: 4, insideLoop: true, line: 9)

        let amplified = ComplexityIndexPass.computeAmplifiedComplexity(
            localComplexity: 10, edges: [outside, inside], complexityMap: [:], maxDepth: 1, visited: [])

        #expect(amplified == 22) // 10 + 4 × 3, once
    }

    @Test("Distinct callees with the same name in different modules each count")
    func sameNameDifferentCalleesBothCount() {
        let one = makeEdge(calleeUSR: "ModuleB.render", calleeCognitiveComplexity: 8, insideLoop: true, line: 5)
        let other = makeEdge(
            calleeUSR: "ModuleC.render", calleeModule: "ModuleC", calleeCognitiveComplexity: 3,
            insideLoop: true, line: 9)

        let amplified = ComplexityIndexPass.computeAmplifiedComplexity(
            localComplexity: 10, edges: [one, other], complexityMap: [:], maxDepth: 1, visited: [])

        #expect(amplified == 43) // 10 + 8 × 3 + 3 × 3
    }

    // MARK: - Sequential steps are read one at a time

    /// `Release.run` as it stood on 2026-12-31: local 7, nine library steps called once each.
    /// Summed, it scored 59 and warned; a reader holds the hardest step, which is 15.
    @Test("An orchestrator of sequential steps scores its hardest step, and does not warn")
    func orchestratorScoresItsHardestStep() {
        let record = makeRecord(cognitiveComplexity: 7)
        let costs = [0, 3, 8, 7, 9, 2, 3, 5, 15]
        let edges = costs.enumerated().map { index, cost in
            makeEdge(calleeUSR: "ModuleB.step\(index)", calleeName: "step\(index)",
                     calleeCognitiveComplexity: cost, line: 5 + index)
        }

        let output = ComplexityIndexPass.amplify(
            records: [record], edges: edges, cognitiveThreshold: 15, amplifiedThreshold: 30,
            moduleThresholds: [:], maxDepth: 1)

        #expect(output.records[0].amplifiedCognitiveComplexity == 22) // 7 + 15
        #expect(output.diagnostics.isEmpty)
    }

    @Test("Loop callees add up at three times their cost, on top of the costliest straight-line callee")
    func loopCalleesSumOnTopOfCostliestStep() {
        let edges = [
            makeEdge(calleeUSR: "ModuleB.a", calleeCognitiveComplexity: 10, line: 5),
            makeEdge(calleeUSR: "ModuleB.b", calleeCognitiveComplexity: 8, line: 6),
            makeEdge(calleeUSR: "ModuleB.c", calleeCognitiveComplexity: 4, insideLoop: true, line: 7),
            makeEdge(calleeUSR: "ModuleB.d", calleeCognitiveComplexity: 2, insideLoop: true, line: 8),
        ]

        let amplified = ComplexityIndexPass.computeAmplifiedComplexity(
            localComplexity: 5, edges: edges, complexityMap: [:], maxDepth: 1, visited: [])

        #expect(amplified == 33) // 5 + 10 + 4 × 3 + 2 × 3
    }

    @Test("A callee called in a loop is not also the costliest straight-line step")
    func loopCalleeIsNotAlsoAStraightLineStep() {
        let edges = [
            makeEdge(calleeUSR: "ModuleB.big", calleeCognitiveComplexity: 9, insideLoop: false, line: 5),
            makeEdge(calleeUSR: "ModuleB.big", calleeCognitiveComplexity: 9, insideLoop: true, line: 9),
            makeEdge(calleeUSR: "ModuleB.small", calleeCognitiveComplexity: 2, line: 12),
        ]

        let amplified = ComplexityIndexPass.computeAmplifiedComplexity(
            localComplexity: 4, edges: edges, complexityMap: [:], maxDepth: 1, visited: [])

        #expect(amplified == 33) // 4 + 9 × 3 + 2, not 4 + 9 × 3 + 9
    }

    @Test("The warning names the callees that made its score, and no others")
    func warningNamesOnlyContributingCallees() {
        let record = makeRecord(cognitiveComplexity: 10)
        let edges = [
            makeEdge(calleeUSR: "ModuleB.heavy", calleeName: "heavy", calleeCognitiveComplexity: 14, line: 5),
            makeEdge(calleeUSR: "ModuleB.light", calleeName: "light", calleeCognitiveComplexity: 6, line: 6),
            makeEdge(calleeUSR: "ModuleC.each", calleeName: "each", calleeModule: "ModuleC",
                     calleeCognitiveComplexity: 3, insideLoop: true, line: 7),
        ]

        let output = ComplexityIndexPass.amplify(
            records: [record], edges: edges, cognitiveThreshold: 15, amplifiedThreshold: 30,
            moduleThresholds: [:], maxDepth: 1)

        let message = output.diagnostics.first?.message ?? ""
        #expect(output.diagnostics.count == 1)
        #expect(message.contains("doWork 33")) // 10 + 14 + 3 × 3
        #expect(message.contains("ModuleB.heavy (cognitive: 14)"))
        #expect(message.contains("ModuleC.each in a loop (cognitive: 3 × 3)"))
        #expect(!message.contains("ModuleB.light"))
    }

    @Test("The warning names each callee once")
    func warningListsEachCalleeOnce() {
        let record = makeRecord(cognitiveComplexity: 10)
        let edges = [
            makeEdge(calleeCognitiveComplexity: 25, line: 5),
            makeEdge(calleeCognitiveComplexity: 25, line: 9),
        ]

        let output = ComplexityIndexPass.amplify(
            records: [record], edges: edges, cognitiveThreshold: 15, amplifiedThreshold: 30,
            moduleThresholds: [:], maxDepth: 1)

        #expect(output.diagnostics.count == 1)
        let message = output.diagnostics.first?.message ?? ""
        #expect(message.contains("doWork 35"))
        #expect(message.components(separatedBy: "ModuleB.heavyFunc").count == 2) // named exactly once
    }
}
