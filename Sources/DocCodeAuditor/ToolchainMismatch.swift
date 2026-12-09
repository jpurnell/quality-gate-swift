import Foundation
import QualityGateCore

/// A documentation compile that stopped because the module it imports was built by another
/// compiler, reported as the tooling fact it is.
///
/// Before this, the barrier was an error against the article — reported twice, once as the
/// barrier and once against the `import` line — and its suggested fix was to resolve the
/// import. Nothing in the article was wrong, and the import was correct. On 2026-12-08 it
/// was every article and doc-comment fence in TextPackage and comparison_package: the packages were
/// built by swiftly's 6.4.3 and the checker had resolved Xcode's 6.4.2.
///
/// Which messages qualify is ``ArticleAuditor/isModuleLoadFailure(_:)``: both phrasings it
/// matches are compiler-version mismatches, and that list is where a new phrasing belongs.
enum ToolchainMismatch {

    /// Whether `barrier` is a compiler-version mismatch rather than a fact about the code.
    static func matches(_ barrier: String?) -> Bool {
        guard let barrier else { return false }
        return ArticleAuditor.isModuleLoadFailure(barrier)
    }

    /// The tooling diagnostic for a mismatch.
    ///
    /// A warning with no file, matching `module-unavailable`: like that one it describes the
    /// machine and the order things were built in, not the project, and a warning still
    /// reaches the summary line so the run does not read as a clean pass. The compiler's own
    /// message names the module's compiler; `compiler` names the checker's.
    ///
    /// - Parameters:
    ///   - barrier: The compiler's message.
    ///   - checkerId: The rule id prefix, such as `doc-code`.
    ///   - compiler: The compiler this checker typechecked with, named for the reader.
    static func diagnostic(barrier: String, checkerId: String, compiler: String) -> Diagnostic {
        Diagnostic(
            severity: .warning,
            message: """
                Documentation was not checked: the module it imports was built by a different \
                Swift compiler than the one this checker typechecks with (\(compiler)). The \
                compiler said: \(barrier). This is a toolchain mismatch, not a defect in the \
                documentation.
                """,
            ruleId: "\(checkerId).toolchain-mismatch",
            suggestedFix: """
                Build the package with the toolchain this checker resolves, or put the \
                toolchain that built it first on PATH. Both resolve from PATH, following a \
                shim such as swiftly's to the toolchain it runs. Do not mark blocks \
                illustrative: nothing in them was examined.
                """)
    }

    /// `diagnostics` with each distinct mismatch report kept once, everything else untouched.
    ///
    /// One mismatch stops every article in a catalogue, and the same sentence thirty times
    /// buries it. Reports naming different modules differ in the compiler's message and are
    /// each kept.
    static func collapse(_ diagnostics: [Diagnostic]) -> [Diagnostic] {
        var seen = Set<String>()
        return diagnostics.filter { diagnostic in
            guard let rule = diagnostic.ruleId, rule.hasSuffix(".toolchain-mismatch") else { return true }
            return seen.insert(rule + "\u{0}" + diagnostic.message).inserted
        }
    }
}
