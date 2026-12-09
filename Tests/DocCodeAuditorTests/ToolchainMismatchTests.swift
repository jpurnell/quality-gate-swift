import QualityGateCore
import Testing
@testable import DocCodeAuditor

/// A module built by one compiler and read by another is a fact about the machine, not
/// about the documentation.
///
/// On 2026-12-08 TextPackage and comparison_package were built by swiftly's 6.4.3 while the checker
/// typechecked with Xcode's 6.4.2. Every article and every doc-comment fence stopped at
/// `compiled module was created by a different version of the compiler`, and each was
/// reported as an error *against the article* — twice, once as the barrier and once against
/// the `import` line. Nothing in any of those files was wrong.
@Suite("Toolchain mismatch reporting")
struct ToolchainMismatchTests {

    static let mismatch = """
        compiled module was created by a different version of the compiler '6.4.3.0.1'; \
        rebuild 'comparison_package' and try again: /p/.build/debug/Modules/comparison_package.swiftmodule
        """

    static let compiler = "/Applications/Xcode.app/usr/bin/swiftc (Apple Swift version 6.4.2)"

    private func article(barrier: String?) -> ArticleVerdict {
        ArticleVerdict(
            articlePath: "/p/Sources/comparison_package/comparison_package.docc/Guide.md",
            fencesFound: 3, fencesChecked: 3, fencesExempt: 0, exemptFenceLines: [],
            collisions: [],
            compileErrors: barrier.map { [ArticleVerdict.CompileError(articleLine: 4, message: $0)] } ?? [],
            barrier: barrier)
    }

    // MARK: - doc-code

    @Test("A mismatched article is reported as tooling, not against the article")
    func articleMismatchIsTooling() throws {
        let diagnostics = DocCodeAuditor.diagnostics(
            for: article(barrier: Self.mismatch), compiler: { Self.compiler })

        #expect(!diagnostics.contains { $0.ruleId == "doc-code.barrier" })
        #expect(!diagnostics.contains { $0.ruleId == "doc-code.compile-error" })

        let tooling = diagnostics.filter { $0.ruleId == "doc-code.toolchain-mismatch" }
        #expect(tooling.count == 1)
        let finding = try #require(tooling.first)
        #expect(finding.severity == .warning)
        #expect(finding.filePath == nil, "a toolchain mismatch is not a finding against a file")
        #expect(finding.message.contains(Self.compiler), "the checker's compiler must be named")
        #expect(finding.message.contains("'6.4.3.0.1'"), "the module's compiler must be named")
    }

    /// The coverage note is kept: it is what says this article's fences were not analyzed.
    @Test("A mismatched article still reports its coverage")
    func articleMismatchKeepsCoverage() {
        let diagnostics = DocCodeAuditor.diagnostics(
            for: article(barrier: Self.mismatch), compiler: { Self.compiler })
        #expect(diagnostics.contains { $0.ruleId == "doc-code.coverage" })
    }

    /// Only a version mismatch is reclassified. A missing module is still the reader's
    /// problem: the article imports something its package does not provide.
    @Test("A barrier that is not a version mismatch is still reported against the article")
    func otherBarrierIsUnchanged() {
        var asked = false
        let diagnostics = DocCodeAuditor.diagnostics(
            for: article(barrier: "no such module 'Charts'"),
            compiler: { asked = true; return Self.compiler })

        #expect(diagnostics.contains { $0.ruleId == "doc-code.barrier" && $0.filePath != nil })
        #expect(!diagnostics.contains { $0.ruleId == "doc-code.toolchain-mismatch" })
        #expect(!asked, "naming the compiler spawns a process, so it is only done when reported")
    }

    @Test("A mismatched tutorial is reported as tooling, not against the tutorial")
    func tutorialMismatchIsTooling() {
        let verdict = TutorialVerdict(
            tutorialPath: "/p/Tutorial.tutorial", directives: 2, filesChecked: 1,
            problems: [TutorialProblem(
                kind: .doesNotBuild, line: 7, file: "step-1.swift", fileLine: 1,
                message: Self.mismatch)],
            barrier: Self.mismatch)

        let diagnostics = DocCodeAuditor.diagnostics(for: verdict, compiler: { Self.compiler })

        #expect(!diagnostics.contains { $0.ruleId == "doc-code.tutorial-barrier" })
        #expect(!diagnostics.contains { $0.filePath != nil && $0.severity == .error })
        #expect(diagnostics.contains {
            $0.ruleId == "doc-code.toolchain-mismatch" && $0.filePath == nil
        })
    }

    // MARK: - doc-comment-code

    @Test("A mismatched doc-comment fence is reported as tooling, not against the file")
    func fenceMismatchIsTooling() {
        let verdict = DocCommentFenceVerdict(
            filePath: "/p/Sources/comparison_package/Index.swift", fenceOpenLine: 12,
            declarationName: "Index",
            compileErrors: [DocCommentFenceVerdict.CompileError(fileLine: 13, message: Self.mismatch)],
            barrier: Self.mismatch)

        let diagnostics = DocCommentCodeAuditor.diagnostics(
            for: verdict, compiler: { Self.compiler })

        #expect(!diagnostics.contains { $0.ruleId == "doc-comment-code.barrier" })
        #expect(!diagnostics.contains { $0.ruleId == "doc-comment-code.compile-error" })
        #expect(diagnostics.contains {
            $0.ruleId == "doc-comment-code.toolchain-mismatch"
                && $0.filePath == nil && $0.severity == .warning
                && $0.message.contains(Self.compiler)
        })
    }

    // MARK: - Collapsing

    /// One mismatch stops every article in the catalogue. Thirty identical warnings would bury
    /// the one sentence the reader needs.
    @Test("Repeated mismatch reports collapse to one, other diagnostics untouched")
    func repeatsCollapse() {
        let one = DocCodeAuditor.diagnostics(
            for: article(barrier: Self.mismatch), compiler: { Self.compiler })
        let collapsed = ToolchainMismatch.collapse(one + one + one)

        #expect(collapsed.filter { $0.ruleId == "doc-code.toolchain-mismatch" }.count == 1)
        #expect(collapsed.filter { $0.ruleId == "doc-code.coverage" }.count == 3)
    }

    @Test("Mismatches naming different modules are each kept")
    func distinctMismatchesAreKept() {
        let other = Self.mismatch.replacingOccurrences(of: "comparison_package", with: "Lexicon")
        let collapsed = ToolchainMismatch.collapse(
            DocCodeAuditor.diagnostics(for: article(barrier: Self.mismatch), compiler: { Self.compiler })
                + DocCodeAuditor.diagnostics(for: article(barrier: other), compiler: { Self.compiler }))

        #expect(collapsed.filter { $0.ruleId == "doc-code.toolchain-mismatch" }.count == 2)
    }
}
