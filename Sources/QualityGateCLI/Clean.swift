import ArgumentParser
import DiskCleaner
import Foundation

/// `quality-gate clean` — destructive maintenance, deliberately outside the gate.
///
/// Cleanup used to ride along as a `QualityChecker`, which put a tree-mutating tool
/// behind a protocol meant for read-only diagnosis; it once wiped the `.build/` index
/// store mid-run and fabricated a 61-error result for its peers. It is a verb, not a
/// check, and it lives here alongside `adopt` and `re-verify` for that reason.
struct Clean: AsyncParsableCommand {

    static let configuration = CommandConfiguration(
        commandName: "clean",
        abstract: "Remove build artifacts (.build, .docc-build) and optionally compact git history.",
        subcommands: [Sweep.self, Landed.self])

    @Flag(name: .long, help: "Also run `git gc --aggressive --prune=now`.")
    var gc: Bool = false

    // Spelled `--preview`, not `--dry-run`: the root command already declares
    // `--dry-run`, and ArgumentParser binds parent options ahead of a subcommand's, so a
    // flag by that name here is silently shadowed and stays false. `--dry-run` is still
    // honored — see `DiskCleaner.wantsPreview(previewFlag:arguments:)` — because typing
    // it and getting a deletion is exactly the accident this command must not have.
    @Flag(name: .customLong("preview"), help: "Report what would be removed without deleting anything. `--dry-run` works too.")
    var preview: Bool = false

    func run() async throws {
        let dryRun = DiskCleaner.wantsPreview(
            previewFlag: preview, arguments: CommandLine.arguments)
        let summary = DiskCleaner().clean(dryRun: dryRun, runGitGC: gc)

        if dryRun {
            print("🔍 Preview — nothing was removed.")
        }
        for message in summary.messages {
            print("   \(message)")
        }
        for warning in summary.warnings {
            print("⚠️  \(warning)")
        }
    }
}

extension Clean {

