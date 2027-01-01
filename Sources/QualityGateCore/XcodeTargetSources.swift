import Foundation

/// Which targets of the Xcode projects under a directory compile each source file.
///
/// Read from the project files — each target's Sources build phases and synchronized folders,
/// minus the folders' exceptions — rather than inferred from where a file sits. Test bundles
/// are left out: they compile test sources, and a checker asking what the *app* compiles would
/// otherwise count the app's files twice, once under a platform the app may not build for.
///
/// A file no parsed target compiles answers with no targets. That is a statement about the
/// projects this could read: an unreadable `.xcodeproj` is counted in
/// ``unreadableProjectCount`` and claims nothing.
public struct XcodeTargetSources: Sendable {

    /// A set of files one target compiles.
    public struct Membership: Sendable, Equatable {
        /// The target's object identifier in its project file.
        public let targetId: String
        /// The target's name.
        public let targetName: String
        /// Absolute, standardized path of the file, or of the folder when ``isDirectory``.
        public let path: String
        /// Whether ``path`` is a synchronized folder rather than one file.
        public let isDirectory: Bool
        /// Paths under a synchronized folder the target does not compile, relative to it.
        public let excluded: Set<String>

        /// Whether this membership compiles `file`.
        ///
        /// - Parameter file: An absolute, standardized path.
        /// - Returns: `true` when the path is this file, or is inside this folder and not
        ///   among its exceptions.
        public func contains(_ file: String) -> Bool {
            guard isDirectory else { return path == file }
            let prefix = path.hasSuffix("/") ? path : path + "/"
            guard file.hasPrefix(prefix) else { return false }
            return !excluded.contains(String(file.dropFirst(prefix.count)))
        }
    }

    /// Every membership of every project read.
    public private(set) var memberships: [Membership] = []
    /// How many projects were read.
    public private(set) var projectCount = 0
    /// How many `.xcodeproj` bundles were found but could not be read.
    public private(set) var unreadableProjectCount = 0

    /// Creates an empty set: no projects, no memberships.
    public init() {}

    /// The names of the targets that compile `file`, sorted, each once.
    ///
    /// - Parameter file: A path, absolute or not; it is standardized before the lookup.
    /// - Returns: The target names, or an empty array when no target read compiles it.
    public func targets(compiling file: String) -> [String] {
        let path = URL(fileURLWithPath: file).standardizedFileURL.path
        return Set(memberships.filter { $0.contains(path) }.map(\.targetName)).sorted()
    }

    // MARK: - Discovery

    /// Directories never searched for projects: build output and vendored checkouts.
    private static let skippedDirectories: Set<String> = [
        ".build", ".git", ".swiftpm", "DerivedData", "Pods", "Carthage", "checkouts", "node_modules",
    ]

    /// Every `project.pbxproj` under `root`, one per `.xcodeproj` bundle.
    ///
    /// - Parameter root: The directory to search.
    /// - Returns: The project files' URLs, in walk order.
    public static func projectFiles(under root: URL) -> [URL] {
        var out: [URL] = []
        let walker = FileTreeWalker(root: root, options: [.skipsHiddenFiles])
        for entry in walker {
            guard entry.isDirectory else { continue }
            if skippedDirectories.contains(entry.name) {
                walker.skipDescendants()
                continue
            }
            guard entry.url.pathExtension == "xcodeproj" else { continue }
            walker.skipDescendants()
            out.append(entry.url.appendingPathComponent("project.pbxproj"))
        }
        return out
    }

    /// Reads every Xcode project under `root`.
    ///
    /// Membership is keyed by absolute path rather than by nearest project, because a project
    /// may compile sources through `..`, and a file's nearest `.xcodeproj` is then not the one
    /// that builds it.
    ///
    /// - Parameter root: The directory to search.
    /// - Returns: The memberships of every project that could be read.
    public static func discover(under root: URL) -> XcodeTargetSources {
        var result = XcodeTargetSources()
        for pbxproj in projectFiles(under: root) {
            if let project = PBXProjectObjects.load(pbxproj: pbxproj) {
                result.memberships += memberships(in: project)
                result.projectCount += 1
            } else {
                result.unreadableProjectCount += 1
            }
        }
        return result
    }

    /// The files each non-test native target of one project compiles.
    ///
    /// - Parameter project: A parsed project file.
    /// - Returns: One membership per file a Sources phase lists, and one per synchronized folder.
    public static func memberships(in project: PBXProjectObjects) -> [Membership] {
        let objects = project.objects
        var out: [Membership] = []
        for (targetId, target) in objects where target["isa"] as? String == "PBXNativeTarget" {
            guard compilesAppSources(productType: target["productType"] as? String) else { continue }
            let name = target["name"] as? String ?? targetId
            let sourcesPhases = (target["buildPhases"] as? [String] ?? []).filter {
                objects[$0]?["isa"] as? String == "PBXSourcesBuildPhase"
            }
            for phaseId in sourcesPhases {
                for buildFileId in objects[phaseId]?["files"] as? [String] ?? [] {
                    guard let fileRef = objects[buildFileId]?["fileRef"] as? String,
                          let path = project.absolutePath(of: fileRef) else { continue }
                    out.append(Membership(
                        targetId: targetId, targetName: name, path: path, isDirectory: false, excluded: []))
                }
            }
            for groupId in target["fileSystemSynchronizedGroups"] as? [String] ?? [] {
                guard let path = project.absolutePath(of: groupId) else { continue }
                out.append(Membership(
                    targetId: targetId, targetName: name, path: path, isDirectory: true,
                    excluded: exceptions(in: groupId, targetId: targetId, sourcesPhases: sourcesPhases, objects: objects)))
            }
        }
        return out
    }

    /// Test bundles compile test sources, not the app's.
    private static func compilesAppSources(productType: String?) -> Bool {
        guard let productType else { return true }
        return !productType.contains("unit-test") && !productType.contains("ui-testing")
    }

    /// Files a synchronized folder holds that this target does *not* compile.
    private static func exceptions(
        in groupId: String, targetId: String, sourcesPhases: [String], objects: [String: [String: Any]]
    ) -> Set<String> {
        var excluded: Set<String> = []
        for setId in objects[groupId]?["exceptions"] as? [String] ?? [] {
            guard let set = objects[setId] else { continue }
            let members = Set(set["membershipExceptions"] as? [String] ?? [])
            switch set["isa"] as? String {
            case "PBXFileSystemSynchronizedBuildFileExceptionSet":
                if set["target"] as? String == targetId { excluded.formUnion(members) }
            case "PBXFileSystemSynchronizedGroupBuildPhaseMembershipExceptionSet":
                if let phase = set["buildPhase"] as? String, sourcesPhases.contains(phase) {
                    excluded.formUnion(members)
                }
            default:
                continue
            }
        }
        return excluded
    }
}
