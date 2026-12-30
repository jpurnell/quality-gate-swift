import Foundation
import Testing
@testable import MutationAuditor

/// Segments are `[line, column, count, hasCount, isRegionEntry, isGapRegion]`, as `llvm-cov export` writes them.
@Suite("CoverageMap")
struct CoverageMapTests {

    @Test("a region entered once on a line covers it")
    func entryCountOne() throws {
        let data = export([("/clone/Sources/M/F.swift", "[[1,1,0,true,true,false],[1,20,1,true,true,false],[2,1,0,false,false,false]]")])
        let map = try CoverageMap(llvmCovExport: data, root: "/clone")
        #expect(map.isCovered(file: "Sources/M/F.swift", line: 1))
    }

    @Test("an executed region carried in from an earlier line covers a line whose first segment starts at column 2")
    func wrappedAtColumnTwo() throws {
        let data = export([("/clone/Sources/M/F.swift", "[[1,1,3,true,true,false],[2,2,0,true,false,false],[3,1,0,false,false,false]]")])
        let map = try CoverageMap(llvmCovExport: data, root: "/clone")
        #expect(map.isCovered(file: "Sources/M/F.swift", line: 2))
    }


    private func export(_ files: [(String, String)]) -> Data {
        let body = files.map { name, segments in "{\"filename\":\"\(name)\",\"segments\":\(segments)}" }
        return Data("{\"data\":[{\"files\":[\(body.joined(separator: ","))]}],\"type\":\"llvm.coverage.json.export\"}".utf8)
    }

    @Test("a line inside an executed region is covered; one inside a zero-count region is not")
    func regions() throws {
        // Lines 1–3 run once; lines 4–5 are a branch that never ran; line 6 runs again.
        let data = export([("/clone/Sources/M/F.swift",
                            "[[1,1,1,true,true,false],[4,5,0,true,true,false],[6,1,1,true,false,false],[7,2,0,false,false,false]]")])
        let map = try CoverageMap(llvmCovExport: data, root: "/clone")
        #expect(map.isCovered(file: "Sources/M/F.swift", line: 2))
        #expect(!map.isCovered(file: "Sources/M/F.swift", line: 5))
        #expect(map.isCovered(file: "Sources/M/F.swift", line: 6))
        #expect(!map.isCovered(file: "Sources/M/F.swift", line: 9))
    }

    @Test("a line where an executed region starts is covered even if it began in an unexecuted one")
    func entryOnLine() throws {
        let data = export([("/clone/Sources/M/F.swift", "[[1,1,0,true,true,false],[1,20,3,true,true,false],[2,1,0,false,false,false]]")])
        let map = try CoverageMap(llvmCovExport: data, root: "/clone")
        #expect(map.isCovered(file: "Sources/M/F.swift", line: 1))
    }

    @Test("a gap region does not make a line covered")
    func gap() throws {
        let data = export([("/clone/Sources/M/F.swift", "[[1,1,0,true,true,false],[2,1,5,true,true,true],[3,1,0,false,false,false]]")])
        let map = try CoverageMap(llvmCovExport: data, root: "/clone")
        #expect(!map.isCovered(file: "Sources/M/F.swift", line: 2))
    }

    @Test("a file absent from the export is not covered, and is named as absent")
    func absent() throws {
        let map = try CoverageMap(llvmCovExport: export([]), root: "/clone")
        #expect(!map.isCovered(file: "Sources/M/F.swift", line: 1))
        #expect(!map.contains(file: "Sources/M/F.swift"))
    }

    @Test("a file listed twice keeps the higher count per line")
    func duplicates() throws {
        let data = export([
            ("/clone/Sources/M/F.swift", "[[1,1,0,true,true,false],[2,1,0,false,false,false]]"),
            ("/clone/Sources/M/F.swift", "[[1,1,2,true,true,false],[2,1,0,false,false,false]]"),
        ])
        #expect(try CoverageMap(llvmCovExport: data, root: "/clone").isCovered(file: "Sources/M/F.swift", line: 1))
    }

    @Test("an export that is not llvm-cov JSON is an error, not an empty map")
    func malformed() {
        #expect(throws: (any Error).self) { try CoverageMap(llvmCovExport: Data("{}".utf8), root: "/clone") }
    }
}