    /// `clean sweep`: idle build output under one or more directories. Previews unless told to apply.
    struct Sweep: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "sweep",
            abstract: "Remove build output that has been idle, across many projects. Previews unless --apply.")

        @Option(name: .long, parsing: .singleValue, help: "A directory to search. May be repeated.")
        var root: [String] = []

        @Option(name: .customLong("idle-days"), help: "Remove output of a project unchanged for this many days.")
        var idleDays: Double = 3

        @Option(name: .customLong("ceiling-gb"), help: "Also remove the oldest output while the total exceeds this. Off by default.")
        var ceilingGB: Double?

        @Option(name: .customLong("derived-data"), help: "A directory whose children are each build output, such as Xcode's DerivedData.")
        var derivedData: String?

        @Flag(name: .long, help: "Delete. Without it nothing is removed.")
        var apply: Bool = false

        func validate() throws {
            guard !root.isEmpty || derivedData != nil else { throw ValidationError("Give at least one --root.") }
            guard idleDays.isFinite, idleDays >= 0 else { throw ValidationError("--idle-days must be zero or more.") }
            if let ceilingGB, !(ceilingGB.isFinite && ceilingGB >= 0 && ceilingGB <= 1_000_000) {
                throw ValidationError("--ceiling-gb must be between 0 and 1000000.")
            }
        }

        func run() async throws {
            let applying = CleanupFlags.shouldApply(apply: apply, arguments: CommandLine.arguments)
            let sweep = BuildSweep(
                options: .init(
                    roots: root, idleDays: idleDays,
                    ceilingBytes: ceilingGB.map { Int64($0 * 1_073_741_824) }, derivedData: derivedData),
                now: Date())
            let items = sweep.plan()
            var freed: Int64 = 0
            var failures = 0
            if applying {
                for result in sweep.apply(items) {
                    switch result.outcome {
                    case .removed:
                        freed += result.item.bytes
                        print("removed     \(Clean.size(result.item.bytes))  \(result.item.path)")
                    case .kept(let reason):
                        print("kept        \(Clean.size(result.item.bytes))  \(result.item.path) (\(reason.rawValue))")
                    case .failed(let why):
                        failures += 1
                        print("FAILED      \(result.item.path): \(why)")
                    }
                }
            }
            var recent = 0
            for item in items {
                switch item.decision {
                case .remove(let reason):
                    guard !applying else { continue }
                    freed += item.bytes
                    print("would remove  \(Clean.size(item.bytes))  \(item.path) (\(reason.rawValue))")
                case .keep(.recent):
                    recent += 1
                case .keep(let reason):
                    print("keep          \(Clean.size(item.bytes))  \(item.path) (\(reason.rawValue))")
                }
            }
            let total = items.reduce(Int64(0)) { $0 + $1.bytes }
            print("Found \(Clean.size(total)) in \(items.count) directories; \(recent) kept as recent.")
            print(applying ? "Freed \(Clean.size(freed))." : "Would free \(Clean.size(freed)). Nothing was removed; add --apply.")
            if failures > 0 { throw ExitCode.failure }
        }
    }

    /// `clean landed`: worktrees and branches whose work is on the default branch.
    struct Landed: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "landed",
            abstract: "Remove worktrees and branches whose work has landed. Previews unless --apply.")

        @Option(name: .long, help: "Run in every repository directly below this directory instead of the current one.")
        var root: String?

        @Flag(name: .long, help: "Also delete landed branches on origin.")
        var remote: Bool = false

        @Flag(name: .long, help: "Also delete the main checkout's .build.")
        var build: Bool = false

        @Flag(name: .long, help: "Delete. Without it nothing is removed.")
        var apply: Bool = false

        func run() async throws {
            let applying = CleanupFlags.shouldApply(apply: apply, arguments: CommandLine.arguments)
            let repositories = root.map { LandedWork.repositories(under: $0) }
                ?? [FileManager.default.currentDirectoryPath]
            var failures = 0
            for repository in repositories {
                let work = LandedWork(repository: repository, includeRemote: remote, includeBuild: build)
                let items = work.plan()
                if applying {
                    failures += Self.applyPlan(items, with: work)
                } else {
                    Self.previewPlan(items)
                }
            }
            if !applying { print("Nothing was removed; add --apply.") }
            if failures > 0 { throw ExitCode.failure }
        }

        /// Removes what `work` planned, printing each kept and removed item.
        ///
        /// - Returns: The number of removals that failed.
        private static func applyPlan(_ items: [CleanupItem], with work: LandedWork) -> Int {
            var failures = 0
            for item in items { if case .keep(let reason) = item.decision { print("keep     \(Clean.describe(item)) (\(reason.rawValue))") } }
            for result in work.apply(items) {
                if let failure = result.failure {
                    failures += 1
                    print("FAILED   \(Clean.describe(result.item)): \(failure)")
                } else {
                    print("removed  \(Clean.describe(result.item))")
                }
            }
            return failures
        }

        /// Prints what `--apply` would remove and keep, removing nothing.
        private static func previewPlan(_ items: [CleanupItem]) {
            for item in items {
                switch item.decision {
                case .remove: print("would remove  \(Clean.describe(item))")
                case .keep(let reason): print("keep          \(Clean.describe(item)) (\(reason.rawValue))")
                }
            }
        }
    }

    /// A byte count for a person.
    static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    /// One line naming an item.
    static func describe(_ item: CleanupItem) -> String {
        switch item.kind {
        case .worktree: return "worktree \(item.path)"
        case .branch: return "branch \(item.branch ?? "") in \(item.path)"
        case .remoteBranch: return "origin branch \(item.branch ?? "") in \(item.path)"
        case .buildOutput: return "build \(item.path)"
        case .staleRecords: return "stale worktree records in \(item.path)"
        case .repository: return "repository \(item.path)"
        }
    }
}
