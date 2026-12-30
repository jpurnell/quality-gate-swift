import Foundation

/// The package's targets, as `swift package describe --type json` reports them: which target owns a source file, and
/// which test targets exercise it.
public struct PackageTargets: Sendable, Equatable {
    /// One target.
    public struct Target: Sendable, Equatable, Decodable {
        /// Its name.
        public let name: String
        /// `library`, `executable`, `test`, `macro`, …
        public let type: String
        /// Its directory, relative to the package root.
        public let path: String
        /// The targets it depends on in this package.
        public let targetDependencies: [String]

        enum CodingKeys: String, CodingKey {
            case name, type, path
            case targetDependencies = "target_dependencies"
        }

        /// Creates a target.
        public init(name: String, type: String, path: String, targetDependencies: [String]) {
            self.name = name
            self.type = type
            self.path = path
            self.targetDependencies = targetDependencies
        }

        /// Decodes a target from `swift package describe`, where `target_dependencies` is absent for a leaf.
        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            name = try container.decode(String.self, forKey: .name)
            type = try container.decode(String.self, forKey: .type)
            path = try container.decode(String.self, forKey: .path)
            targetDependencies = try container.decodeIfPresent([String].self, forKey: .targetDependencies) ?? []
        }
    }

    /// Every target.
    public let targets: [Target]

    /// Creates the map from targets.
    public init(targets: [Target]) {
        self.targets = targets
    }

    /// Reads `swift package describe --type json` output.
    public init(describeJSON data: Data) throws {
        struct Description: Decodable { let targets: [Target] }
        self.targets = try JSONDecoder().decode(Description.self, from: data).targets
    }

    /// The non-test target whose directory holds `file` (longest matching path wins).
    public func owner(of file: String) -> Target? {
        targets
            .filter { $0.type != "test" && (file.hasPrefix($0.path + "/") || file == $0.path) }
            .max { $0.path.count < $1.path.count }
    }

    /// The test target whose directory holds `file`.
    public func testOwner(of file: String) -> Target? {
        targets
            .filter { $0.type == "test" && file.hasPrefix($0.path + "/") }
            .max { $0.path.count < $1.path.count }
    }

    /// The test targets that exercise `target`: `<Name>Tests` alone when it exists and depends on it, otherwise every
    /// test target that depends on it directly. Sorted by name.
    public func testTargets(for target: String) -> [String] {
        let direct = targets.filter { $0.type == "test" && $0.targetDependencies.contains(target) }
        if let conventional = direct.first(where: { $0.name == target + "Tests" }) { return [conventional.name] }
        return direct.map(\.name).sorted()
    }
}
