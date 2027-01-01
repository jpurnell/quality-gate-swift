import Foundation

/// A throwaway directory holding a `.xcodeproj` and the sources it names.
///
/// Writes the old-style property list Xcode itself writes, with just the objects a reader of
/// target membership and build settings needs: a project, its targets, their Sources phases
/// and configuration lists, and optionally one synchronized folder per target.
///
/// ```swift
/// let tree = try XcodeProjectFixture(
///     project: .explicit(targets: [.init(name: "Watch", sdk: "watchos", files: ["W/App.swift"])]),
///     sources: ["W/App.swift"])
/// defer { tree.remove() }
/// ```
public struct XcodeProjectFixture {

    /// One native target.
    public struct Target {
        /// The target's name.
        public let name: String
        /// Its `SDKROOT`, or `nil` to set none and inherit the project's.
        public let sdk: String?
        /// Paths, relative to the fixture root, its Sources phase compiles.
        public let files: [String]
        /// Its product type.
        public let productType: String

        /// Creates a target.
        ///
        /// - Parameters:
        ///   - name: The target's name.
        ///   - sdk: Its `SDKROOT`, or `nil`.
        ///   - files: Root-relative paths its Sources phase compiles.
        ///   - productType: Its product type; an application by default.
        public init(
            name: String, sdk: String?, files: [String],
            productType: String = "com.apple.product-type.application"
        ) {
            self.name = name
            self.sdk = sdk
            self.files = files
            self.productType = productType
        }
    }

    /// The shape of the project file.
    public enum Project {
        /// Targets whose Sources phases list their files one by one.
        case explicit(projectSettings: [String: String] = [:], targets: [Target])
        /// Targets that each compile one synchronized folder, minus `exceptions`.
        case synchronized(targets: [Target], folder: String, exceptions: [String])
        /// The project file's text, verbatim.
        case raw(String)
    }

    /// The fixture's root directory.
    public let root: URL

    /// Writes the project and its sources to a new temporary directory.
    ///
    /// - Parameters:
    ///   - project: The project file to write as `App.xcodeproj`.
    ///   - sources: Root-relative paths written with a one-line body.
    ///   - rawSources: Root-relative paths and the exact text to write there.
    /// - Throws: A file-system error if the directory or a file cannot be written.
    public init(project: Project, sources: [String] = [], rawSources: [String: String] = [:]) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("xcode-fixture-\(UUID().uuidString)")
        let proj = root.appendingPathComponent("App.xcodeproj")
        try FileManager.default.createDirectory(at: proj, withIntermediateDirectories: true)
        try Self.render(project).write(to: proj.appendingPathComponent("project.pbxproj"), atomically: true, encoding: .utf8)
        var all: [String: String] = [:]
        for source in sources { all[source] = "import SwiftUI\n" }
        all.merge(rawSources) { _, new in new }
        for (relative, text) in all {
            let url = root.appendingPathComponent(relative)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    /// The absolute path of a root-relative path.
    ///
    /// - Parameter relative: A path relative to ``root``.
    /// - Returns: Its absolute path.
    public func path(_ relative: String) -> String { root.appendingPathComponent(relative).path }

    /// Deletes the fixture directory.
    public func remove() { try? FileManager.default.removeItem(at: root) } // silent: temp-dir cleanup in a test

    private static func q(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\"", with: "\\\"") + "\"" }

    private static func settings(_ pairs: [String: String]) -> String {
        pairs.sorted { $0.key < $1.key }.map { "\($0.key) = \(q($0.value));" }.joined(separator: " ")
    }

    /// Old-style property list, the format Xcode writes.
    private static func render(_ project: Project) -> String {
        let (projectSettings, targets, folder, exceptions): ([String: String], [Target], String?, [String])
        switch project {
        case .raw(let text): return text
        case .explicit(let s, let t): (projectSettings, targets, folder, exceptions) = (s, t, nil, [])
        case .synchronized(let t, let f, let e): (projectSettings, targets, folder, exceptions) = ([:], t, f, e)
        }

        var objects: [String] = []
        var groupChildren: [String] = []
        objects.append("PROJCFG = { isa = XCBuildConfiguration; name = Debug; buildSettings = { \(settings(projectSettings)) }; };")
        objects.append("PROJLIST = { isa = XCConfigurationList; buildConfigurations = (PROJCFG); };")
        objects.append("PROJECT = { isa = PBXProject; buildConfigurationList = PROJLIST; mainGroup = MAIN; targets = (\(targets.indices.map { "T\($0)" }.joined(separator: ", "))); };")

        var fileIds: [String: String] = [:]
        for (i, target) in targets.enumerated() {
            var s: [String: String] = [:]
            if let sdk = target.sdk { s["SDKROOT"] = sdk }
            objects.append("T\(i)CFG = { isa = XCBuildConfiguration; name = Debug; buildSettings = { \(settings(s)) }; };")
            objects.append("T\(i)LIST = { isa = XCConfigurationList; buildConfigurations = (T\(i)CFG); };")

            var buildFiles: [String] = []
            for file in target.files {
                let ref = fileIds[file] ?? "REF\(fileIds.count)"
                if fileIds[file] == nil {
                    fileIds[file] = ref
                    objects.append("\(ref) = { isa = PBXFileReference; path = \(q(file)); sourceTree = SOURCE_ROOT; };")
                    groupChildren.append(ref)
                }
                let bf = "T\(i)BF\(buildFiles.count)"
                objects.append("\(bf) = { isa = PBXBuildFile; fileRef = \(ref); };")
                buildFiles.append(bf)
            }
            objects.append("T\(i)SRC = { isa = PBXSourcesBuildPhase; files = (\(buildFiles.joined(separator: ", "))); };")

            var extra = ""
            if let folder {
                objects.append("SYNC\(i) = { isa = PBXFileSystemSynchronizedRootGroup; path = \(q(folder)); sourceTree = \"<group>\"; exceptions = (EXC\(i)); };")
                objects.append("EXC\(i) = { isa = PBXFileSystemSynchronizedBuildFileExceptionSet; membershipExceptions = (\(exceptions.map(q).joined(separator: ", "))); target = T\(i); };")
                groupChildren.append("SYNC\(i)")
                extra = "fileSystemSynchronizedGroups = (SYNC\(i));"
            }
            objects.append("T\(i) = { isa = PBXNativeTarget; name = \(q(target.name)); productType = \(q(target.productType)); buildConfigurationList = T\(i)LIST; buildPhases = (T\(i)SRC); \(extra) };")
        }
        objects.append("MAIN = { isa = PBXGroup; sourceTree = \"<group>\"; children = (\(groupChildren.joined(separator: ", "))); };")

        return "// !$*UTF8*$!\n{ archiveVersion = 1; classes = {}; objectVersion = 77; rootObject = PROJECT; objects = {\n"
            + objects.joined(separator: "\n") + "\n}; }\n"
    }
}
