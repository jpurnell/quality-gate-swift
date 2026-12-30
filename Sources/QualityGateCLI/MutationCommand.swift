import ArgumentParser
import Foundation
import MutationAuditor
import QualityGateLogging
import QualityGateCore
import ReleaseReadinessAuditor

/// `quality-gate mutation`: run the mutation checker on named files, modules or a fix commit, or acknowledge an
/// equivalent mutant. `quality-gate --check mutation` runs the same checker on the configured scope.
struct MutationCommand: AsyncParsableCommand {

    static let configuration = CommandConfiguration(
        commandName: "mutation",
        abstract: "Find faults the tests do not notice: surviving mutants, and fix commits whose tests pass on the code they fixed.",
        discussion: """
            Mutants are applied to a scratch clone under .build/gate-mutation, never to the working tree. A first pass \
            runs every covered mutant however long it takes; later passes reuse verdicts for unchanged code and tests, \
            and time out each mutant at the mean plus three standard deviations of recent ones.
            """,
        subcommands: [Run.self, Acknowledge.self],
        defaultSubcommand: Run.self)

    struct Run: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "run", abstract: "Run mutants or replay fix commits.")

        @Option(name: .long, help: "A source file to mutate (repeatable).")
        var file: [String] = []

        @Option(name: .long, help: "A module whose Sources/<module>/ files to mutate (repeatable).")
        var module: [String] = []

        @Flag(name: .long, help: "Mutate every source file, not only changed ones.")
        var all: Bool = false

        @Option(name: .long, help: "Replay the fix: commits in this range (A..B) or this one commit against their parents.")
        var regression: String?

        @Flag(name: .long, help: "Print the JSON report instead of diagnostics.")
        var json: Bool = false

        @Flag(name: .long, help: "Exit non-zero when anything is reported as a warning.")
        var strict: Bool = false

        @Option(name: .long, help: "Path to the configuration file.")
        var config: String = ".quality-gate.yml"

        func run() async throws {
            var configuration = FileManager.default.fileExists(atPath: config) ? try Configuration.load(from: config) : Configuration()
            let target: MutationAuditor.Target
            if let regression {
                target = .regression(regression)
            } else if !file.isEmpty {
                target = .files(file)
            } else if !module.isEmpty {
                target = .modules(module)
            } else {
                if all { configuration.mutation.scope = "all" }
                target = .configured
            }
            let result = try await MutationAuditor(target: target).check(configuration: configuration)
            if json {
                let path = ScratchClone.workDirectory(root: FileManager.default.currentDirectoryPath) + "/report.json"
                if regression == nil, let data = FileManager.default.contents(atPath: path) {
                    print(String(decoding: data, as: UTF8.self))
                } else {
                    print(Self.render(result.diagnostics))
                }
            } else {
                print(Self.render(result.diagnostics))
            }
            if strict, result.status != .passed { throw ExitCode(1) }
        }

        /// `file:line:col: severity: [rule] message`, the form Xcode and terminals make clickable.
        static func render(_ diagnostics: [Diagnostic]) -> String {
            diagnostics.map { diagnostic in
                let place = [diagnostic.filePath, diagnostic.lineNumber.map(String.init), diagnostic.columnNumber.map(String.init)]
                    .compactMap { $0 }.joined(separator: ":")
                let prefix = place.isEmpty ? "" : place + ": "
                return "\(prefix)\(diagnostic.severity.rawValue): [\(diagnostic.ruleId ?? "mutation")] \(diagnostic.message)"
            }.joined(separator: "\n")
        }
    }

    struct Acknowledge: AsyncParsableCommand {
        private static let logger = Logger(subsystem: "com.quality-gate", category: "MutationAcknowledge")

        static let configuration = CommandConfiguration(
            commandName: "acknowledge",
            abstract: "Record a surviving mutant as equivalent, bound to its file's current content (ADR-003).")

        @Argument(help: "The mutant id from the survivor's diagnostic (file:line:column:operator:replacement).")
        var mutant: String

        @Option(name: .long, help: "Why the change cannot alter observable behaviour (at least eight words).")
        var reason: String

        func run() async throws {
            let root = FileManager.default.currentDirectoryPath
            var ledger = EquivalenceLedger.load(root: root)
            do {
                try ledger.acknowledge(mutant: mutant, justification: reason, root: root)
                try ledger.save(root: root)
            } catch let refusal as EquivalenceLedger.Refusal {
                print("❌ Not acknowledged: \(refusal)")
                throw ExitCode(2)
            } catch {
                Self.logger.error("the equivalence ledger could not be written: \(error.localizedDescription, privacy: .public)")
                print("❌ Not acknowledged: \(EquivalenceLedger.fileName) could not be written.")
                throw ExitCode(2)
            }
            print("✓ Acknowledged in \(EquivalenceLedger.fileName). It expires when the file changes; commit the ledger with the code.")
        }
    }

    /// The commit ranges a push adds: `remote..local` per branch update, and `origin/HEAD..local` for a new branch.
    /// Deletions and tags add no commits of their own and are left out.
    static func ranges(pushing refs: [PushedRef]) -> [String] {
        refs.compactMap { ref in
            guard !ref.isDeletion, ref.tagName == nil else { return nil }
            let isNew = ref.remoteSHA.allSatisfy { $0 == "0" }
            return (isNew ? "origin/HEAD" : ref.remoteSHA) + ".." + ref.localSHA
        }
    }
}
