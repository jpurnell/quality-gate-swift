import Foundation

/// The `clean:` section of `.quality-gate.yml`: what a cleanup must leave behind.
///
/// ```yaml
/// clean:
///   keepBuild: true                       # something runs a binary from .build
///   preserve: [".build/gallery-shots"]    # removed around, never removed
/// ```
///
/// A key this section does not have is refused rather than ignored: a misspelt protection is
/// one that is not there when the deletion happens.
public struct CleanConfig: Sendable, Equatable, Codable {

    /// Whether `clean sweep` must leave this project's build output alone.
    public var keepBuild: Bool

    /// Paths relative to the project root that no cleanup removes.
    public var preserve: [String]

    /// Nothing protected beyond the built-in rules.
    public static let `default` = CleanConfig()

    /// Creates a clean configuration.
    ///
    /// - Parameters:
    ///   - keepBuild: Whether a sweep must leave the build output.
    ///   - preserve: Relative paths no cleanup removes.
    public init(keepBuild: Bool = false, preserve: [String] = []) {
        self.keepBuild = keepBuild
        self.preserve = preserve
    }

    /// A `clean:` entry the gate will not act on.
    public enum Invalid: Error, Equatable, LocalizedError {
        /// A key the section does not have.
        case unknownKey(String)
        /// A `preserve` path that is empty, absolute, or leaves the project.
        case outsideProject(String)

        /// What is wrong, and what would be accepted.
        public var errorDescription: String? {
            switch self {
            case .unknownKey(let key):
                return "`clean.\(key)` is not a key of the clean section. Keys: keepBuild, preserve."
            case .outsideProject(let path):
                return "`clean.preserve` names `\(path)`; give a path inside the project, relative to its root."
            }
        }
    }

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case keepBuild, preserve
    }

    /// Decodes the section, refusing unknown keys and paths that leave the project.
    public init(from decoder: Decoder) throws {
        let present = try decoder.container(keyedBy: AnyCodingKey.self).allKeys.map(\.stringValue)
        let known = Set(CodingKeys.allCases.map(\.stringValue))
        if let unknown = present.sorted().first(where: { !known.contains($0) }) {
            throw Invalid.unknownKey(unknown)
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        keepBuild = try container.decodeIfPresent(Bool.self, forKey: .keepBuild) ?? false
        preserve = try container.decodeIfPresent([String].self, forKey: .preserve) ?? []
        for path in preserve {
            let parts = path.split(separator: "/").map(String.init)
            guard !path.hasPrefix("/"), !path.hasPrefix("~"), !parts.isEmpty, !parts.contains("..") else {
                throw Invalid.outsideProject(path)
            }
        }
    }
}
