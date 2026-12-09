import Foundation
import QualityGateCore
import QualityGateLogging

/// The flags the active toolchain needs in order to typecheck a documentation block the
/// same way the package's own build would.
///
/// Probed once and reused. Every entry here exists because its absence produced a
/// *documentation* finding for a *tooling* fact — the failure mode worth designing against,
/// because the natural response is to mark the block illustrative and the workaround then
/// looks exactly like compliance.
public enum Toolchain {

    private static let logger = Logger(subsystem: "com.quality-gate", category: "DocCodeAuditor")

    /// The probe's result, computed lazily by the runtime's own thread-safe global
    /// initialisation, so concurrent article audits share it without coordination and
    /// without spawning `xcrun` once per article.
    private static let cached: [String] = probe()

    /// SDK, platform frameworks and macro plugin path for the active toolchain.
    public static func flags() -> [String] { cached }

    /// Where `xcrun` lives on a Mac, and the reason this type needs a fallback at all.
    private static let xcrunPath = "/usr/bin/xcrun"

    /// The executable that compiles a documentation block, and whatever has to precede the
    /// real arguments.
    ///
    /// A type rather than a bare path because the last resort is `xcrun swiftc`, where the
    /// compiler is an *argument* and not the executable. Callers compose through
    /// ``arguments(_:)`` so they never have to know which of the two they got.
    public struct Compiler: Equatable, Sendable {

        /// The program to spawn.
        public let executable: String

        /// Arguments that must come before the caller's own, empty for a direct compiler.
        public let prefixArguments: [String]

        /// Creates a compiler invocation.
        ///
        /// - Parameters:
        ///   - executable: The program to spawn.
        ///   - prefixArguments: Arguments that must precede the caller's own, empty when
        ///     `executable` is the compiler itself.
        public init(executable: String, prefixArguments: [String]) {
            self.executable = executable
            self.prefixArguments = prefixArguments
        }

        /// `tail` placed after whatever the executable requires in front of it.
        public func arguments(_ tail: [String]) -> [String] { prefixArguments + tail }

        /// The `usr` directory this compiler belongs to, or `nil` when it is not derivable.
        ///
        /// `nil` for the `xcrun` fallback: two levels above `/usr/bin/xcrun` is `/usr`, which
        /// is a real directory and the wrong answer — it holds none of the plugin or manifest
        /// directories, so deriving flags from it would quietly produce an incomplete compile.
        var toolchainRoot: URL? {
            guard prefixArguments.isEmpty else { return nil }
            return URL(fileURLWithPath: executable)
                .deletingLastPathComponent()      // …/usr/bin
                .deletingLastPathComponent()      // …/usr
        }
    }

    /// Resolved once, for the same reason the flags are.
    private static let cachedCompiler: Compiler? = resolveCompiler(
        onPath: {
            swiftcOnPath(
                path: ProcessInfo.processInfo.environment["PATH"],
                // SAFETY: CLI tool probes PATH for the compiler the build itself resolves
                isExecutable: { FileManager.default.isExecutableFile(atPath: $0) },
                isToolchainRoot: { hasToolchainLayout(usr: $0) },
                forwardedToolchain: { forwardedToolchain(of: $0) })
        },
        xcrunFindsSwiftc: { run(["-f", "swiftc"]) },
        // SAFETY: CLI tool probes for Darwin's own developer-tools shim
        xcrunExists: { FileManager.default.isExecutableFile(atPath: xcrunPath) })

    /// The compiler to invoke, or `nil` when this machine has none that can be found.
    ///
    /// `nil` is a reportable state, not a failure to paper over: a checker that cannot find a
    /// compiler has not examined anything, and must say so rather than emit the compiler's
    /// absence as a finding against the file it was about to read.
    public static func compiler() -> Compiler? { cachedCompiler }

    /// Chooses the compiler to invoke from three probes, in order of authority.
    ///
    /// The order matters and is the same one ``swiftcOnPath(path:isExecutable:isToolchainRoot:)``
    /// documents: the compiler that built the module a block imports is the one `swift build`
    /// resolved, which is the one on `PATH`. `xcrun` answers second because on a stock Mac it
    /// is the only one that answers at all.
    ///
    /// The third branch exists so Darwin behaviour is a superset of what it replaced: the code
    /// this supersedes ran `xcrun swiftc` unconditionally, and a transient failure of
    /// `xcrun -f swiftc` should not turn a machine that could compile into one that cannot.
    /// Off Darwin there is no third branch to take, which is the whole point — a hardcoded
    /// `/usr/bin/xcrun` there is not a fallback, it is a guaranteed failure reported against
    /// the documentation.
    ///
    /// - Parameters:
    ///   - onPath: Answers with a real toolchain's `swiftc` from `PATH`, or `nil`.
    ///   - xcrunFindsSwiftc: Answers with `xcrun -f swiftc`, or `nil`.
    ///   - xcrunExists: Answers whether `xcrun` itself is present and executable.
    /// - Returns: The compiler to invoke, or `nil` when none of the three answered.
    static func resolveCompiler(
        onPath: () -> String?,
        xcrunFindsSwiftc: () -> String?,
        xcrunExists: () -> Bool
    ) -> Compiler? {
        if let direct = onPath() ?? xcrunFindsSwiftc() {
            return Compiler(executable: direct, prefixArguments: [])
        }
        guard xcrunExists() else { return nil }
        return Compiler(executable: xcrunPath, prefixArguments: ["swiftc"])
    }

