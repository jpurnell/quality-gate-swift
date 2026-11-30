import Testing
@testable import DisclosureAuditor

@Suite("disclosure: structural rules")
struct StructuralRulesTests {

    @Test("companion content is a top-level project/ and the session files, not a nested project directory")
    func companion() {
        #expect(StructuralRules.isCompanionContent(path: "project/master_plan.md"))
        #expect(StructuralRules.isCompanionContent(path: "HANDOFF.md"))
        #expect(StructuralRules.isCompanionContent(path: "MIGRATION_REPORT.md"))
        #expect(StructuralRules.isCompanionContent(path: ".claude/settings.local.json"))
        #expect(StructuralRules.isCompanionContent(path: "CLAUDE.local.md"))
        #expect(!StructuralRules.isCompanionContent(path: "Sources/Foo/project/Thing.swift"))
        #expect(!StructuralRules.isCompanionContent(path: "projects/readme.md"))
        #expect(!StructuralRules.isCompanionContent(path: "docs/HANDOFF.md"))
    }

    @Test("private, tailnet and link-local addresses are findings; documentation and loopback are not")
    func addresses() {
        // Justification: this fixture needs a literal private-range address to prove the disclosure rules detect it.
        #expect(StructuralRules.containsPrivateAddress("host: 10.0.1.50"))
        // Justification: this fixture needs a literal private-range address to prove the disclosure rules detect it.
        #expect(StructuralRules.containsPrivateAddress("ssh 192.168.4.2 -p 22"))
        // Justification: this fixture needs a literal private-range address to prove the disclosure rules detect it.
        #expect(StructuralRules.containsPrivateAddress("addr=172.16.0.9;"))
        // Justification: this fixture needs a literal private-range address to prove the disclosure rules detect it.
        #expect(StructuralRules.containsPrivateAddress("100.118.248.47"))
        // Justification: this fixture needs a literal private-range address to prove the disclosure rules detect it.
        #expect(StructuralRules.containsPrivateAddress("169.254.1.1"))
        #expect(!StructuralRules.containsPrivateAddress("host: 192.0.2.50"))
        #expect(!StructuralRules.containsPrivateAddress("198.51.100.7 and 203.0.113.9"))
        #expect(!StructuralRules.containsPrivateAddress("127.0.0.1"))
        #expect(!StructuralRules.containsPrivateAddress("172.32.0.1"))
        #expect(!StructuralRules.containsPrivateAddress("100.63.0.1"))
        #expect(!StructuralRules.containsPrivateAddress("8.8.8.8"))
    }

    @Test("a version string or a longer dotted number is not an address")
    func versionsAreNotAddresses() {
        #expect(!StructuralRules.containsPrivateAddress("version 10.0.1.5.2 released"))
        #expect(!StructuralRules.containsPrivateAddress("v10.0.1.5"))
        #expect(!StructuralRules.containsPrivateAddress("999.10.0.1"))
        #expect(!StructuralRules.containsPrivateAddress("10.0.1.300"))
    }

    @Test("a .local host name is a finding, even inside a quoted string; Swift members are not")
    func localHostnames() {
        #expect(StructuralRules.containsLocalHostname("ssh build" + ".local"))
        #expect(StructuralRules.containsLocalHostname("let host = \"example" + ".local\""))
        #expect(StructuralRules.containsLocalHostname("http://build-host" + ".local:8087/health"))
        #expect(!StructuralRules.containsLocalHostname("self.local = true"))
        #expect(!StructuralRules.containsLocalHostname("config.local(for: x)"))
        #expect(!StructuralRules.containsLocalHostname("localhost.localized"))
        #expect(!StructuralRules.containsLocalHostname("url.localhost"))
        #expect(!StructuralRules.containsLocalHostname("just .local alone"))
    }

    @Test("trailers are the key lines of a message's last paragraph")
    func trailers() {
        let message = "Fix a thing\n\nBody text here: with a colon.\n\nCo-Authored-By: Someone <a@b.c>\nClaude-Session: https://example.org/x\n"
        #expect(StructuralRules.trailerKeys(in: message) == ["co-authored-by", "claude-session"])
        #expect(StructuralRules.trailerKeys(in: "Subject: with colon only").isEmpty)
        #expect(StructuralRules.trailerKeys(in: "Subject\n\nplain body, no trailers").isEmpty)
    }

    @Test("no-reply addresses disclose nothing")
    func noReply() {
        #expect(StructuralRules.isNoReply("12345+name@users.noreply.github.com"))
        #expect(StructuralRules.isNoReply("noreply@anthropic.com"))
        #expect(!StructuralRules.isNoReply("someone@example.org"))
    }
}
