import Foundation
import Testing
@testable import ComplexityAnalyzer
@testable import QualityGateCore

@Suite("CallGraph Amplifier Tests")
struct CallGraphAmplifierTests {

    // MARK: - Basic amplification

    @Test("Call to O(n) function inside loop amplifies caller to O(n²)")
    func linearCalleeInLoop() throws {
        let code = """
        func linearSearch(items: [Int], target: Int) -> Bool {
            for item in items {
                if item == target { return true }
            }
            return false
        }

        func quadratic(items: [Int], targets: [Int]) -> [Bool] {
            var results: [Bool] = []
            for target in targets {
                results.append(linearSearch(items: items, target: target))
            }
            return results
        }
        """
        let records = analyzeWithAmplification(code)
        let quadratic = try #require(records.first { $0.functionName == "quadratic" })
        #expect(quadratic.estimatedTimeComplexity == "O(n²)")
        #expect(quadratic.complexityBasis.contains { basis in
            if case .callGraphAmplification(let callee, _) = basis {
                return callee == "linearSearch"
            }
            return false
        })
    }

    @Test("Call to O(n) function outside loop does not amplify")
    func linearCalleeOutsideLoop() throws {
        let code = """
        func linearWork(items: [Int]) -> Int {
            var sum = 0
            for item in items {
                sum += item
            }
            return sum
        }

        func caller(items: [Int]) -> Int {
            return linearWork(items: items)
        }
        """
        let records = analyzeWithAmplification(code)
        let caller = try #require(records.first { $0.functionName == "caller" })
        #expect(caller.estimatedTimeComplexity == "O(n)")
    }

    @Test("Call to O(1) function inside loop stays O(n)")
    func constantCalleeInLoop() throws {
        let code = """
        func constantOp() -> Int { return 42 }

        func looper(n: Int) -> Int {
            var sum = 0
            for i in 0..<n {
                sum += constantOp()
            }
            return sum
        }
        """
        let records = analyzeWithAmplification(code)
        let looper = try #require(records.first { $0.functionName == "looper" })
        #expect(looper.estimatedTimeComplexity == "O(n)")
    }

    /// This test asserted O(n² log n) until 2026-12-30. Each group is sorted once and the
    /// groups partition the input, so the total is at most O(n log n) — the shape the
    /// amplifier used to over-report. A callee handed one element per iteration contributes
    /// its own cost, not that cost times n.
    @Test("Sorting each element of a loop costs the sort, not the sort times n")
    func sortCalleeInLoop() throws {
        let code = """
        func sortItems(items: [Int]) -> [Int] {
            return items.sorted()
        }

        func sortEach(groups: [[Int]]) -> [[Int]] {
            var results: [[Int]] = []
            for group in groups {
                results.append(sortItems(items: group))
            }
            return results
        }
        """
        let records = analyzeWithAmplification(code)
        let sortEach = try #require(records.first { $0.functionName == "sortEach" })
        #expect(sortEach.estimatedTimeComplexity == "O(n log n)")
        #expect(amplifiedCallees(of: sortEach).isEmpty)
    }

    // MARK: - Which n the callee scales with

    /// The canonical false positive: a loop over files hands each file to a per-file audit.
    /// The audit's loop is over that one file's lines, so the whole walk is linear in the tree.
    @Test("A loop handing each element to a per-element function stays linear")
    func perElementCalleeDoesNotAmplify() throws {
        let code = """
        func auditFile(_ file: String) -> Int {
            var count = 0
            for line in file.split(separator: " ") {
                if line.isEmpty { count += 1 }
            }
            return count
        }

        func auditAll(files: [String]) -> Int {
            var total = 0
            for file in files {
                let contents = file.lowercased()
                total += auditFile(contents)
            }
            return total
        }
        """
        let records = analyzeWithAmplification(code)
        let auditAll = try #require(records.first { $0.functionName == "auditAll" })
        #expect(auditAll.estimatedTimeComplexity == "O(n)")
        #expect(amplifiedCallees(of: auditAll).isEmpty)
    }

    /// The same shape with a loop-invariant argument riding along. The callee reads it but
    /// does not iterate it, so its size does not multiply anything.
    @Test("A loop-invariant argument the callee never iterates does not amplify")
    func invariantButNotIteratedArgumentDoesNotAmplify() throws {
        let code = """
        struct Options { let strict: Bool }

        func audit(_ file: String, options: Options) -> Int {
            var count = 0
            for line in file.split(separator: " ") where options.strict {
                if line.isEmpty { count += 1 }
            }
            return count
        }

        func auditAll(files: [String], options: Options) -> Int {
            files.map { audit($0, options: options) }.reduce(0, +)
        }
        """
        let records = analyzeWithAmplification(code)
        let auditAll = try #require(records.first { $0.functionName == "auditAll" })
        #expect(amplifiedCallees(of: auditAll).isEmpty)
    }

    /// The true positive: every iteration hands the callee the *whole* collection, and the
    /// callee walks it. That is n walks of n.
    @Test("A loop passing its own collection to a function that walks it amplifies")
    func sameCollectionPassedInAmplifies() throws {
        let code = """
        func countMatches(of value: Int, in items: [Int]) -> Int {
            var matches = 0
            for item in items where item == value { matches += 1 }
            return matches
        }

        func duplicateCount(items: [Int]) -> Int {
            var total = 0
            for item in items {
                total += countMatches(of: item, in: items)
            }
            return total
        }
        """
        let records = analyzeWithAmplification(code)
        let caller = try #require(records.first { $0.functionName == "duplicateCount" })
        #expect(caller.estimatedTimeComplexity == "O(n²)")
        #expect(amplifiedCallees(of: caller) == ["countMatches"])
    }

    @Test("The same collection passed in from a closure-based loop amplifies")
    func sameCollectionInHigherOrderLoopAmplifies() throws {
        let code = """
        func countMatches(of value: Int, in items: [Int]) -> Int {
            items.filter { $0 == value }.count
        }

        func duplicateCounts(items: [Int]) -> [Int] {
            items.map { countMatches(of: $0, in: items) }
        }
        """
        let records = analyzeWithAmplification(code)
        let caller = try #require(records.first { $0.functionName == "duplicateCounts" })
        #expect(caller.estimatedTimeComplexity == "O(n²)")
        #expect(amplifiedCallees(of: caller) == ["countMatches"])
    }

    @Test("An outer loop's element passed to a callee from an inner loop still amplifies")
    func outerElementInInnerLoopAmplifies() throws {
        let code = """
        func total(of group: [Int]) -> Int {
            group.sorted().last ?? 0
        }

        func weigh(groups: [[Int]]) -> Int {
            var weight = 0
            for group in groups {
                for _ in group {
                    weight += total(of: group)
                }
            }
            return weight
        }
        """
        let records = analyzeWithAmplification(code)
        let caller = try #require(records.first { $0.functionName == "weigh" })
        // Two nested loops are O(n²) on their own; the per-iteration sort of the whole group
        // is what lifts it, and only because `group` is invariant in the inner loop.
        #expect(caller.estimatedTimeComplexity == "O(n² log n)")
        #expect(amplifiedCallees(of: caller) == ["total"])
    }

    /// A SwiftSyntax visitor is a file of `visit(_:)` overrides. The call graph is keyed by
    /// name, so every override used to inherit every other override's calls — one loop in one
    /// override put a note on all of them.
    @Test("Only the overload that makes the call is amplified")
    func sameNamedOverloadsAreAmplifiedSeparately() throws {
        let code = """
        struct Walker {
            func countMatches(of value: Int, in items: [Int]) -> Int {
                var matches = 0
                for item in items where item == value { matches += 1 }
                return matches
            }

            func visit(_ items: [Int]) -> Int {
                var total = 0
                for item in items {
                    total += countMatches(of: item, in: items)
                }
                return total
            }

            func visit(_ name: String) -> Int {
                name.isEmpty ? 0 : 1
            }
        }
        """
        let records = analyzeWithAmplification(code)
        let visits = records.filter { $0.functionName == "visit" }.sorted { $0.startLine < $1.startLine }
        try #require(visits.count == 2)
        #expect(visits[0].estimatedTimeComplexity == "O(n²)")
        #expect(amplifiedCallees(of: visits[0]) == ["countMatches"])
        #expect(visits[1].estimatedTimeComplexity == "O(1)")
        #expect(amplifiedCallees(of: visits[1]).isEmpty)
    }

    // MARK: - Depth limiting

    @Test("Amplification respects max depth of 1 by default")
    func depthLimitPreventsTransitiveAmplification() throws {
        let code = """
        func leaf(items: [Int]) -> Int {
            var sum = 0
            for item in items { sum += item }
            return sum
        }

        func middle(items: [Int]) -> Int {
            var total = 0
            for _ in items { total += leaf(items: items) }
            return total
        }

        func top(items: [Int]) -> Int {
            var result = 0
            for _ in items { result += middle(items: items) }
            return result
        }
        """
        let records = analyzeWithAmplification(code, maxDepth: 1)
        let top = try #require(records.first { $0.functionName == "top" })
        #expect(top.estimatedTimeComplexity == "O(n²)")
    }

    @Test("Amplification with max depth 2 sees transitive costs")
    func depth2SeesTransitive() throws {
        let code = """
        func leaf(items: [Int]) -> Int {
            var sum = 0
            for item in items { sum += item }
            return sum
        }

        func middle(items: [Int]) -> Int {
            var total = 0
            for _ in items { total += leaf(items: items) }
            return total
        }

        func top(items: [Int]) -> Int {
            var result = 0
            for _ in items { result += middle(items: items) }
            return result
        }
        """
        let records = analyzeWithAmplification(code, maxDepth: 2)
        let top = try #require(records.first { $0.functionName == "top" })
        #expect(top.estimatedTimeComplexity == "O(n³)")
    }

    // MARK: - Helpers

    private func amplifiedCallees(of record: FunctionComplexityRecord) -> [String] {
        record.complexityBasis.compactMap { basis in
            if case .callGraphAmplification(let callee, _) = basis { return callee }
            return nil
        }
    }

    private func analyzeWithAmplification(_ source: String, maxDepth: Int = 1) -> [FunctionComplexityRecord] {
        CallGraphAmplifier.analyze(source: source, moduleName: "Test", maxDepth: maxDepth)
    }
}
