import Foundation
import ProcessKernel
import QualityGateLogging

/// What GitHub says is public. Behind a protocol so a test supplies a fake, and so the only networked part is one small type.
public protocol PublishedNames: Sendable {
    /// The login the owner publishes under, or `nil` when it cannot be learned.
    func owner() -> String?
    /// The names of `owner`'s public repositories, or `nil` when GitHub could not be asked. `nil` is not "none": a guess
    /// here would make every public repository look private.
    func publicRepositoryNames(owner: String) -> Set<String>?
}

/// Asks GitHub through the `gh` command line tool, which holds its own credentials. This is the one place a request leaves
/// the machine, and it carries no repository content: only the owner's login.
public struct GitHubCLI: PublishedNames {
    private static let logger = Logger(subsystem: "com.quality-gate", category: "DisclosureNames")

    /// Creates a client.
    public init() {}

    private func gh(_ arguments: [String]) -> String? {
        do {
            let result = try ProcessRunner.run("/usr/bin/env", arguments: ["gh"] + arguments, environment: nil, timeout: 120)
            guard result.exitCode == 0 else { return nil }
            return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            Self.logger.debug("gh could not run: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// The login `gh` is signed in as.
    public func owner() -> String? {
        guard let login = gh(["api", "user", "--jq", ".login"]), !login.isEmpty else { return nil }
        return login
    }

    /// The names of the owner's public repositories.
    public func publicRepositoryNames(owner: String) -> Set<String>? {
        guard let listing = gh(["repo", "list", owner, "--visibility", "public", "--limit", "1000", "--json", "name", "--jq", ".[].name"])
        else { return nil }
        return Set(listing.split(whereSeparator: \.isNewline).map { String($0).lowercased() })
    }
}

/// Works out which repository names on this machine are private, and writes them where the `siblings` derived source reads.
///
/// A name is private when it names a repository here that is not public on GitHub and is not a third-party clone. The file
/// lives outside every repository (`~/.config/quality-gate/disclosure-derived-names`), because a list of the owner's private
/// repository names kept inside one of them would be the index the checker exists to prevent.
public enum NameRefresh {

    /// What a refresh did, in counts. Names no repository.
    public struct Outcome: Equatable, Sendable {
        /// Repositories found under the roots.
        public let repositories: Int
        /// Of those, public on GitHub: not written.
        public let `public`: Int
        /// Of those, clones of someone else's repository: not written.
        public let thirdParty: Int
        /// Names written.
        public let written: Int
    }

    /// Why a refresh did not write.
    public enum Failure: Error, Equatable, Sendable, CustomStringConvertible {
        /// No owner could be determined; pass `--owner`.
        case ownerUnknown
        /// GitHub could not be asked what is public, so the file was left as it was.
        case publicNamesUnavailable

        /// A human-readable summary.
        public var description: String {
            switch self {
            case .ownerUnknown: return "the owner's login could not be learned (is `gh` signed in?); pass --owner"
            case .publicNamesUnavailable: return "GitHub could not be asked which repositories are public, so no file was written"
            }
        }
    }

    /// Where the derived names live by default.
    ///
    /// - Parameter home: The home directory.
    public static func defaultPath(home: String) -> String { home + "/.config/quality-gate/disclosure-derived-names" }

    /// The owner segment of a GitHub remote URL, lowercased; `nil` for anything that is not GitHub.
    ///
    /// - Parameter remote: `https://github.com/o/r.git`, `git@github.com:o/r`, or `ssh://git@github.com/o/r`.
    public static func owner(ofRemote remote: String) -> String? {
        guard let host = remote.range(of: "github.com") else { return nil }
        let rest = remote[host.upperBound...].drop { $0 == ":" || $0 == "/" }
        guard let owner = rest.split(separator: "/").first, !owner.isEmpty else { return nil }
        return owner.lowercased()
    }

    /// Writes the private sibling names.
    ///
    /// - Parameters:
    ///   - roots: Directories of checkouts.
    ///   - published: What GitHub says is public.
    ///   - ownerOverride: The owner's login, instead of asking `published`.
    ///   - destination: The file to write (mode 0600).
    /// - Returns: Counts only.
    /// - Throws: ``Failure`` before writing anything if GitHub cannot say what is public.
    public static func refresh(roots: [String], published: any PublishedNames, ownerOverride: String?, destination: String) throws -> Outcome {
        guard let login = (ownerOverride ?? published.owner())?.lowercased() else { throw Failure.ownerUnknown }
        guard let publicNames = published.publicRepositoryNames(owner: login) else { throw Failure.publicNamesUnavailable }
        let lowered = Set(publicNames.map { $0.lowercased() })

        var names = Set<String>()
        var publicCount = 0
        var thirdParty = 0
        let repositories = FleetSurvey.repositories(under: roots)
        for path in repositories {
            let name = URL(fileURLWithPath: path).lastPathComponent
            if lowered.contains(name.lowercased()) {
                publicCount += 1
                continue
            }
            let remote = GitRepository(root: path).git(["remote", "get-url", "origin"])?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let remote, let remoteOwner = owner(ofRemote: remote), remoteOwner != login {
                thirdParty += 1
                continue
            }
            names.insert(name)
        }

        let directory = URL(fileURLWithPath: destination).deletingLastPathComponent().path
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let body = "# Private repository names on this machine, written by `quality-gate disclosure --refresh-names`.\n"
            + "# Outside every repository on purpose. Do not commit.\n" + names.sorted().joined(separator: "\n") + "\n"
        let temporary = destination + ".tmp-\(UUID().uuidString)"
        guard FileManager.default.createFile(atPath: temporary, contents: Data(body.utf8), attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        if FileManager.default.fileExists(atPath: destination) { try FileManager.default.removeItem(atPath: destination) }
        try FileManager.default.moveItem(atPath: temporary, toPath: destination)
        return Outcome(repositories: repositories.count, public: publicCount, thirdParty: thirdParty, written: names.count)
    }
}
