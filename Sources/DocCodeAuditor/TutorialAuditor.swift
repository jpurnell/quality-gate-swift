import Foundation
import QualityGateLogging
import QualityGateCore

/// Something wrong with a tutorial's code.
public struct TutorialProblem: Sendable, Equatable {
    /// What kind of problem.
    public enum Kind: Sendable, Equatable {
        /// A `file:` or `previousFile:` that names no file in the catalogue.
        case missingResource
        /// A code file that does not compile against the documented module.
        case doesNotBuild
        /// A `previousFile:` that is not the file of the step before it.
        case previousMismatch
        /// A `@Code` that cannot be read.
        case unparseable
    }

    /// The kind of problem.
    public let kind: Kind
    /// The line of the `@Code` in the tutorial.
    public let line: Int
    /// The code resource concerned, if the problem is about one.
    public let file: String?
    /// For a build failure, the line in the resource.
    public let fileLine: Int?
    /// What is wrong, in words (the compiler's own, for a build failure).
    public let message: String
}

/// What auditing one tutorial found.
public struct TutorialVerdict: Sendable {
    /// The `.tutorial` file.
    public let tutorialPath: String
    /// How many `@Code` directives were read.
    public let directives: Int
    /// How many distinct code files were compiled.
    public let filesChecked: Int
    /// What was wrong.
    public let problems: [TutorialProblem]
    /// What stopped the compiler from checking anything, such as a module that cannot be loaded; `nil` if nothing did.
    public let barrier: String?

    /// Whether the tutorial's code was checked and nothing was wrong. A barrier is not a pass: nothing was checked.
    public var passed: Bool { problems.isEmpty && barrier == nil }
}

/// Compiles and checks the code of a DocC tutorial, as ``ArticleAuditor`` does for an article's fenced code.
public enum TutorialAuditor {

    private static let logger = Logger(subsystem: "com.quality-gate", category: "TutorialAuditor")

    /// Audits one tutorial: every `@Code` is read, every code file it names is found and type-checked as a program, and each
    /// `previousFile:` is checked against the step before it.
    ///
    /// - Parameters:
    ///   - tutorial: The `.tutorial` file.
    ///   - catalogue: The `.docc` directory the tutorial's code files are looked up in.
    ///   - options: Module search path, imports and compiler flags, as for articles.
    /// - Returns: The verdict, with coverage counts even when the tutorial passes.
    /// - Throws: If the tutorial cannot be read or the temporary work directory cannot be created.
    public static func audit(tutorial: URL, catalogue: URL, options: DocCodeAuditOptions) throws -> TutorialVerdict {
        let text = try String(contentsOf: tutorial, encoding: .utf8)
        let (codes, unparseable) = TutorialDiscovery.codeDirectives(in: text)
        var problems = unparseable.map {
            TutorialProblem(
                kind: .unparseable, line: $0, file: nil, fileLine: nil,
                message: "@Code has no file: (or is not closed), so the step's code cannot be found")
        }

        let work = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("doc-code-tutorial-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }

        var checked: [String: (errors: [ArticleAuditor.RawError], barrier: String?)] = [:]
        var barrier: String?
        var lastFileForName: [String: String] = [:]

        for code in codes {
            problems += previousFileProblems(code, expected: lastFileForName[code.name], catalogue: catalogue)
            lastFileForName[code.name] = code.file

            guard let resource = TutorialDiscovery.resource(named: code.file, in: catalogue) else {
                problems.append(missing(code.file, at: code.line))
                continue
            }
            let result: (errors: [ArticleAuditor.RawError], barrier: String?)
            if let known = checked[code.file] {
                result = known
            } else {
                result = try typecheck(resource, in: work, options: options)
                checked[code.file] = result
            }
            if barrier == nil { barrier = result.barrier }
            for error in result.errors {
                problems.append(TutorialProblem(
                    kind: .doesNotBuild, line: code.line, file: code.file, fileLine: error.line, message: error.message))
            }
        }

        return TutorialVerdict(
            tutorialPath: tutorial.path, directives: codes.count, filesChecked: checked.count,
            problems: problems.sorted { ($0.line, $0.fileLine ?? 0) < ($1.line, $1.fileLine ?? 0) }, barrier: barrier)
    }

    /// A step's `previousFile:` must exist, and must be the file the step before it showed
    /// under the same name (`expected`).
    private static func previousFileProblems(
        _ code: TutorialCode, expected: String?, catalogue: URL
    ) -> [TutorialProblem] {
        guard let previous = code.previousFile else { return [] }
        var problems: [TutorialProblem] = []
        if TutorialDiscovery.resource(named: previous, in: catalogue) == nil {
            problems.append(missing(previous, at: code.line))
        }
        if expected != previous {
            problems.append(TutorialProblem(
                kind: .previousMismatch, line: code.line, file: previous, fileLine: nil,
                message: "previousFile '\(previous)' is not the file of the step before this one for '\(code.name)' ("
                    + (expected.map { "'\($0)'" } ?? "there is none") + ")"))
        }
        return problems
    }

    private static func missing(_ file: String, at line: Int) -> TutorialProblem {
        TutorialProblem(
            kind: .missingResource, line: line, file: file, fileLine: nil,
            message: "the step names '\(file)', and the catalogue has no file of that name")
    }

    /// Type-checks one code file as a program: copied to its own directory as `main.swift`, so top-level code is allowed.
    private static func typecheck(
        _ resource: URL, in work: URL, options: DocCodeAuditOptions
    ) throws -> (errors: [ArticleAuditor.RawError], barrier: String?) {
        let directory = work.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let source = directory.appendingPathComponent("main.swift")
        try FileManager.default.copyItem(at: resource, to: source)
        return ArticleAuditor.typecheck(source, options: options)
    }

    /// The Swift files in a catalogue that none of `tutorials` names, sorted by path. A file a step names as `previousFile:` counts as named.
    public static func unreferencedResources(in catalogue: URL, tutorials: [URL]) -> [URL] {
        var named = Set<String>()
        for tutorial in tutorials {
            let text: String
            do {
                text = try String(contentsOf: tutorial, encoding: .utf8)
            } catch {
                logger.debug("a tutorial could not be read: \(error.localizedDescription, privacy: .public)")
                continue
            }
            for code in TutorialDiscovery.codeDirectives(in: text).codes {
                named.insert(code.file)
                if let previous = code.previousFile { named.insert(previous) }
            }
        }
        return FileTreeWalker(root: catalogue, options: [.skipsHiddenFiles])
            .map(\.url)
            .filter { $0.pathExtension == "swift" && !named.contains($0.lastPathComponent) }
            .sorted { $0.path < $1.path }
    }
}