    /// The platform's Developer frameworks directory, or `nil` when the probe found none.
    ///
    /// Recovered from the probed flags rather than probed a second time, so the path an
    /// article is *linked* against is by construction the same one it was *typechecked*
    /// against. Rung 1 needs it as `-F`; rung 2 needs the same directory again as an
    /// `-rpath`, because `Testing.framework` is loaded by name at launch and a program that
    /// typechecks against a framework it cannot find at run time dies with
    /// `Library not loaded` — a tooling fact that looks exactly like a documentation defect.
    public static func platformFrameworkPath() -> String? {
        guard let index = cached.firstIndex(of: "-F"), index + 1 < cached.count else { return nil }
        return cached[index + 1]
    }

    /// Probes `xcrun` for the paths this checker needs.
    static func probe() -> [String] {
        var flags: [String] = []

        if let sdk = run(["--show-sdk-path"]) {
            flags += ["-sdk", sdk]
        }

        // swift-testing lives in the platform's Developer frameworks, and its `@Test` and
        // `#expect` macros need the host plugin. Without both, every testing block fails —
        // first `no such module 'Testing'`, then a missing `TestingMacros` implementation —
        // and neither is a defect in the documentation.
        if let platform = run(["--show-sdk-platform-path"]) {
            let frameworks = platform + "/Developer/Library/Frameworks"
            // SAFETY: CLI tool probes the toolchain's own framework directory
            if FileManager.default.fileExists(atPath: frameworks) {
                flags += ["-F", frameworks]
            }
        }

        // Derived from the compiler that will actually run, not probed a second time. When
        // those two disagree a block is typechecked with another toolchain's plugins, and the
        // diagnostic for that is `no such module` — a tooling fact wearing a documentation
        // defect's clothes, which is the failure this whole type exists to prevent.
        if let usr = cachedCompiler?.toolchainRoot {

            // Two layouts, because the macro plugins do not live in the same place on every
            // platform. An Xcode toolchain nests them under `plugins/testing`; a swift.org
            // Linux toolchain puts them directly in `plugins`. Probing only the first meant
            // `-plugin-path` was silently omitted on Linux — and silently is the problem:
            // every fence using a Swift Testing macro then fails to expand, `doc-claims`
            // cannot compile the assertions it injects, and the checker reports no claims
            // rather than reporting that it could not check them. Measured in CI: the
            // container has `/usr/lib/swift/pm/ManifestAPI` but no `host/plugins/testing`.
            //
            // Both are added when both exist. A path that is not there contributes nothing,
            // and the compiler ignores a `-plugin-path` it finds no plugins in.
            for candidate in ["lib/swift/host/plugins/testing", "lib/swift/host/plugins"] {
                let plugins = usr.appendingPathComponent(candidate).path
                // SAFETY: CLI tool probes the toolchain's own plugin directory
                if FileManager.default.fileExists(atPath: plugins) {
                    flags += ["-plugin-path", plugins]
                }
            }

            // `PackageDescription` ships beside the toolchain rather than in the SDK, so it
            // is on no target's module search path. Without this, every documented
            // `Package.swift` excerpt fails — and the natural response is to mark those
            // blocks illustrative, which is a false clean: the gate would have manufactured
            // an exemption for a manifest snippet it simply could not reach.
            let manifestAPI = usr.appendingPathComponent("lib/swift/pm/ManifestAPI").path
            // SAFETY: CLI tool probes the toolchain's own manifest API directory
            if FileManager.default.fileExists(atPath: manifestAPI) {
                flags += ["-I", manifestAPI]
            }
        }

        return flags
    }

