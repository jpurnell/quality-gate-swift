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
/// ## swiftly ahead of Xcode's shim
///
/// One exception to "the shell's rule", applied once to the whole process by
/// ``adoptPreferredSearchPath()``: when the `swift` that `PATH` would run is Darwin's `xcrun`
/// shim (`/usr/bin/swift`) and swiftly is installed, swiftly's `bin` directory is put first on
/// the gate's own `PATH`. That shim is not a choice anyone made — it is what every Mac has —
/// while an installed swiftly records one (`swiftly use`, or a `.swift-version` file). Shells
/// that never sourced swiftly's environment, which is what git hooks, editors and agent
/// sessions get, otherwise built with Xcode's compiler while the developer's own shell built
/// with swiftly's, and every alternation recompiled the whole package.
///
/// It is done to `PATH`, not only to this answer, because three things resolve a compiler
/// from `PATH` — this type, `doc-code`'s `swiftc` and the index store's `swift` — and children
/// run `/usr/bin/env swift`. Changing one of them would make the others disagree with the
/// build they read.
///
/// - A `PATH` whose first `swift` is anything else — a toolchain you put there, swiftly
///   itself — is used as it is.
/// - swiftly's directory is `SWIFTLY_BIN_DIR` when set, otherwise `~/.swiftly/bin`.
/// - To use Xcode's toolchain with swiftly installed, select it there (`swiftly use xcode`),
///   or set `QG_SWIFTLY=0` to have the gate leave `PATH` alone.
/// - Nothing changes off Darwin, where `/usr/bin/swift` is a real toolchain's driver.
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

    /// Darwin's `xcrun` shim, which forwards to Xcode's selected toolchain whatever `PATH` says;
    /// `nil` where `/usr/bin/swift` is a toolchain's own driver.
    public static var xcrunShim: String? {
        #if os(macOS)
        return fallback
        #else
        return nil
        #endif
    }

    /// The `PATH` the gate should run under, or `nil` when the inherited one stands.
    ///
    /// See "swiftly ahead of Xcode's shim" above for the rule and why it is applied to `PATH`.
    ///
    /// - Parameters:
    ///   - environment: The process environment: `PATH`, `HOME`, `SWIFTLY_BIN_DIR`, `QG_SWIFTLY`.
    ///   - shim: The `xcrun` shim, or `nil` on a platform without one.
    ///   - isExecutable: Answers whether a candidate path is an executable file.
    /// - Returns: swiftly's `bin` directory followed by the inherited `PATH`, or `nil`.
    public static func preferredSearchPath(
        environment: [String: String], shim: String?, isExecutable: (String) -> Bool
    ) -> String? {
        guard environment["QG_SWIFTLY"] != "0", let shim,
              resolve(path: environment["PATH"], isExecutable: isExecutable) == shim,
              let swiftly = swiftlyBinDirectory(environment: environment),
              isExecutable(URL(fileURLWithPath: swiftly).appendingPathComponent("swift").path)
        else { return nil }
        guard let inherited = environment["PATH"], !inherited.isEmpty else { return swiftly }
        return swiftly + ":" + inherited
    }

    /// Where swiftly keeps its proxies: `SWIFTLY_BIN_DIR`, else `~/.swiftly/bin`.
    static func swiftlyBinDirectory(environment: [String: String]) -> String? {
        if let configured = environment["SWIFTLY_BIN_DIR"], !configured.isEmpty { return configured }
        guard let home = environment["HOME"], !home.isEmpty else { return nil }
        return URL(fileURLWithPath: home).appendingPathComponent(".swiftly/bin").path
    }

    /// Applies ``preferredSearchPath(environment:shim:isExecutable:)`` to this process.
    ///
    /// Call it first thing in `main`, before any compiler is resolved: the answers are cached,
    /// and a child started earlier would have inherited the old `PATH`.
    ///
    /// - Returns: The `PATH` now in effect when it was changed, or `nil` when it was left alone.
    @discardableResult
    public static func adoptPreferredSearchPath() -> String? {
        guard let preferred = preferredSearchPath(
            environment: ProcessInfo.processInfo.environment,
            shim: xcrunShim,
            // SAFETY: CLI tool probes PATH and swiftly's directory for the swift driver to run
            isExecutable: { FileManager.default.isExecutableFile(atPath: $0) })
        else { return nil }
        setenv("PATH", preferred, 1)
        return preferred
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
