import Foundation
import Testing
@testable import UnreachableCodeAuditor
@testable import QualityGateCore

/// Cross-module dead-code tests powered by IndexStoreDB.
///
/// The auditor's `auditPackage(at:)` is responsible for ensuring the
/// fixture's index store is fresh (auto-build) — these tests do **not**
/// pre-build, so every run exercises `IndexStoreManager.ensureFresh`.
@Suite("UnreachableCodeAuditor cross-module", .serialized)
struct CrossModuleTests {

    private static let fixtureRoot: URL = {
        let here = URL(fileURLWithPath: #filePath)
        return here
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/CrossModuleFixture", isDirectory: true)
    }()

    private static let ruleId = "unreachable.cross_module.unreachable_from_entry"

    private func auditFixture() async throws -> CheckResult {
        let auditor = UnreachableCodeAuditor()
        return try await auditor.auditPackage(at: Self.fixtureRoot, configuration: Configuration())
    }

    private func flagged(_ result: CheckResult, name: String) -> Bool {
        result.diagnostics.contains { d in
            d.ruleId == Self.ruleId && (d.message.contains(name) == true)
        }
    }

    // MARK: - Positive cases (must be flagged)

    @Test("Flags unreferenced internal function across modules")
    func flagsDeadInternal() async throws {
        let result = try await auditFixture()
        #expect(flagged(result, name: "deadInternal"))
    }

    @Test("Flags unreferenced private function in executable target")
    func flagsDeadInExe() async throws {
        let result = try await auditFixture()
        #expect(flagged(result, name: "deadInExe"))
    }

    @Test("Flags head of dead call chain")
    func flagsDeadChain() async throws {
        let result = try await auditFixture()
        // v3.1 conservative filter: only the head of a dead chain (zero
        // incoming refs) is flagged. Catching every link of `A→B→C` would
        // require a complete call graph; the v3 BFS infrastructure is in
        // place for that, but the final filter still requires zero refs to
        // avoid false positives from incomplete edges.
        #expect(flagged(result, name: "deadChainA"))
    }

    @Test("Flags unmatched enum case")
    func flagsDeadEnumCase() async throws {
        let result = try await auditFixture()
        #expect(flagged(result, name: "deadCase"))
    }

    @Test("Reports exactly the fixture's dead declarations, at their sites")
    func reportsExactFindingSet() async throws {
        let result = try await auditFixture()
        // Pinned whole, not symbol by symbol: a change to how the call graph is built must
        // leave every finding — and its line — where it was, and add none.
        let findings = result.diagnostics
            .filter { $0.ruleId == Self.ruleId }
            .map { d in
                "\(URL(fileURLWithPath: d.filePath ?? "").lastPathComponent):\(d.lineNumber ?? 0) \(d.message)"
            }
        #expect(findings.sorted() == [
            "Chains.swift:6 Symbol 'deadChainA()' is unreachable from any entry point.",
            "Internals.swift:2 Symbol 'deadInternal()' is unreachable from any entry point.",
            "Status.swift:3 Symbol 'deadCase' is unreachable from any entry point.",
            "SwiftUIPatterns.swift:113 Symbol 'deadNearSwiftUI()' is unreachable from any entry point.",
            "main.swift:10 Symbol 'deadInExe()' is unreachable from any entry point.",
        ])
    }

    // MARK: - Negative cases (must NOT be flagged)

    @Test("Does not flag cross-module-referenced internal function")
    func keepsLiveInternal() async throws {
        let result = try await auditFixture()
        #expect(!flagged(result, name: "liveInternal"))
    }

    @Test("Does not flag any link of a live call chain")
    func keepsLiveChain() async throws {
        let result = try await auditFixture()
        #expect(!flagged(result, name: "liveChainX"))
        #expect(!flagged(result, name: "liveChainY"))
        #expect(!flagged(result, name: "liveChainZ"))
    }

    @Test("Does not flag enum case matched in a switch")
    func keepsUsedEnumCase() async throws {
        let result = try await auditFixture()
        #expect(!flagged(result, name: "usedCase"))
    }

    @Test("Does not flag public API of a library product")
    func keepsPublicLibraryAPI() async throws {
        let result = try await auditFixture()
        #expect(!flagged(result, name: "publicLibraryAPI"))
    }

    @Test("Does not flag cases of a public enum unreferenced in-package")
    func keepsPublicEnumCases() async throws {
        let result = try await auditFixture()
        // A public Codable enum's cases are library API — constructed and
        // switched on by downstream consumers (and Codable synthesis). The
        // index sees no in-package reference, but they must not be flagged.
        #expect(!flagged(result, name: "publicSignalAlpha"))
        #expect(!flagged(result, name: "publicSignalBeta"))
        #expect(!flagged(result, name: "publicSignalGamma"))
        #expect(!flagged(result, name: "publicSignalDelta"))
    }

    @Test("Does not flag a public protocol's property requirement")
    func keepsPublicProtocolRequirement() async throws {
        let result = try await auditFixture()
        // `publicSchemaVersion` is a requirement of a public protocol,
        // witnessed only by a conformer — it must not be flagged.
        #expect(!flagged(result, name: "publicSchemaVersion"))
    }

    @Test("Still flags a case of a non-public enum (no over-broadening)")
    func stillFlagsInternalEnumCase() async throws {
        let result = try await auditFixture()
        // Guard against the fix over-broadening: an internal enum's genuinely
        // unreferenced case must remain flagged.
        #expect(flagged(result, name: "deadCase"))
    }

    @Test("Does not flag protocol witness method")
    func keepsProtocolWitness() async throws {
        let result = try await auditFixture()
        // `greet()` on Hello is a witness — must be kept alive.
        #expect(!result.diagnostics.contains { d in
            d.ruleId == Self.ruleId &&
            (d.message.contains("greet") == true) &&
            (d.filePath?.contains("Witness.swift") == true)
        })
    }

    @Test("Does not flag @objc method")
    func keepsObjcMethod() async throws {
        let result = try await auditFixture()
        #expect(!flagged(result, name: "ping"))
    }

    @Test("Honors // LIVE: exemption comment")
    func honorsLiveExemption() async throws {
        let result = try await auditFixture()
        #expect(!flagged(result, name: "zombieButLive"))
    }

    @Test("Honors a trailing // LIVE: on an unused enum case")
    func honorsTrailingLiveOnEnumCase() async throws {
        let result = try await auditFixture()
        // `deadButLiveCase` is never matched/constructed but is marked `// LIVE:`
        // on its own declaration line — the exemption must be honored.
        #expect(!flagged(result, name: "deadButLiveCase"))
    }

    // The auto-build code path is exercised by every other test in this
    // suite (none of them pre-build the fixture), so a dedicated
    // delete-and-rebuild test would be redundant — and the SwiftPM
    // incremental cache makes it brittle to assert "this run rebuilt".

    // MARK: - vendorPaths / excludePatterns filtering

    @Test("Honors vendorPaths — drops cross-module findings in vendored files")
    func honorsVendorPathsCrossModule() async throws {
        let auditor = UnreachableCodeAuditor()
        // Vendor the file that defines `deadInternal`.
        let result = try await auditor.auditPackage(
            at: Self.fixtureRoot,
            configuration: Configuration(vendorPaths: ["Internals.swift"]))
        // The vendored file's dead symbol is no longer reported...
        #expect(!flagged(result, name: "deadInternal"))
        // ...but dead symbols in non-vendored files still are.
        #expect(flagged(result, name: "deadCase"))
    }
}
