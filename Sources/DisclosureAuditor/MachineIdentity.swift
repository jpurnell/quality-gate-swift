import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The machine-derived sources a run can consult.
public enum DerivedSource: String, Sendable, CaseIterable {
    /// The account name and the home directory.
    case account
    /// This machine's host names.
    case hostnames
    /// The owner's names for other machines: the `Host` entries of `~/.ssh/config`.
    case sshHosts = "ssh-hosts"
    /// Addresses of this machine's interfaces.
    case interfaces
    /// Names and e-mail addresses the owner commits under.
    case gitIdentities = "git-identities"
    /// The names of the owner's private repositories on this machine, from `--refresh-names`. Opt-in: not in the default set.
    case siblings
}

/// What the machine can say about whose it is. Behind a protocol so a test supplies a fake machine.
///
/// A source answers `nil` when it **could not be consulted** and `[]` when it was consulted and holds nothing. The
/// difference is the whole of the false-green rule: a CI runner that cannot see the owner's identity must not be
/// able to say a tree is clean of it.
public protocol MachineIdentity: Sendable {
    /// The values for a source, or `nil` when the source could not be consulted.
    func values(for source: DerivedSource, repository: String) -> [String]?
}

/// The real machine. In CI it answers `nil` for everything: the runner is not the owner's machine, and its account
/// name (`runner`) is not a disclosure.
public struct LiveMachine: MachineIdentity {

    private let environment: [String: String]

    /// Creates the live machine over an environment (injectable so CI detection is testable).
    public init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.environment = environment
    }

    private var inCI: Bool {
        environment["CI"] != nil || environment["GITHUB_ACTIONS"] != nil || environment["BUILDKITE"] != nil
    }

    /// The values for a source, or `nil` in CI or when the source cannot be read.
    public func values(for source: DerivedSource, repository: String) -> [String]? {
        guard !inCI else { return nil }
        switch source {
        case .account: return account()
        case .hostnames: return hostnames()
        case .sshHosts: return sshHosts()
        case .interfaces: return interfaceAddresses()
        case .gitIdentities: return gitIdentities(repository: repository)
        case .siblings: return siblings(repository: repository)
        }
    }

    /// The private repository names `--refresh-names` wrote, without the repository being scanned: a repository that is not
    /// public yet would otherwise find its own name everywhere in itself.
    private func siblings(repository: String) -> [String]? {
        let path = environment["QG_DISCLOSURE_DERIVED_NAMES"] ?? NameRefresh.defaultPath(home: NSHomeDirectory())
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil } // silent: no file means the source is absent, which the report says, with how to create it
        let own = URL(fileURLWithPath: repository).lastPathComponent.lowercased()
        return text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") && $0.lowercased() != own }
    }

    private func account() -> [String]? {
        let user = NSUserName()
        guard !user.isEmpty else { return nil }
        return [user, NSHomeDirectory()]
    }

    private func hostnames() -> [String]? {
        var names = [ProcessInfo.processInfo.hostName]
        if let local = try? Subprocess.output("/usr/sbin/scutil", ["--get", "LocalHostName"]) { names.append(local) } // silent: scutil is Darwin-only; absence just means one fewer name
        let cleaned = names.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        return cleaned.isEmpty ? nil : cleaned
    }

    private func sshHosts() -> [String]? {
        let path = NSHomeDirectory() + "/.ssh/config"
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil } // silent: no ssh config means the source is absent, which the report says
        return DerivedTerms.sshHostAliases(fromConfig: text)
    }

    private func interfaceAddresses() -> [String]? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return nil }
        defer { freeifaddrs(head) }
        var out: [String] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            guard let addr = entry.pointee.ifa_addr, addr.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let rc = getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
            guard rc == 0 else { continue }
            let text = String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            if !text.hasPrefix("127.") { out.append(text) }
        }
        return out
    }

    private func gitIdentities(repository: String) -> [String]? {
        var out: [String] = []
        for key in ["user.email", "user.name"] {
            if let v = try? Subprocess.output("/usr/bin/git", ["-C", repository, "config", key]) { out.append(v) } // silent: an unset key is not an identity
        }
        guard let log = try? Subprocess.output("/usr/bin/git", ["-C", repository, "log", "--all", "--format=%ae%n%an%n%ce%n%cn"]) else { // silent: an unreadable log makes the source absent, which the report says
            return out.isEmpty ? nil : out
        }
        out.append(contentsOf: log.split(whereSeparator: \.isNewline).map(String.init))
        return out
    }
}
