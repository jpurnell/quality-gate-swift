import Foundation
import IndexStoreInfra
import Testing
@testable import ComplexityAnalyzer
@testable import QualityGateCore

/// Cross-module call edges against a real index store.
///
/// The store is built with `swiftc` rather than a package so the fixture stays two files in two
/// modules, and the property under test is what IndexStoreDB actually returns: how it names a
/// function (`heavy(_:)`, not `heavy`) and where it places the call site.
@Suite("Complexity: cross-module call edges from a real index", .serialized)
struct CrossModuleEdgeAttributionTests {

    private struct BuildFailure: Error, CustomStringConvertible {
        let description: String
    }

    /// Module B: one function with real cognitive complexity.
    private static let moduleB = """
        /// Does enough branching to have a cost worth attributing.
        public func heavy(_ value: Int) -> Int {
            var total = 0
            for step in 0..<value {
                if step % 2 == 0 {
                    total += step
                } else if step % 3 == 0 {
                    total -= step
                }
            }
            return total
        }

        /// A type whose property is read across the module boundary.
        public struct Box {
            /// Creates one.
            public init() {}
            /// A computed property: the index records its getter as a called method.
            public var size: Int { 3 }
        }

        """

    /// Module A: two functions, only one of which calls into module B.
    private static let moduleA = """
        import ModB

        /// Calls into module B.
        func caller() -> Int {
            heavy(10) + Box().size
        }

        /// Calls nothing outside this module.
        func bystander() -> Int {
            0
        }

        """

    /// Compiles `files` into `module`, indexing into `store`.
    private static func compile(
        module: String, files: [URL], store: URL, output: URL, extraArguments: [String] = []
    ) throws {
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let result = try ProcessRunner.run(
            "/usr/bin/env",
            arguments: ["swiftc", "-parse-as-library", "-module-name", module,
                        "-index-store-path", store.path,
                        "-emit-module", "-emit-module-path",
                        output.appendingPathComponent("\(module).swiftmodule").path,
                        "-c"] + extraArguments + files.map(\.path),
            currentDirectory: output.path,
            mergeStderr: true,
            timeout: 300)
        guard result.exitCode == 0 else {
            throw BuildFailure(description: "swiftc for \(module) failed: \(result.stdout)")
        }
    }

    /// Writes the fixture, builds its index, and returns the edges the analyzer resolves.
    private func resolvedEdges() async throws -> (edges: [CrossModuleCallEdge], records: [FunctionComplexityRecord]) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("qg-complexity-edges-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        defer {
            // silent: best-effort cleanup of a test-private fixture directory
            try? FileManager.default.removeItem(at: root)
        }
        let dirA = root.appendingPathComponent("Sources/ModA", isDirectory: true)
        let dirB = root.appendingPathComponent("Sources/ModB", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        let fileA = dirA.appendingPathComponent("A.swift")
        let fileB = dirB.appendingPathComponent("B.swift")
        try Self.moduleA.write(to: fileA, atomically: true, encoding: .utf8)
        try Self.moduleB.write(to: fileB, atomically: true, encoding: .utf8)

        let store = root.appendingPathComponent("build/index-store", isDirectory: true)
        let output = root.appendingPathComponent("build/out", isDirectory: true)
        try Self.compile(module: "ModB", files: [fileB], store: store, output: output)
        try Self.compile(module: "ModA", files: [fileA], store: store, output: output,
                         extraArguments: ["-I", output.path])

        let analyzer = ComplexityAnalyzer()
        let records = analyzer.analyzeSource(Self.moduleA, filePath: fileA.path, moduleName: "ModA")
            + analyzer.analyzeSource(Self.moduleB, filePath: fileB.path, moduleName: "ModB")

        let library = try #require(IndexStoreSession.findLibIndexStore())
        let session = try await IndexStoreSession(storePath: store, libPath: library)
        let edges = ComplexityAnalyzer.crossModuleEdges(
            records: records, swiftFiles: [fileA.path, fileB.path], session: session)
        return (edges, records)
    }

    @Test("a cross-module call is attributed to the function that makes it, and to no other")
    func edgeAttachesToContainingFunction() async throws {
        let (edges, records) = try await resolvedEdges()
        let caller = try #require(records.first { $0.functionName == "caller" })
        let bystander = try #require(records.first { $0.functionName == "bystander" })

        let callerEdges = edges.filter { $0.callerUSR == ComplexityIndexPass.callerKey(for: caller) }
        let bystanderEdges = edges.filter { $0.callerUSR == ComplexityIndexPass.callerKey(for: bystander) }

        #expect(callerEdges.count == 1)
        #expect(callerEdges.first?.calleeName == "heavy")
        #expect(callerEdges.first?.calleeModule == "ModB")
        #expect(callerEdges.first?.line == 5)
        #expect(bystanderEdges.isEmpty)
        #expect(edges.count == 1)
    }

    /// The index records a property read as a call to `getter:size`. That is not a function a
    /// reader would follow, and it put `getter:`/`setter:` entries in every warning's callee list.
    @Test("a property accessor is not a cross-module callee")
    func accessorsAreNotCallees() async throws {
        let (edges, _) = try await resolvedEdges()
        #expect(edges.map(\.calleeName) == ["heavy"])
    }

    @Test("the callee's cognitive complexity is carried on the edge")
    func edgeCarriesCalleeCost() async throws {
        let (edges, records) = try await resolvedEdges()
        let heavy = try #require(records.first { $0.functionName == "heavy" })
        // Pass 1's score for `heavy`; what matters here is that the edge carries the same number.
        #expect(heavy.cognitiveComplexity == 5)
        #expect(edges.first?.calleeCognitiveComplexity == heavy.cognitiveComplexity)
    }
}
