import Foundation
import IndexStoreInfra
import QualityGateCore

/// Reports classical and broken cryptography that no inventory entry accounts for.
///
/// The uses are found by syntax, in non-test code. The exceptions are read from
/// `cryptography-inventory.json` at the project root: an exception is data, with an owner and a
/// `reviewBy` date, and there is no comment that silences a finding.
///
/// Report-only: every finding is a note and the status is always passed, so this checker cannot
/// change whether a run passes.
///
/// ## Rules
///
/// | Rule ID | What it reports |
/// |---|---|
/// | `crypto-algorithm.classical-curve` | `P256.Signing`, `P256.KeyAgreement`, `Curve25519.Signing`, `Curve25519.KeyAgreement` |
/// | `crypto-algorithm.insecure-primitive` | Any member of `Insecure` |
/// | `crypto-algorithm.tls-classical-group` | A `curves` list naming `.x25519` or `.secp256r1` |
/// | `crypto-algorithm.tls-hybrid-missing` | A `curves` list without `.x25519_MLKEM768` |
/// | `crypto-algorithm.rsa-key-size` | A literal `_RSA` key size below 3072 bits |
/// | `crypto-algorithm.inventory-malformed` | An inventory file that could not be used, and why |
/// | `crypto-algorithm.coverage` | Files examined, findings reported, findings covered |
public struct CryptoAlgorithmChecker: QualityChecker, Sendable {

    /// The checker identifier.
    public let id = "crypto-algorithm"

    /// The human-readable name.
    public let name = "Crypto Algorithm Checker"

    /// One sentence: what this checker finds. The README's description column.
    public let summary = "Advisory (never gates): 256-bit elliptic-curve use, `Insecure.*`, TLS `curves` without the post-quantum hybrid and `_RSA` keys under 3072 bits that `cryptography-inventory.json` does not cover"

    /// The README section this checker is documented under.
    public let category = CheckerCategory.safetySecurity

    /// What this checker's findings are about — see `CheckerKind`.
    public let kind = CheckerKind.code

    /// What this checker leaves behind — see `CheckerEffect`.
    public let effect = CheckerEffect.readOnly

    /// Parses source and reads one JSON file; runs nothing.
    public let executesProjectCode = false

    /// An inventory entry stops covering on its `reviewBy` date, so the findings depend on today.
    public var hermeticity: Hermeticity { .temporal }

    /// The current instant. Injected so a test can hold the date still.
    let now: @Sendable () -> Date

    /// Creates the checker, reading the system clock.
    public init() {
        self.init(now: { Date() })
    }

    /// Creates the checker with a clock of the caller's choosing.
    ///
    /// - Parameter now: Returns the instant the run should treat as the present.
    init(now: @escaping @Sendable () -> Date) {
        self.now = now
    }

    /// One Swift file handed to the engine.
    struct SourceFile: Sendable {
        /// Path relative to the project root, with `/` separators.
        let relativePath: String
        /// Path reported in diagnostics.
        let absolutePath: String
        /// The file's text.
        let source: String
    }

    /// Scans the project's Swift sources against its inventory.
    ///
    /// - Parameter configuration: Supplies the project root and exclude patterns.
    /// - Returns: A passed result carrying notes. Never failed, never warning.
    public func check(configuration: Configuration) async throws -> CheckResult {
        let start = ContinuousClock.now
        let root = configuration.resolvedProjectRoot
        let walk = SourceWalker.walk(under: root, excludePatterns: configuration.excludePatterns)
        let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"

        var files: [SourceFile] = []
        for path in walk.files {
            let relative = path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : path
            // Test code is never reported, so it is not read either.
            guard !Self.isTestCode(relative),
                  let source = SourceFileReader.read(path, checker: id) else { continue }
            files.append(SourceFile(relativePath: relative, absolutePath: path, source: source))
        }

        let diagnostics = Self.evaluate(
            files: files,
            inventory: InventoryState.load(projectRoot: root),
            inventoryPath: root.appendingPathComponent(CryptographyInventory.fileName).path,
            today: InventoryDate(utcDateOf: now()))
        // Always passed: this checker reports and does not judge.
        return CheckResult(
            checkerId: id, status: .passed, diagnostics: diagnostics, duration: ContinuousClock.now - start)
    }

