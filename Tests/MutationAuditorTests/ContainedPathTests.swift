import Testing
@testable import MutationAuditor

@Suite("ContainedPath")
struct ContainedPathTests {

    @Test("a relative path inside the base is joined")
    func inside() {
        #expect(ContainedPath.join("/repo", "Sources/M/F.swift") == "/repo/Sources/M/F.swift")
        #expect(ContainedPath.join("/repo/", "a/../b.swift") == "/repo/b.swift")
    }

    @Test("a path that leaves the base, or is the base, is refused", arguments: [
        "../outside.swift", "Sources/../../etc/passwd", "", ".",
    ])
    func outside(relative: String) {
        #expect(ContainedPath.join("/repo", relative) == nil)
    }

    @Test("a sibling sharing the base's prefix is outside it")
    func prefixSibling() {
        #expect(ContainedPath.join("/repo", "../repo-evil/F.swift") == nil)
    }

    @Test("lines split on every line break")
    func lines() {
        #expect(ContainedPath.lines("a\r\nb\nc\rd\n") == ["a", "b", "c", "d"])
    }

    @Test("hex is two lowercase digits a byte")
    func hex() {
        #expect(ContainedPath.hex([0x00, 0x0f, 0xa0, 0xff]) == "000fa0ff")
    }

    @Test("fixed places round half away from zero", arguments: [
        (0.5, 3, "0.500"), (0.8366, 3, "0.837"), (1.0, 1, "1.0"), (21.66, 1, "21.7"), (-0.25, 1, "-0.3"), (3.0, 0, "3"),
    ])
    func fixed(value: Double, places: Int, expected: String) {
        #expect(ContainedPath.fixed(value, places: places) == expected)
    }
}
