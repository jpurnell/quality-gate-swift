import Testing
@testable import QualityGateCore

/// The `swift` the gate builds and tests with is the one the shell would run.
///
/// It was `/usr/bin/swift` unconditionally, which on a Mac is `xcrun`'s shim and ignores
/// `PATH`: with swiftly's 6.4.3 first on `PATH`, `swift test` under the gate ran Xcode's
/// 6.4.2, and the documentation checkers — resolving from `PATH` — then read modules built by
/// a compiler other than their own.
@Suite("Swift driver resolution")
struct SwiftExecutableTests {

    @Test("The first executable swift on PATH wins, as the shell would resolve it")
    func firstOnPathWins() {
        let resolved = SwiftExecutable.resolve(
            path: "/Users/me/.swiftly/bin:/usr/bin",
            isExecutable: { _ in true })
        #expect(resolved == "/Users/me/.swiftly/bin/swift")
    }

    @Test("A PATH entry with no executable swift is passed over")
    func nonExecutableIsSkipped() {
        let resolved = SwiftExecutable.resolve(
            path: "/opt/empty/bin:/opt/swift/usr/bin",
            isExecutable: { $0 == "/opt/swift/usr/bin/swift" })
        #expect(resolved == "/opt/swift/usr/bin/swift")
    }

    /// The unchanged stock-Mac answer, and the answer under a launchd job whose `PATH` is unset.
    @Test("No swift on PATH, or no PATH, falls back to /usr/bin/swift")
    func fallsBack() {
        #expect(SwiftExecutable.resolve(path: "/opt/empty/bin", isExecutable: { _ in false })
            == "/usr/bin/swift")
        #expect(SwiftExecutable.resolve(path: nil, isExecutable: { _ in true })
            == "/usr/bin/swift")
    }

    @Test("Empty PATH entries are not offered as a bare /swift")
    func emptyEntriesAreDropped() {
        #expect(SwiftExecutable.candidates(named: "swift", onPath: "::").isEmpty)
        #expect(SwiftExecutable.candidates(named: "swiftc", onPath: ":/a/bin:")
            == ["/a/bin/swiftc"])
    }
}