    /// The findings for a set of files against an inventory. Pure over its arguments.
    ///
    /// - Parameters:
    ///   - files: Every Swift file the walk found, test code included; it is filtered here.
    ///   - inventory: What was found where the inventory should be.
    ///   - inventoryPath: The inventory's path, for the diagnostic about a file that cannot be used.
    ///   - today: The UTC date of the run.
    /// - Returns: Notes, in file then line order, with the coverage note last.
    static func evaluate(
        files: [SourceFile], inventory: InventoryState, inventoryPath: String, today: InventoryDate
    ) -> [Diagnostic] {
        var diagnostics: [Diagnostic] = []
        if case .malformed(let error) = inventory {
            diagnostics.append(Diagnostic(
                severity: .note,
                message: "\(CryptographyInventory.fileName) could not be used: \(error.reason). "
                    + "No finding is covered by it until it is corrected.",
                filePath: inventoryPath,
                ruleId: CryptoAlgorithmRule.inventoryMalformed))
        }

        var examined = 0
        var reported = 0
        var covered = 0
        for file in files.sorted(by: { $0.relativePath < $1.relativePath }) where !isTestCode(file.relativePath) {
            examined += 1
            let sites = CryptoSiteScanner.scan(source: file.source)
            guard !sites.isEmpty else { continue }
            guard let uncovered = uncoveredClause(for: file.relativePath, inventory: inventory, today: today) else {
                covered += sites.count
                continue
            }
            reported += sites.count
            for site in sites {
                diagnostics.append(Diagnostic(
                    severity: .note,
                    message: "\(description(of: site)), and \(uncovered).",
                    filePath: file.absolutePath,
                    lineNumber: site.line,
                    columnNumber: site.column,
                    ruleId: site.rule,
                    suggestedFix: "\(remedy(for: site)), or record the exception in "
                        + "\(CryptographyInventory.fileName) with an owner and a reviewBy date."))
            }
        }

        if reported + covered > 0 {
            let noun = examined == 1 ? "Swift file" : "Swift files"
            diagnostics.append(Diagnostic(
                severity: .note,
                message: "\(examined) \(noun) examined outside test code: \(reported) reported, "
                    + "\(covered) covered by \(CryptographyInventory.fileName). "
                    + "Report-only: these are notes and do not fail the gate.",
                ruleId: CryptoAlgorithmRule.coverage))
        }
        return diagnostics
    }

    /// Why the inventory does not cover a file, or `nil` when it does.
    private static func uncoveredClause(
        for relativePath: String, inventory: InventoryState, today: InventoryDate
    ) -> String? {
        let fileName = CryptographyInventory.fileName
        switch inventory {
        case .missing:
            return "there is no \(fileName) at the project root to record an exception for it"
        case .malformed:
            return "\(fileName) could not be used (see \(CryptoAlgorithmRule.inventoryMalformed)), "
                + "so no exception is recorded for it"
        case .loaded(let loaded):
            switch loaded.coverage(of: relativePath, on: today) {
            case .covered:
                return nil
            case .unmatched:
                return "no \(fileName) entry's sourcePatterns match this file"
            case .expired(let lapsed):
                let entries = lapsed
                    .map { "inventory entry '\($0.id)' matches this file but its reviewBy date \($0.reviewBy) has passed" }
                    .joined(separator: "; ")
                return "\(entries) (today is \(today.text) UTC), so it no longer covers this use"
            }
        }
    }

    /// What to do about a site, as the opening of its suggested fix.
    private static func remedy(for site: CryptoSite) -> String {
        switch site.rule {
        case CryptoAlgorithmRule.insecurePrimitive:
            return "Use SHA-256 or stronger"
        case CryptoAlgorithmRule.tlsClassicalGroup, CryptoAlgorithmRule.tlsHybridMissing:
            return "List `.\(CryptoSiteScanner.hybridGroup)` and drop the 256-bit-class groups"
        case CryptoAlgorithmRule.rsaKeySize:
            return "Use \(CryptoSiteScanner.minimumRSABits) bits or more, or a post-quantum algorithm"
        case CryptoAlgorithmRule.classicalCurve where CryptoSiteScanner.isFenced(subject: site.subject):
            return "Move to a post-quantum or hybrid algorithm when the counterparty accepts one"
        default:
            return "Move to a post-quantum or hybrid algorithm"
        }
    }

    /// What a site is, as the opening of its message.
    private static func description(of site: CryptoSite) -> String {
        switch site.rule {
        case CryptoAlgorithmRule.classicalCurve where CryptoSiteScanner.isFenced(subject: site.subject):
            return "`\(site.subject)` is SwiftSigning's fenced ES256, ECDSA over P-256, offered for the "
                + "case where a counterparty dictates it and accepts nothing else: classical 256-bit "
                + "elliptic-curve cryptography all the same, so this use needs an inventory entry with a "
                + "review date"
        case CryptoAlgorithmRule.classicalCurve:
            return "`\(site.subject)` is classical 256-bit-class elliptic-curve cryptography, "
                + "which a quantum computer large enough to run Shor's algorithm breaks"
        case CryptoAlgorithmRule.insecurePrimitive:
            return "`\(site.subject)` is a broken primitive, kept by the library only for compatibility"
        case CryptoAlgorithmRule.tlsClassicalGroup:
            return "TLS `curves` lists `\(site.subject)`, a classical key-exchange group with no "
                + "post-quantum component"
        case CryptoAlgorithmRule.tlsHybridMissing:
            return "TLS `curves` omits the hybrid group `\(site.subject)`, so no handshake under this "
                + "configuration has post-quantum key exchange"
        default:
            return "`_RSA` key size \(site.subject) is below the \(CryptoSiteScanner.minimumRSABits)-bit minimum"
        }
    }

    /// Whether a path is test code, which is never reported.
    ///
    /// - Parameter relativePath: A path relative to the project root.
    /// - Returns: `true` when any directory on the path is `Tests` or ends in `Tests`.
    static func isTestCode(_ relativePath: String) -> Bool {
        relativePath.split(separator: "/").dropLast().contains { $0.hasSuffix("Tests") }
    }
}
