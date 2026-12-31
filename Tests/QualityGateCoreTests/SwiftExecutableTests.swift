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

    // MARK: - swiftly ahead of Xcode's shim

    private static let home = "/Users/me"
    private static let swiftly = "/Users/me/.swiftly/bin"

    @Test("Xcode's shim first on PATH, swiftly installed: swiftly's bin goes first")
    func swiftlyPrecedesShim() {
        let preferred = SwiftExecutable.preferredSearchPath(
            environment: ["PATH": "/usr/bin:/bin:\(Self.swiftly)", "HOME": Self.home],
            shim: "/usr/bin/swift",
            isExecutable: { $0 == "/usr/bin/swift" || $0 == "\(Self.swiftly)/swift" })
        #expect(preferred == "\(Self.swiftly):/usr/bin:/bin:\(Self.swiftly)")
    }

    /// Git hooks launched from an editor often get a PATH that never mentions swiftly at all.
    @Test("swiftly installed but absent from PATH still precedes the shim")
    func swiftlyOffPathStillPreferred() {
        let preferred = SwiftExecutable.preferredSearchPath(
            environment: ["PATH": "/usr/bin:/bin", "HOME": Self.home],
            shim: "/usr/bin/swift",
            isExecutable: { $0 == "/usr/bin/swift" || $0 == "\(Self.swiftly)/swift" })
        #expect(preferred == "\(Self.swiftly):/usr/bin:/bin")
    }

    @Test("SWIFTLY_BIN_DIR names swiftly's directory when set")
    func swiftlyBinDirHonoured() {
        let preferred = SwiftExecutable.preferredSearchPath(
            environment: ["PATH": "/usr/bin", "HOME": Self.home, "SWIFTLY_BIN_DIR": "/opt/swiftly/bin"],
            shim: "/usr/bin/swift",
            isExecutable: { $0 == "/usr/bin/swift" || $0 == "/opt/swiftly/bin/swift" })
        #expect(preferred == "/opt/swiftly/bin:/usr/bin")
    }

    @Test("A toolchain placed ahead of the shim is left alone")
    func explicitToolchainStands() {
        let preferred = SwiftExecutable.preferredSearchPath(
            environment: ["PATH": "/opt/swift-6.5/usr/bin:/usr/bin", "HOME": Self.home],
            shim: "/usr/bin/swift",
            isExecutable: { _ in true })
        #expect(preferred == nil)
    }

    @Test("Without swiftly installed, PATH is left alone")
    func noSwiftlyNoChange() {
        let preferred = SwiftExecutable.preferredSearchPath(
            environment: ["PATH": "/usr/bin", "HOME": Self.home],
            shim: "/usr/bin/swift",
            isExecutable: { $0 == "/usr/bin/swift" })
        #expect(preferred == nil)
    }

    @Test("QG_SWIFTLY=0 leaves PATH alone")
    func optOut() {
        let preferred = SwiftExecutable.preferredSearchPath(
            environment: ["PATH": "/usr/bin", "HOME": Self.home, "QG_SWIFTLY": "0"],
            shim: "/usr/bin/swift",
            isExecutable: { _ in true })
        #expect(preferred == nil)
    }

    /// Off Darwin `/usr/bin/swift` is a real toolchain someone installed on purpose.
    @Test("No shim on this platform, no change")
    func noShimNoChange() {
        let preferred = SwiftExecutable.preferredSearchPath(
            environment: ["PATH": "/usr/bin", "HOME": Self.home],
            shim: nil,
            isExecutable: { _ in true })
        #expect(preferred == nil)
    }

    @Test("No PATH at all, swiftly installed: swiftly's directory alone")
    func unsetPathBecomesSwiftly() {
        let preferred = SwiftExecutable.preferredSearchPath(
            environment: ["HOME": Self.home],
            shim: "/usr/bin/swift",
            isExecutable: { $0 == "\(Self.swiftly)/swift" })
        #expect(preferred == Self.swiftly)
    }
}