    /// The `swiftc` on `PATH`, or `nil` when there is none.
    ///
    /// Preferred over `xcrun -f swiftc`, because those two can be *different compilers*.
    /// `xcrun` answers with Xcode's toolchain; a CI job that installs its own puts that one on
    /// `PATH` and leaves Xcode's where `xcrun` finds it. The module this checker imports is
    /// whatever `swift build` produced, and `swift build` resolves through `PATH` — so the
    /// plugin and manifest directories have to be read from the same place, or a block is
    /// typechecked by a compiler that cannot load the module it imports. That failure arrives
    /// as `no such module`, indistinguishable from a documentation defect.
    ///
    /// `xcrun` remains the fallback: a `PATH` without `swiftc` is the normal shape on a machine
    /// where only Xcode provides one.
    ///
    /// Being executable is not enough to be used as it is. A *shim* — an executable whose own
    /// `usr` is not a toolchain — forwards to a compiler somewhere else, and the flags this
    /// type derives (`-plugin-path`, `-I <ManifestAPI>`) have to come from *that* compiler's
    /// `usr`, not the shim's. Two shims are common:
    ///
    /// - swiftly installs `~/.swiftly/bin/swiftc` and puts it first on `PATH`; `~/.swiftly/usr`
    ///   does not exist. Skipping it fell through to `xcrun`, which answered with Xcode's
    ///   compiler while `swift build` had used swiftly's — so every documentation compile
    ///   stopped at `compiled module was created by a different version of the compiler`,
    ///   reported against the article.
    /// - `/usr/bin/swiftc` is Xcode's `xcrun` shim, present on every Mac.
    ///
    /// A shim is therefore asked where it forwards (`forwardedToolchain`), and the `swiftc` in
    /// the toolchain it names is used when that `usr` has the toolchain layout. A shim that
    /// cannot say, or that names something that is not a toolchain, is skipped as before, and
    /// a `PATH` offering nothing usable resolves to `nil` so `xcrun` still answers.
    ///
    /// Resolving `/usr/bin/swiftc` yields Xcode's selected toolchain (honouring `TOOLCHAINS`
    /// and `DEVELOPER_DIR`, as `xcrun` does). That is deliberately what it now resolves to
    /// when `/usr/bin` comes before any other toolchain on `PATH`, because it is also what
    /// `swift build` runs in that case: `/usr/bin/swift` is the same kind of shim and
    /// forwards to the same toolchain. Skipping it in favour of a toolchain later on `PATH`
    /// — the earlier behaviour — chose a compiler the build had not used.
    ///
    /// The ordering rule is unchanged: the first entry on `PATH` that yields a real
    /// toolchain wins, shim or not.
    ///
    /// - Parameters:
    ///   - path: A colon-separated `PATH`, or `nil` when the variable is unset.
    ///   - isExecutable: Answers whether a candidate path is an executable file.
    ///   - isToolchainRoot: Answers whether a candidate's `usr` directory is a toolchain,
    ///     holding the plugin or manifest directories this checker came for.
    ///   - forwardedToolchain: Answers, for an executable `swiftc` whose own `usr` is not a
    ///     toolchain, the `usr` of the toolchain it forwards to, or `nil`. Asked only of
    ///     shims, because answering costs a process spawn.
    /// - Returns: The first `swiftc` on `path` that is, or forwards to, a real toolchain's
    ///   executable `swiftc`, or `nil` when there is none.
    static func swiftcOnPath(
        path: String?,
        isExecutable: (String) -> Bool,
        isToolchainRoot: (String) -> Bool,
        forwardedToolchain: (String) -> String? = { _ in nil }
    ) -> String? {
        for candidate in SwiftExecutable.candidates(named: "swiftc", onPath: path) {
            guard isExecutable(candidate) else { continue }

            let usr = URL(fileURLWithPath: candidate)
                .deletingLastPathComponent()          // …/usr/bin
                .deletingLastPathComponent()          // …/usr
            if isToolchainRoot(usr.path) { return candidate }

            guard let forwarded = forwardedToolchain(candidate),
                  isToolchainRoot(forwarded) else { continue }
            let real = URL(fileURLWithPath: forwarded)
                .appendingPathComponent("bin")
                .appendingPathComponent("swiftc").path
            if isExecutable(real) { return real }
        }
        return nil
    }

