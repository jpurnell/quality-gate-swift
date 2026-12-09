import Foundation

/// Which `swift` the gate runs for `swift build` and `swift test`.
///
/// It was `/usr/bin/swift` everywhere. On a Mac that is Xcode's `xcrun` shim, and `xcrun`
/// does not read `PATH`: with swiftly's 6.4.3 first on `PATH`, the gate's build and test
/// steps still ran Xcode's 6.4.2 (measured 2026-12-08). The package the gate examined was
/// therefore not built by the compiler the developer's own `swift build` used, and the
/// documentation checkers — which resolve their compiler from `PATH` so that they can load
/// the module that was built — read modules written by another compiler.
///
/// The rule is now the shell's: the first executable `swift` on `PATH`, whatever it is. A
/// shim such as swiftly's is run as it is, so it applies its own selection — including a
/// `.swift-version` file in the package, since the build runs in the package's directory.
/// `/usr/bin/swift` remains the answer when `PATH` holds none, which is the unchanged
/// behaviour on a stock Mac, where `/usr/bin` is the only directory offering one.
///
/// `doc-lint` does not use this. It needs the toolchain's `docc`, and the swift.org 6.4.3
/// macOS toolchain ships that x86_64-only, so following `PATH` to it fails on an arm64 Mac
/// without Rosetta. It keeps `/usr/bin/swift`, and Xcode's `docc`.
public enum SwiftExecutable {

    /// Used when `PATH` offers no `swift`: Darwin's shim, and on a swift.org Linux image the
    /// toolchain's own driver.
    public static let fallback = "/usr/bin/swift"

    /// Resolved once per process: `PATH` does not change under a running gate.
    private static let cached: String = resolve(
        path: ProcessInfo.processInfo.environment["PATH"],
        // SAFETY: CLI tool probes PATH for the swift driver the shell itself would run
        isExecutable: { FileManager.default.isExecutableFile(atPath: $0) })

    /// The `swift` to run for this process's `PATH`.
    public static func path() -> String { cached }

    /// The first executable `swift` on `path`, or ``fallback`` when there is none.
    ///
    /// - Parameters:
    ///   - path: A colon-separated `PATH`, or `nil` when the variable is unset.
    ///   - isExecutable: Answers whether a candidate path is an executable file.
    /// - Returns: The driver to run.
    public static func resolve(path: String?, isExecutable: (String) -> Bool) -> String {
        candidates(named: "swift", onPath: path).first(where: isExecutable) ?? fallback
    }

    /// Where `name` would be looked for on `path`, in the shell's order.
    ///
    /// Empty entries are dropped rather than probed: a bare `:` in `PATH` means the current
    /// directory to a shell, and resolving it here would offer `/<name>` as a candidate.
    ///
    /// - Parameters:
    ///   - name: The executable's file name, such as `swift` or `swiftc`.
    ///   - path: A colon-separated `PATH`, or `nil` when the variable is unset.
    /// - Returns: One candidate path per non-empty entry, in order.
    public static func candidates(named name: String, onPath path: String?) -> [String] {
        guard let path else { return [] }
        return path.split(separator: ":", omittingEmptySubsequences: true).map {
            URL(fileURLWithPath: String($0)).appendingPathComponent(name).path
        }
    }
}
