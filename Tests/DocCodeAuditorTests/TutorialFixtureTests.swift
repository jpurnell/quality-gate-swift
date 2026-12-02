import Foundation
import Testing
@testable import DocCodeAuditor

/// A DocC tutorial's code is not in fences: each step names a file with `@Code(name:, file:, previousFile:)`, and nothing compiled
/// those files until now (design: `quality-gate-swift-project/plans/proposals/ATutorialIsCodeNobodyCompiled.md`).
///
/// Real tutorials, real resource files, real `swiftc -typecheck`, real verdicts; the standard library only, so no built module is needed.
@Suite("Tutorial fixtures", .serialized)
struct TutorialFixtureTests {

    // MARK: - Harness

    /// A catalogue on disk with `tutorial` and the named resource files, removed when `body` returns.
    private func withCatalogue<T>(
        tutorial: String, resources: [String: String], _ body: (_ catalogue: URL, _ tutorial: URL) throws -> T
    ) throws -> T {
        let catalogue = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("tutorial-fixture-\(UUID().uuidString)/Demo.docc")
        let manager = FileManager.default
        try manager.createDirectory(at: catalogue.appendingPathComponent("Resources"), withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: catalogue.deletingLastPathComponent()) }
        let tutorialURL = catalogue.appendingPathComponent("Counter.tutorial")
        try tutorial.write(to: tutorialURL, atomically: true, encoding: .utf8)
        for (name, source) in resources {
            try source.write(to: catalogue.appendingPathComponent("Resources/\(name)"), atomically: true, encoding: .utf8)
        }
        return try body(catalogue, tutorialURL)
    }

    private func options() -> DocCodeAuditOptions {
        var options = DocCodeAuditOptions()
        options.languageFlags = ["-swift-version", "6"]
        return options
    }

    /// Two steps: the second shows the first's file as `previousFile`.
    private let twoSteps = """
    @Tutorial(time: 5) {
        @Intro(title: "Counting") {
            A counter, built in two steps.
        }

        @Section(title: "The counter") {
            @ContentAndMedia {
                Start with the model.
            }

            @Steps {
                @Step {
                    A count.
                    @Code(name: "Counter.swift", file: "counter-step-1.swift")
                }

                @Step {
                    A way to change it.
                    @Code(name: "Counter.swift", file: "counter-step-2.swift", previousFile: "counter-step-1.swift")
                }
            }
        }
    }
    """

    private let step1 = "struct Counter { var count = 0 }\n"
    private let step2 = "struct Counter { var count = 0; mutating func increment() { count += 1 } }\n"

    // MARK: - Reading the directives

    @Test("Each @Code is read with its name, file, previousFile and line, in document order")
    func readsDirectives() {
        let read = TutorialDiscovery.codeDirectives(in: twoSteps)
        #expect(read.unparseable.isEmpty)
        #expect(read.codes.map(\.file) == ["counter-step-1.swift", "counter-step-2.swift"])
        #expect(read.codes.map(\.name) == ["Counter.swift", "Counter.swift"])
        #expect(read.codes.map(\.previousFile) == [nil, "counter-step-1.swift"])
        #expect(read.codes.map(\.line) == [14, 19])
    }

    @Test("A directive written over several lines is read as one")
    func multiLineDirective() {
        let read = TutorialDiscovery.codeDirectives(in: """
        @Step {
            Text.
            @Code(
                name: "A.swift",
                file: "a.swift",
                previousFile: "z.swift"
            )
        }
        """)
        #expect(read.codes.count == 1)
        #expect(read.codes.first?.file == "a.swift")
        #expect(read.codes.first?.previousFile == "z.swift")
        #expect(read.codes.first?.line == 3)
    }

    @Test("A @Code with no file is unparseable, and is reported by line, never skipped")
    func codeWithoutFile() {
        let read = TutorialDiscovery.codeDirectives(in: "@Step {\n    @Code(name: \"A.swift\")\n}\n")
        #expect(read.codes.isEmpty)
        #expect(read.unparseable == [2])
    }

    @Test("A tutorial with no @Code has no directives and nothing unparseable")
    func noCode() {
        let read = TutorialDiscovery.codeDirectives(in: "@Tutorials(name: \"Demo\") {\n    @Intro(title: \"Hi\") { Hello. }\n}\n")
        #expect(read.codes.isEmpty)
        #expect(read.unparseable.isEmpty)
    }

    // MARK: - Must pass

    @Test("A tutorial whose every code file builds passes, and says how much it checked")
    func buildsPasses() throws {
        let verdict = try withCatalogue(
            tutorial: twoSteps, resources: ["counter-step-1.swift": step1, "counter-step-2.swift": step2]
        ) { catalogue, tutorial in
            try TutorialAuditor.audit(tutorial: tutorial, catalogue: catalogue, options: options())
        }
        #expect(verdict.problems.isEmpty)
        #expect(verdict.passed)
        #expect(verdict.directives == 2)
        #expect(verdict.filesChecked == 2)
    }

    // MARK: - Must fail

    @Test("A code file that does not build fails, at the @Code that names it, with the compiler's message and the file's own line")
    func doesNotBuild() throws {
        let broken = "struct Counter { var count = 0 }\nlet n: Int = \"not a number\"\n"
        let verdict = try withCatalogue(
            tutorial: twoSteps, resources: ["counter-step-1.swift": step1, "counter-step-2.swift": broken]
        ) { catalogue, tutorial in
            try TutorialAuditor.audit(tutorial: tutorial, catalogue: catalogue, options: options())
        }
        #expect(!verdict.passed)
        let problem = try #require(verdict.problems.first { $0.kind == .doesNotBuild })
        #expect(problem.line == 19)                               // the second @Code, in the tutorial
        #expect(problem.file == "counter-step-2.swift")
        #expect(problem.fileLine == 2)                            // the offending line, in the resource
        #expect(problem.message.contains("String"))               // the compiler's own words
        #expect(verdict.problems.filter { $0.kind == .doesNotBuild }.count == 1)   // step 1 is fine and not blamed
    }

    @Test("A code file that does not exist fails, naming the file and the @Code")
    func missingResource() throws {
        let verdict = try withCatalogue(tutorial: twoSteps, resources: ["counter-step-1.swift": step1]) { catalogue, tutorial in
            try TutorialAuditor.audit(tutorial: tutorial, catalogue: catalogue, options: options())
        }
        let problem = try #require(verdict.problems.first { $0.kind == .missingResource })
        #expect(problem.file == "counter-step-2.swift")
        #expect(problem.line == 19)
        #expect(verdict.filesChecked == 1)                        // the one that exists was still checked
    }

    @Test("A previousFile that is not the file of the step before it fails")
    func previousMismatch() throws {
        let wrong = twoSteps.replacingOccurrences(of: "previousFile: \"counter-step-1.swift\"", with: "previousFile: \"counter-step-9.swift\"")
        let verdict = try withCatalogue(
            tutorial: wrong, resources: ["counter-step-1.swift": step1, "counter-step-2.swift": step2, "counter-step-9.swift": step1]
        ) { catalogue, tutorial in
            try TutorialAuditor.audit(tutorial: tutorial, catalogue: catalogue, options: options())
        }
        let problem = try #require(verdict.problems.first { $0.kind == .previousMismatch })
        #expect(problem.line == 19)
        #expect(problem.message.contains("counter-step-9.swift"))
        #expect(problem.message.contains("counter-step-1.swift"))
    }

    @Test("A previousFile on the first step of a file, with no earlier step to be the previous one, fails")
    func previousWithoutEarlierStep() throws {
        let first = twoSteps.replacingOccurrences(of: "@Code(name: \"Counter.swift\", file: \"counter-step-1.swift\")", with: "@Code(name: \"Counter.swift\", file: \"counter-step-1.swift\", previousFile: \"counter-step-0.swift\")")
        let verdict = try withCatalogue(
            tutorial: first, resources: ["counter-step-1.swift": step1, "counter-step-2.swift": step2, "counter-step-0.swift": step1]
        ) { catalogue, tutorial in
            try TutorialAuditor.audit(tutorial: tutorial, catalogue: catalogue, options: options())
        }
        #expect(verdict.problems.contains { $0.kind == .previousMismatch && $0.line == 14 })
    }

    @Test("An unparseable @Code is a problem of the tutorial, so it cannot pass")
    func unparseableFails() throws {
        let verdict = try withCatalogue(
            tutorial: "@Step {\n    @Code(name: \"A.swift\")\n}\n", resources: [:]
        ) { catalogue, tutorial in
            try TutorialAuditor.audit(tutorial: tutorial, catalogue: catalogue, options: options())
        }
        #expect(!verdict.passed)
        #expect(verdict.problems.contains { $0.kind == .unparseable && $0.line == 2 })
    }

    // MARK: - Resources nothing refers to

    @Test("A Swift file in the catalogue that no @Code names is reported, and one that is named is not")
    func unreferenced() throws {
        let unreferenced = try withCatalogue(
            tutorial: twoSteps,
            resources: ["counter-step-1.swift": step1, "counter-step-2.swift": step2, "leftover.swift": step1]
        ) { catalogue, tutorial in
            TutorialAuditor.unreferencedResources(in: catalogue, tutorials: [tutorial])
        }
        #expect(unreferenced.map(\.lastPathComponent) == ["leftover.swift"])
    }

    // MARK: - Finding them

    @Test("Tutorial files are found under a catalogue, sorted, and an excluded path is left out")
    func discovery() throws {
        try withCatalogue(tutorial: twoSteps, resources: [:]) { catalogue, tutorial in
            let nested = catalogue.appendingPathComponent("Tutorials", isDirectory: true)
            try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
            try "@Tutorials(name: \"Demo\") {}\n".write(to: nested.appendingPathComponent("Demo.tutorial"), atomically: true, encoding: .utf8)
            let all = TutorialDiscovery.tutorials(under: catalogue, excluding: [])
            #expect(all.map(\.lastPathComponent) == ["Counter.tutorial", "Demo.tutorial"])
            #expect(TutorialDiscovery.tutorials(under: catalogue, excluding: ["Tutorials/"]).map(\.lastPathComponent) == ["Counter.tutorial"])
            _ = tutorial
        }
    }

    @Test("A code file is found wherever in the catalogue it sits, by its name")
    func resourceLookup() throws {
        try withCatalogue(tutorial: twoSteps, resources: [:]) { catalogue, _ in
            let deep = catalogue.appendingPathComponent("Resources/code", isDirectory: true)
            try FileManager.default.createDirectory(at: deep, withIntermediateDirectories: true)
            try step1.write(to: deep.appendingPathComponent("deep.swift"), atomically: true, encoding: .utf8)
            #expect(TutorialDiscovery.resource(named: "deep.swift", in: catalogue)?.lastPathComponent == "deep.swift")
            #expect(TutorialDiscovery.resource(named: "nothing.swift", in: catalogue) == nil)
        }
    }
}