    /// The `usr` of the toolchain a `swiftc` — usually a shim — actually runs, asked of the
    /// compiler itself through `-print-target-info`.
    ///
    /// Asking the shim rather than reading its configuration keeps this independent of how any
    /// particular shim chooses: swiftly's pins, `.swift-version` files and `xcrun`'s
    /// `TOOLCHAINS` are all applied by the program that knows them.
    ///
    /// - Parameter swiftc: An executable `swiftc`, shim or real.
    /// - Returns: The forwarded toolchain's `usr`, or `nil` when the probe fails or answers
    ///   with something unrecognisable.
    static func forwardedToolchain(of swiftc: String) -> String? {
        do {
            // SAFETY: subprocess asking a PATH-resolved compiler a fixed read-only query, under
            // a timeout because a shim may block resolving or downloading a toolchain
            let result = try ProcessRunner.run(
                swiftc, arguments: ["-print-target-info"], timeout: 60)
            guard result.exitCode == 0 else { return nil }
            return usr(fromTargetInfo: result.stdout)
        } catch {
            logger.warning("Could not ask \(swiftc, privacy: .public) for its toolchain: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// The toolchain `usr` named by `swiftc -print-target-info` output.
    ///
    /// Read from `paths.runtimeResourcePath`, which is `<usr>/lib/swift` for every toolchain
    /// layout this type supports. A path that does not end that way is rejected rather than
    /// walked up blindly: two levels above an unexpected layout is a real directory and the
    /// wrong answer.
    ///
    /// - Parameter json: The probe's standard output.
    /// - Returns: The `usr` directory, or `nil` when the output is not the expected shape.
    static func usr(fromTargetInfo json: String) -> String? {
        let parsed: Any
        do {
            parsed = try JSONSerialization.jsonObject(with: Data(json.utf8))
        } catch {
            logger.warning("A compiler's -print-target-info output was not JSON: \(error.localizedDescription, privacy: .public)")
            return nil
        }
        guard let object = parsed as? [String: Any],
              let paths = object["paths"] as? [String: Any],
              let resource = paths["runtimeResourcePath"] as? String else { return nil }

        let url = URL(fileURLWithPath: resource).standardizedFileURL
        guard url.lastPathComponent == "swift",
              url.deletingLastPathComponent().lastPathComponent == "lib" else { return nil }
        return url
            .deletingLastPathComponent()              // …/usr/lib
            .deletingLastPathComponent()              // …/usr
            .path
    }

    /// The resolved compiler, with its version, for a reader who has to act on a mismatch.
    ///
    /// Computed lazily and once: naming the version spawns the compiler, which only a
    /// mismatch report needs.
    private static let cachedCompilerDescription: String = describe(cachedCompiler)

    /// The compiler this checker typechecks with, as a reader would want it named: its path
    /// and the first line of its `--version`.
    public static func compilerDescription() -> String { cachedCompilerDescription }

    /// Names `compiler` by path and version.
    private static func describe(_ compiler: Compiler?) -> String {
        guard let compiler else { return "no Swift compiler" }
        let name = ([compiler.executable] + compiler.prefixArguments).joined(separator: " ")
        do {
            // SAFETY: subprocess asking the already-resolved compiler for its version
            let result = try ProcessRunner.run(
                compiler.executable, arguments: compiler.arguments(["--version"]),
                mergeStderr: true, timeout: 60)
            let version = result.stdout.lines
                .first { $0.contains("Swift version") }
                .map { $0.trimmingCharacters(in: .whitespaces) }
            guard let version else { return name }
            return "\(name) (\(version))"
        } catch {
            logger.warning("Could not ask \(name, privacy: .public) for its version: \(error.localizedDescription, privacy: .public)")
            return name
        }
    }

    /// Whether `usr` holds either directory this checker derives from a toolchain.
    ///
    /// An `or` rather than an `and`: a toolchain without `ManifestAPI` still supplies the
    /// testing plugins, and requiring both would reject it for the half it does have.
    private static func hasToolchainLayout(usr: String) -> Bool {
        let base = URL(fileURLWithPath: usr)
        // SAFETY: CLI tool probes a candidate toolchain's own directories
        return FileManager.default.fileExists(
            atPath: base.appendingPathComponent("lib/swift/host/plugins/testing").path)
            // SAFETY: CLI tool probes a candidate toolchain's own directories
            || FileManager.default.fileExists(
                atPath: base.appendingPathComponent("lib/swift/pm/ManifestAPI").path)
    }

    /// Runs `xcrun` with `arguments`, returning its trimmed output.
    ///
    /// Answers `nil` without spawning anything where `xcrun` does not exist, so a Linux run
    /// does not log a warning per probe about the absence of a tool that platform never had.
    private static func run(_ arguments: [String]) -> String? {
        // SAFETY: CLI tool probes for Darwin's own developer-tools shim
        guard FileManager.default.isExecutableFile(atPath: xcrunPath) else { return nil }

        // Through the kernel: `xcrun` can block indefinitely resolving a toolchain, and a query
        // for a compiler flag must not be able to hang the whole run.
        do {
            // SAFETY: subprocess with Darwin's fixed `xcrun` path and fixed query arguments
            let result = try ProcessRunner.run(
                xcrunPath, arguments: arguments, timeout: 60)
            guard result.exitCode == 0 else { return nil }
            let value = result.stdout
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? nil : value
        } catch {
            logger.warning("Could not probe the toolchain via xcrun \(arguments.joined(separator: " "), privacy: .public): \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }
}
