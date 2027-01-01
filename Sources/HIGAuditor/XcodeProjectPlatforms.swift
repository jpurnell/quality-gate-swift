import Foundation
import QualityGateCore

/// Which Apple platforms an Xcode project builds each source file for.
///
/// A SwiftUI file says nothing about its platform: `import SwiftUI` is the same text in a
/// watch app, a tvOS app and a Mac app. The answer is in the project — the `SDKROOT` or
/// `SUPPORTED_PLATFORMS` of the targets whose Sources phase compiles the file — so that is
/// where it is read from, rather than guessed from names or from the marker imports a file
/// happens to carry. See `AWatchAppIsNotAMacApp.md`.
///
/// Resolution is conservative by construction: a file that no parsed target compiles, or that
/// belongs to a target whose platform cannot be determined, resolves to `nil`, and the caller
/// falls back to what it did before this type existed. A guess here would turn a missing
/// rule into a wrong one.
struct XcodeProjectPlatforms: Sendable {

    /// A set of files compiled by one target, and the platforms that target builds for.
    struct Membership: Sendable {
        /// Which files the target compiles.
        let files: XcodeTargetSources.Membership
        /// `nil` when the target's platform could not be determined.
        let platforms: HIGPlatform?
    }

    private var memberships: [Membership] = []

    /// Projects parsed, and `.xcodeproj` bundles that could not be read.
    private(set) var projectCount = 0
    private(set) var unreadableProjectCount = 0

    /// True when no project was found, so callers can skip the per-file lookup entirely.
    var isEmpty: Bool { memberships.isEmpty }

    // MARK: - Lookup

    /// The platforms every target compiling `file` builds for, or `nil` when unknown.
    ///
    /// The union across targets: a view shared by a watch target and a Mac target is audited
    /// for both. If any containing target's platform is unknown the answer is `nil` — a partial
    /// union would silently drop the unknown target's rules.
    func platforms(forFile file: String) -> HIGPlatform? {
        let path = URL(fileURLWithPath: file).standardizedFileURL.path
        var union: HIGPlatform = []
        var matched = false
        for membership in memberships {
            guard membership.files.contains(path) else { continue }
            guard let platforms = membership.platforms else { return nil }
            union.formUnion(platforms)
            matched = true
        }
        return matched && !union.isEmpty ? union : nil
    }

    // MARK: - Discovery

    /// Parses every `*.xcodeproj` under `root`.
    ///
    /// Membership is keyed by absolute path rather than by "nearest ancestor project", because
    /// a project may compile sources through `..` and a file's nearest `.xcodeproj` is then
    /// not the one that builds it.
    static func discover(under root: URL) -> XcodeProjectPlatforms {
        var result = XcodeProjectPlatforms()
        for pbxproj in XcodeTargetSources.projectFiles(under: root) {
            if let parsed = parse(pbxproj: pbxproj) {
                result.memberships.append(contentsOf: parsed)
                result.projectCount += 1
            } else {
                result.unreadableProjectCount += 1
            }
        }
        return result
    }

    /// Builds the membership list for one project file, or `nil` when it is not readable.
    static func parse(pbxproj: URL) -> [Membership]? {
        guard let project = PBXProjectObjects.load(pbxproj: pbxproj) else { return nil }
        let settings = Settings(project: project)
        return XcodeTargetSources.memberships(in: project).map {
            Membership(files: $0, platforms: settings.targetPlatforms(id: $0.targetId))
        }
    }

    // MARK: - Pbxproj reading

    /// Reads build settings from the object table of a single parsed project.
    private struct Settings {
        let project: PBXProjectObjects
        var objects: [String: [String: Any]] { project.objects }

        // MARK: Build settings

        /// The union, across build configurations, of what the target builds for; `nil` if unknown.
        func targetPlatforms(id targetId: String) -> HIGPlatform? {
            guard let target = objects[targetId] else { return nil }
            let projectSettings = settingsByConfiguration(projectConfigurationList())
            let targetSettings = settingsByConfiguration(target["buildConfigurationList"] as? String)
            var union: HIGPlatform = []
            for (name, own) in targetSettings {
                let merged = (projectSettings[name] ?? [:]).merging(own) { _, target in target }
                guard let platforms = HIGPlatform.resolve(buildSettings: merged) else { return nil }
                union.formUnion(platforms)
            }
            return union.isEmpty ? nil : union
        }

        private func projectConfigurationList() -> String? {
            objects.values.first { $0["isa"] as? String == "PBXProject" }?["buildConfigurationList"] as? String
        }

        private func settingsByConfiguration(_ listId: String?) -> [String: [String: String]] {
            guard let listId, let list = objects[listId] else { return [:] }
            var out: [String: [String: String]] = [:]
            for configId in list["buildConfigurations"] as? [String] ?? [] {
                guard let config = objects[configId], let name = config["name"] as? String else { continue }
                var flat: [String: String] = [:]
                for (key, value) in config["buildSettings"] as? [String: Any] ?? [:] {
                    if let string = value as? String {
                        flat[key] = string
                    } else if let array = value as? [String] {
                        flat[key] = array.joined(separator: " ")
                    }
                }
                out[name] = flat
            }
            return out
        }
    }
}

extension HIGPlatform {

    /// The platforms a target builds for, read from its resolved build settings.
    ///
    /// `SUPPORTED_PLATFORMS` wins over `SDKROOT`: a multiplatform target says `SDKROOT = auto`
    /// and lists the SDKs it builds. `TARGETED_DEVICE_FAMILY` then narrows an iOS-family
    /// target, and Mac Catalyst adds macOS. Returns `nil` for anything this cannot resolve —
    /// an unset or `auto` SDK with no platform list, or a setting still holding a `$(VARIABLE)`.
    static func resolve(buildSettings settings: [String: String]) -> HIGPlatform? {
        let tokens: [String]
        if let supported = settings["SUPPORTED_PLATFORMS"] {
            tokens = supported.split(separator: " ").map(String.init)
        } else if let sdk = settings["SDKROOT"] {
            tokens = [sdk]
        } else {
            return nil
        }
        guard !tokens.contains(where: { $0.contains("$") }) else { return nil }

        var platforms: HIGPlatform = []
        for token in tokens {
            // A versioned SDK path ("iphoneos17.0") names the same platform as its stem.
            let sdk = String(token.prefix { !$0.isNumber })
            switch sdk {
            case "macosx":
                platforms.insert(.macOS)
            case "iphoneos", "iphonesimulator":
                platforms.formUnion(iOSFamily(settings["TARGETED_DEVICE_FAMILY"]))
                if settings["SUPPORTS_MACCATALYST"] == "YES" { platforms.insert(.macOS) }
            case "watchos", "watchsimulator":
                platforms.insert(.watchOS)
            case "appletvos", "appletvsimulator":
                platforms.insert(.tvOS)
            case "xros", "xrsimulator":
                platforms.insert(.visionOS)
            default:
                continue
            }
        }
        return platforms.isEmpty ? nil : platforms
    }

    /// iPhone and iPad membership from `TARGETED_DEVICE_FAMILY`; an unset family is both.
    private static func iOSFamily(_ family: String?) -> HIGPlatform {
        guard let family else { return [.iOS, .iPadOS] }
        let codes = Set(family.split { $0 == "," || $0 == " " }.map(String.init))
        var out: HIGPlatform = []
        if codes.contains("1") { out.insert(.iOS) }
        if codes.contains("2") { out.insert(.iPadOS) }
        return out
    }
}
