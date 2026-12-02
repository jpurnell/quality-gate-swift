import Foundation
import Testing
import QualityGateCore
import ProcessKernel
@testable import DisclosureAuditor

@Suite("disclosure: sibling names as a derived source, and --refresh-names")
struct NameRefreshTests {

    private struct FakeGitHub: PublishedNames {
        var login: String? = "me"
        var publicNames: Set<String>? = ["pubrepo"]
        func owner() -> String? { login }
        func publicRepositoryNames(owner: String) -> Set<String>? { publicNames }
    }

    /// A directory of repositories: one public, two private (one with no remote, one owned and unpublished), one third-party
    /// clone, and one directory that is not a repository.
    private func checkouts() throws -> (root: String, base: String) {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("refresh-\(UUID().uuidString)").path
        let root = base + "/code"
        try FileManager.default.createDirectory(atPath: root + "/notes", withIntermediateDirectories: true)
        func repo(_ name: String, remote: String?) throws {
            let base = URL(fileURLWithPath: root).resolvingSymlinksInPath()
            let target = base.appendingPathComponent(name).resolvingSymlinksInPath()
            guard target.pathComponents.starts(with: base.pathComponents) else { throw CocoaError(.fileWriteInvalidFileName) }
            let path = target.path
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            for arguments in [["init", "-q", "-b", "main"]] + (remote.map { [["remote", "add", "origin", $0]] } ?? []) {
                _ = try ProcessRunner.run("/usr/bin/git", arguments: ["-C", path] + arguments, environment: Subprocess.scrubbedEnvironment(), timeout: 60)
            }
        }
        try repo("pubrepo", remote: "https://github.com/me/pubrepo.git")
        try repo("secretrepo", remote: nil)
        try repo("mineprivate", remote: "git@github.com:me/mineprivate.git")
        try repo("thirdparty", remote: "https://github.com/other/thirdparty.git")
        return (root, base)
    }

    private func names(_ path: String) throws -> [String] {
        try String(contentsOfFile: path, encoding: .utf8).split(whereSeparator: \.isNewline).map(String.init).filter { !$0.hasPrefix("#") }
    }

    // MARK: refreshing

    @Test("private siblings are written: no remote or an owned unpublished remote; public repos and third-party clones are not")
    func refreshWritesPrivateNames() throws {
        let (root, base) = try checkouts()
        defer { try? FileManager.default.removeItem(atPath: base) } // silent: temp cleanup
        let destination = base + "/config/derived-names"
        let outcome = try NameRefresh.refresh(roots: [root], published: FakeGitHub(), ownerOverride: nil, destination: destination)
        #expect(try names(destination) == ["mineprivate", "secretrepo"])
        #expect(outcome == NameRefresh.Outcome(repositories: 4, public: 1, thirdParty: 1, written: 2))
        let permissions = try FileManager.default.attributesOfItem(atPath: destination)[.posixPermissions] as? Int
        #expect(permissions == 0o600)
    }

    @Test("when GitHub cannot be asked, nothing is written and an existing file is left as it was: a guess would flag public names")
    func failsClosed() throws {
        let (root, base) = try checkouts()
        defer { try? FileManager.default.removeItem(atPath: base) } // silent: temp cleanup
        let destination = base + "/derived-names"
        try "keepme\n".write(toFile: destination, atomically: true, encoding: .utf8)
        #expect(throws: NameRefresh.Failure.publicNamesUnavailable) {
            _ = try NameRefresh.refresh(roots: [root], published: FakeGitHub(publicNames: nil), ownerOverride: nil, destination: destination)
        }
        #expect(throws: NameRefresh.Failure.ownerUnknown) {
            _ = try NameRefresh.refresh(roots: [root], published: FakeGitHub(login: nil), ownerOverride: nil, destination: destination)
        }
        #expect(try String(contentsOfFile: destination, encoding: .utf8) == "keepme\n")
    }

    @Test("an owner given on the command line replaces the one gh reports")
    func ownerOverride() throws {
        let (root, base) = try checkouts()
        defer { try? FileManager.default.removeItem(atPath: base) } // silent: temp cleanup
        let destination = base + "/derived-names"
        // As `other`: thirdparty is theirs (private unless public), and `me`'s repositories are now third-party.
        let outcome = try NameRefresh.refresh(
            roots: [root], published: FakeGitHub(login: nil, publicNames: []), ownerOverride: "other", destination: destination)
        #expect(try names(destination) == ["secretrepo", "thirdparty"])
        #expect(outcome.thirdParty == 2)
    }

    @Test("every remote spelling gives its owner: https, ssh, scp-like, with or without .git")
    func remoteOwners() {
        #expect(NameRefresh.owner(ofRemote: "https://github.com/Me/repo.git") == "me")
        #expect(NameRefresh.owner(ofRemote: "git@github.com:me/repo") == "me")
        #expect(NameRefresh.owner(ofRemote: "ssh://git@github.com/me/repo.git") == "me")
        #expect(NameRefresh.owner(ofRemote: "https://gitlab.example/me/repo.git") == nil)
        #expect(NameRefresh.owner(ofRemote: "/some/local/path") == nil)
    }

    // MARK: consulting

    @Test("the live machine reads the file for siblings, leaves out the repository being scanned, and is absent without it or in CI")
    func liveMachineSiblings() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("names-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: base) } // silent: temp cleanup
        let file = base + "/derived-names"
        try "# comment\nsecretrepo\nmineprivate\n\n".write(toFile: file, atomically: true, encoding: .utf8)
        let machine = LiveMachine(environment: ["QG_DISCLOSURE_DERIVED_NAMES": file])
        #expect(machine.values(for: .siblings, repository: "/somewhere/else") == ["secretrepo", "mineprivate"])
        #expect(machine.values(for: .siblings, repository: "/code/secretrepo") == ["mineprivate"])
        #expect(LiveMachine(environment: ["QG_DISCLOSURE_DERIVED_NAMES": base + "/missing"]).values(for: .siblings, repository: "/x") == nil)
        #expect(LiveMachine(environment: ["QG_DISCLOSURE_DERIVED_NAMES": file, "CI": "true"]).values(for: .siblings, repository: "/x") == nil)
    }

    @Test("a sibling name is a derived finding; a public name is not, because refresh never wrote it")
    func siblingsAreDerivedFindings() {
        var machine = FakeMachine.owner
        machine.table[.siblings] = ["secretrepo"]
        let derived = DerivedTerms.build(machine: machine, repository: "/code/x", sources: ["siblings"])
        let matcher = LineMatcher(derived: derived, terms: nil)
        #expect(matcher.classify("see ../SecretRepo for details").map(\.derivedSource) == ["siblings"])
        #expect(matcher.classify("see ../pubrepo for details").isEmpty)
    }

    @Test("when the file is missing the coverage note says how to create it")
    func absentSiblingsExplainsItself() {
        let derived = DerivedTerms.build(machine: FakeMachine.blind, repository: "/code/x", sources: ["siblings"])
        #expect(derived.absent[.siblings]?.contains("--refresh-names") == true)
    }

    @Test("siblings is accepted in disclosure.derive, but is not in the default set")
    func configuration() throws {
        #expect(try DisclosureConfig(enforcement: .advisory, derive: ["account", "siblings"]).derive == ["account", "siblings"])
        #expect(!DisclosureConfig.default.derive.contains("siblings"))
        #expect(throws: DisclosureConfig.Invalid.self) { _ = try DisclosureConfig(derive: ["nonsense"]) }
    }
}
