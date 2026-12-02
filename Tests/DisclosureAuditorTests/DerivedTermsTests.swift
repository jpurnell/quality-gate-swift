import Testing
@testable import DisclosureAuditor

@Suite("disclosure: derived terms")
struct DerivedTermsTests {

    private func matcher(_ machine: FakeMachine) -> LineMatcher {
        LineMatcher(derived: DerivedTerms.build(machine: machine, repository: "/nowhere", sources: DisclosureConfigDefaults.sources), terms: nil)
    }

    @Test("the account and an ssh alias are findings; a different name is not")
    func ownerIsFound() {
        let m = matcher(.owner)
        #expect(m.classify("path = /Users/testowner/Dropbox").map(\.derivedSource) == ["account"])
        #expect(m.classify("deploy to Build-Box now").map(\.derivedSource) == ["ssh-hosts"])
        #expect(m.classify("path = /Users/someoneelse/Dropbox").isEmpty)
    }

    @Test("the account is matched as a home path only: the owner's public login in a repository URL is not a finding")
    func publicLoginIsNotPrivate() {
        let m = matcher(.owner)
        #expect(m.classify("https://github.com/testowner/some-repo.git").isEmpty)
        #expect(m.classify("Maintained by testowner").isEmpty)
        #expect(m.classify("cd /home/testowner/work").map(\.derivedSource) == ["account"])
    }

    @Test("a fixture path /Users/name/... is not the owner's, so it is not a finding")
    func fixturePathIsNotOwners() {
        #expect(matcher(.owner).classify("let p = \"/Users/name/My Project/file\"").isEmpty)
    }

    @Test("a machine that can consult nothing has no derived findings and says so")
    func blindMachine() {
        let derived = DerivedTerms.build(machine: FakeMachine.blind, repository: "/nowhere", sources: DisclosureConfigDefaults.sources)
        #expect(derived.present.isEmpty)
        #expect(derived.absent.count == DisclosureConfigDefaults.sources.count)
        #expect(LineMatcher(derived: derived, terms: nil).classify("testowner build-box").isEmpty)
    }

    @Test("generic names are not terms: an account called runner would flag every repository")
    func stoplist() {
        var machine = FakeMachine.owner
        machine.table[.account] = ["runner", "ci"]
        #expect(matcher(machine).classify("the runner ran the build").isEmpty)
    }

    @Test("ssh aliases: wildcards and public services are dropped, private names kept")
    func sshAliases() {
        let config = """
        Host *
          ServerAliveInterval 30
        Host github.com
          User git
        Host build-box
          HostName 10.0.0.5
        Host nas.local lab.ts.net
        Hostname ignored
        """
        #expect(DerivedTerms.sshHostAliases(fromConfig: config) == ["build-box", "nas.local", "lab.ts.net"])
    }

    @Test("an interface address matches as a whole token only")
    func interfaceAddress() {
        var machine = FakeMachine.owner
        machine.table[.interfaces] = ["203.0.113.9", "198.18.4.7"]
        let m = matcher(machine)
        #expect(m.classify("server 198.18.4.7 up").map(\.derivedSource) == ["interfaces"])
        #expect(m.classify("server 198.18.4.77 up").isEmpty)
        #expect(m.classify("documentation 203.0.113.9").isEmpty)
    }

    @Test("a no-reply address is not derived")
    func noReplyNotDerived() {
        var machine = FakeMachine.owner
        machine.table[.gitIdentities] = ["12345+tester@users.noreply.github.com", "Pat Example"]
        let m = matcher(machine)
        #expect(m.classify("Contact 12345+tester@users.noreply.github.com").isEmpty)
        #expect(m.classify("by Pat Example").map(\.derivedSource) == ["git-identities"])
    }

    @Test("the terms file: comments, descriptions and ordinals")
    func termsParse() {
        let file = TermsFile.parse("# clients\nZephyrcorp = a payments client\n\nQuillbright\n")
        #expect(file.terms.map(\.ordinal) == [1, 2])
        #expect(file.terms.first?.description == "a payments client")
        let m = LineMatcher(derived: .none, terms: file)
        #expect(m.classify("built for ZEPHYRCORPKit").map(\.termOrdinal) == [1])
        #expect(m.classify("nothing here").isEmpty)
    }

    private let authored = FakeMachine(table: [
        .account: ["testowner", "/Users/testowner"], .gitIdentities: ["Test Owner", "owner@example.net"],
    ])

    @Test("an attribution line carrying only the owner's name is authorship, not a leak")
    func attributionIsNotALeak() {
        let m = matcher(authored)
        #expect(m.classify("//  Created by Test Owner on 2026-04-10.").isEmpty)
        #expect(m.classify("// Copyright (c) 2026 Test Owner. All rights reserved.").isEmpty)
        #expect(m.classify(" * Created by Test Owner on 2026-04-10.").isEmpty)
        #expect(m.classify("# Copyright 2026 Test Owner").isEmpty)
        #expect(m.classify("Copyright (c) 2026 Test Owner").isEmpty)
    }

    @Test("the same name anywhere else is still a finding")
    func nameElsewhereIsStillFound() {
        let m = matcher(authored)
        #expect(m.classify("let owner = \"Test Owner\"").map(\.derivedSource) == ["git-identities"])
        #expect(m.classify("// Ask Test Owner about this").map(\.derivedSource) == ["git-identities"])
        #expect(m.classify("see the Copyright holder, Test Owner").map(\.derivedSource) == ["git-identities"])
        #expect(m.classify("Created by Test Owner in a string").map(\.derivedSource) == ["git-identities"])
    }

    @Test("an attribution line that also carries an address or a home path is still a finding")
    func attributionWithMoreIsFound() {
        let m = matcher(authored)
        #expect(m.classify("// Created by Test Owner <owner@example.net>").map(\.derivedSource) == ["git-identities"])
        #expect(m.classify("// Created by Test Owner in /Users/testowner/work").contains { $0.derivedSource == "account" })
    }
}

enum DisclosureConfigDefaults {
    static let sources = ["account", "hostnames", "ssh-hosts", "interfaces", "git-identities"]
}
