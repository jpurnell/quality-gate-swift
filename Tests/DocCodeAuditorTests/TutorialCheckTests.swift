import Foundation
import QualityGateCore
import Testing
@testable import DocCodeAuditor

/// The tutorial rules as the `doc-code` checker reports them: rule ids, severities, locations, coverage, and the switch that turns them off.
@Suite("Tutorial rules in the doc-code checker", .serialized)
struct TutorialCheckTests {

    private let tutorial = """
    @Tutorial(time: 5) {
        @Section(title: "The counter") {
            @Steps {
                @Step {
                    A count.
                    @Code(name: "Counter.swift", file: "step-1.swift")
                }
                @Step {
                    A way to change it.
                    @Code(name: "Counter.swift", file: "step-2.swift", previousFile: "step-1.swift")
                }
            }
        }
    }
    """
    private let good1 = "struct Counter { var count = 0 }\n"
    private let good2 = "struct Counter { var count = 0; mutating func increment() { count += 1 } }\n"

    /// A project (the shared stand-in package) with a tutorial and its resources added to its catalogue.
    private func project(resources: [String: String], tutorial text: String? = nil) throws -> URL {
        let root = try TemporaryProject.make()
        let catalogue = root.appendingPathComponent("Sources/Demo/Demo.docc")
        try (text ?? tutorial).write(to: catalogue.appendingPathComponent("Counter.tutorial"), atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: catalogue.appendingPathComponent("Resources"), withIntermediateDirectories: true)
        for (name, source) in resources {
            try source.write(to: catalogue.appendingPathComponent("Resources/\(name)"), atomically: true, encoding: .utf8)
        }
        return root
    }

    private func tutorialDiagnostics(in root: URL, configuration: Configuration = Configuration()) throws -> [Diagnostic] {
        let catalogue = try #require(
            ArticleDiscovery.catalogues(projectRoot: root, configuration: configuration).first)
        var options = DocCodeAuditOptions()
        options.languageFlags = ["-swift-version", "6"]
        return DocCodeAuditor.auditTutorials(in: catalogue, options: options, configuration: configuration).diagnostics
    }

    @Test("A tutorial that builds yields a coverage note and nothing else")
    func passingIsQuiet() throws {
        let root = try project(resources: ["step-1.swift": good1, "step-2.swift": good2])
        defer { try? FileManager.default.removeItem(at: root) }
        let diagnostics = try tutorialDiagnostics(in: root)
        #expect(diagnostics.map(\.severity) == [.note])
        #expect(diagnostics.first?.ruleId == "doc-code.tutorial-coverage")
        #expect(diagnostics.first?.message == "2 @Code directive(s), 2 code file(s) compiled.")
    }

    @Test("A code file that does not build is an error at the @Code, in the tutorial, with the rule that names it")
    func doesNotBuild() throws {
        let root = try project(resources: ["step-1.swift": good1, "step-2.swift": "let n: Int = \"x\"\n"])
        defer { try? FileManager.default.removeItem(at: root) }
        let errors = try tutorialDiagnostics(in: root).filter { $0.severity == .error }
        let error = try #require(errors.first)
        #expect(errors.count == 1)
        #expect(error.ruleId == "doc-code.tutorial-does-not-build")
        #expect(error.filePath?.hasSuffix("Counter.tutorial") == true)
        #expect(error.lineNumber == 10)   // the second @Code, counting the fixture's lines
        #expect(error.message.contains("step-2.swift, line 1"))
    }

    @Test("A missing file, a wrong previousFile and an unreadable @Code each have their own rule")
    func otherRules() throws {
        let broken = """
        @Step {
            @Code(name: "A.swift", file: "gone.swift")
            @Code(name: "A.swift", file: "step-1.swift", previousFile: "step-1.swift")
            @Code(name: "B.swift")
        }
        """
        let root = try project(resources: ["step-1.swift": good1], tutorial: broken)
        defer { try? FileManager.default.removeItem(at: root) }
        let rules = Set(try tutorialDiagnostics(in: root).compactMap(\.ruleId))
        #expect(rules.isSuperset(of: [
            "doc-code.tutorial-missing-resource", "doc-code.tutorial-previous-mismatch", "doc-code.tutorial-unparseable",
        ]))
    }

    @Test("A Swift file that no step names is a warning, not an error")
    func unreferenced() throws {
        let root = try project(resources: ["step-1.swift": good1, "step-2.swift": good2, "leftover.swift": good1])
        defer { try? FileManager.default.removeItem(at: root) }
        let leftover = try #require(try tutorialDiagnostics(in: root).first { $0.ruleId == "doc-code.tutorial-unreferenced-resource" })
        #expect(leftover.severity == .warning)
        #expect(leftover.filePath?.hasSuffix("leftover.swift") == true)
    }

    @Test("A catalogue with no tutorial yields no tutorial diagnostics")
    func noTutorials() throws {
        let root = try TemporaryProject.make()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(try tutorialDiagnostics(in: root).isEmpty)
    }

    // MARK: - Through the whole checker

    @Test("The doc-code checker, run on a project, reports a broken tutorial")
    func throughTheChecker() async throws {
        let root = try project(resources: ["step-1.swift": good1, "step-2.swift": "let n: Int = \"x\"\n"])
        defer { try? FileManager.default.removeItem(at: root) }
        let result = try await DocCodeAuditor().check(projectRoot: root, configuration: Configuration())
        #expect(result.status == .failed)
        #expect(result.diagnostics.contains { $0.ruleId == "doc-code.tutorial-does-not-build" })
        #expect(result.diagnostics.contains { $0.ruleId == "doc-code.tutorial-coverage" })
    }

    @Test("With docCode.tutorials off, tutorials are not read, and the run says so")
    func switchedOff() async throws {
        let root = try project(resources: ["step-1.swift": good1, "step-2.swift": "let n: Int = \"x\"\n"])
        defer { try? FileManager.default.removeItem(at: root) }
        var configuration = Configuration()
        configuration.docCode.tutorials = false
        let result = try await DocCodeAuditor().check(projectRoot: root, configuration: configuration)
        #expect(!result.diagnostics.contains { $0.ruleId == "doc-code.tutorial-does-not-build" })
        let note = try #require(result.diagnostics.first { $0.ruleId == "doc-code.tutorial-coverage" })
        #expect(note.message.contains("docCode.tutorials is off"))
    }

    // MARK: - Configuration

    @Test("docCode.tutorials is on unless the file says otherwise")
    func configurationDefault() throws {
        #expect(DocCodeConfig().tutorials)
        let on = try JSONDecoder().decode(DocCodeConfig.self, from: Data("{}".utf8))
        let off = try JSONDecoder().decode(DocCodeConfig.self, from: Data(#"{"tutorials": false}"#.utf8))
        #expect(on.tutorials)
        #expect(!off.tutorials)
    }
}
