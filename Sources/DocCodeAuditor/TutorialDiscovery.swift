import Foundation
import QualityGateCore

/// One `@Code` directive of a DocC tutorial: the file a step shows, and the file it replaces.
public struct TutorialCode: Sendable, Equatable {
    /// The name the step shows the file under (`name:`); the file's own name when the directive gives none.
    public let name: String
    /// The code resource the step shows (`file:`).
    public let file: String
    /// The resource the step's file replaces, which DocC renders as a diff (`previousFile:`), if any.
    public let previousFile: String?
    /// The line of the `@Code` in the tutorial, from 1.
    public let line: Int
}

/// Finds the DocC tutorials of a catalogue and what their steps refer to.
///
/// A tutorial's code is not in fenced blocks like an article's: each step names a file with
/// `@Code(name:, file:, previousFile:)`. That is the one place in a catalogue the article rules never read.
public enum TutorialDiscovery {

    /// Every `@Code` directive in a tutorial's text, in order, and the lines of the ones that cannot be read.
    ///
    /// A directive without a `file:` or without its closing parenthesis is *unparseable*, reported by its line:
    /// a checker that skips what it cannot read has certified it.
    ///
    /// - Parameter text: The contents of a `.tutorial` file.
    /// - Returns: The directives and the lines of the unparseable ones.
    public static func codeDirectives(in text: String) -> (codes: [TutorialCode], unparseable: [Int]) {
        var codes: [TutorialCode] = []
        var unparseable: [Int] = []
        let characters = Array(text)
        let marker = Array("@Code(")
        var index = 0
        var line = 1
        while index < characters.count {
            if characters[index] == "\n" { line += 1 }
            guard characters[index] == "@", matches(marker, in: characters, at: index) else {
                index += 1
                continue
            }
            let startLine = line
            let (body, closed, cursor) = directiveBody(characters, from: index + marker.count, line: &line)
            let arguments = Self.arguments(in: body)
            if closed, let file = arguments["file"], !file.isEmpty {
                codes.append(TutorialCode(
                    name: arguments["name"] ?? file, file: file, previousFile: arguments["previousFile"], line: startLine))
            } else {
                unparseable.append(startLine)
            }
            index = closed ? cursor + 1 : characters.count
        }
        return (codes, unparseable)
    }

    /// Reads to the closing parenthesis, ignoring any inside a quoted string; a newline inside
    /// counts toward `line`. Returns the text read, whether the parenthesis was found, and
    /// where reading stopped.
    private static func directiveBody(
        _ characters: [Character], from start: Int, line: inout Int
    ) -> (body: String, closed: Bool, cursor: Int) {
        var cursor = start
        var inQuote = false
        var body = ""
        while cursor < characters.count {
            let character = characters[cursor]
            if character == "\n" { line += 1 }
            if character == "\"" { inQuote.toggle() }
            if character == ")", !inQuote { return (body, true, cursor) }
            body.append(character)
            cursor += 1
        }
        return (body, false, cursor)
    }

    private static func matches(_ marker: [Character], in characters: [Character], at index: Int) -> Bool {
        guard index + marker.count <= characters.count else { return false }
        return Array(characters[index..<(index + marker.count)]) == marker
    }

    /// The `key: "value"` pairs of a directive's argument list.
    private static func arguments(in body: String) -> [String: String] {
        var result: [String: String] = [:]
        // silent: the pattern is a constant, so it cannot fail to compile; an empty result is the safe fallback
        guard let pattern = try? NSRegularExpression(pattern: #"(\w+)\s*:\s*"([^"]*)""#) else { return result }
        let range = NSRange(body.startIndex..., in: body)
        for match in pattern.matches(in: body, range: range) {
            guard let key = Range(match.range(at: 1), in: body), let value = Range(match.range(at: 2), in: body) else { continue }
            result[String(body[key])] = String(body[value])
        }
        return result
    }

    /// The `.tutorial` files under a catalogue, sorted by path, leaving out anything the configuration excludes.
    ///
    /// - Parameters:
    ///   - catalogue: The `.docc` directory.
    ///   - patterns: Path fragments to leave out (the gate's shared exclude patterns).
    public static func tutorials(under catalogue: URL, excluding patterns: [String]) -> [URL] {
        FileTreeWalker(root: catalogue, options: [.skipsHiddenFiles])
            .map(\.url)
            .filter { $0.pathExtension.lowercased() == "tutorial" }
            .filter { url in !patterns.contains { url.path.contains($0) } }
            .sorted { $0.path < $1.path }
    }

    /// The file a step names, found by its name wherever in the catalogue it sits (DocC resolves resources by name).
    ///
    /// - Returns: The file, or `nil` if the catalogue holds none of that name. If several do, the first by path.
    public static func resource(named name: String, in catalogue: URL) -> URL? {
        FileTreeWalker(root: catalogue, options: [.skipsHiddenFiles])
            .map(\.url)
            .filter { $0.lastPathComponent == name }
            .sorted { $0.path < $1.path }
            .first
    }
}
