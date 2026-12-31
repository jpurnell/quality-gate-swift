import Foundation
import QualityGateCore
import QualityGateLogging

/// The process entry point: settles which toolchain this run uses, then hands over to the CLI.
///
/// The toolchain has to be settled before anything resolves a compiler — those answers are
/// cached for the life of the process — and before any child is started, because a child
/// inherits `PATH`. Doing it inside a command's `run()` would be too late for whichever
/// subcommand did not do it. See `SwiftExecutable` ("swiftly ahead of Xcode's shim").
@main
enum QualityGateEntry {
    private static let logger = Logger(subsystem: "com.quality-gate", category: "QualityGateEntry")

    static func main() async {
        if let adopted = SwiftExecutable.adoptPreferredSearchPath() {
            let swiftly = adopted.split(separator: ":").first.map(String.init) ?? adopted
            logger.info("PATH: \(swiftly, privacy: .public) put ahead of Xcode's swift shim for this run")
        }
        await QualityGateCLI.main()
    }
}
