import Foundation
import Testing
@testable import MutationAuditor

@Suite("PackageTargets")
struct PackageTargetsTests {

    private let describe = Data("""
        {"name":"P","targets":[
          {"name":"Core","type":"library","path":"Sources/Core"},
          {"name":"CoreExtras","type":"library","path":"Sources/Core/Extras","target_dependencies":["Core"]},
          {"name":"App","type":"executable","path":"Sources/App","target_dependencies":["Core"]},
          {"name":"CoreTests","type":"test","path":"Tests/CoreTests","target_dependencies":["Core"]},
          {"name":"AcceptanceTests","type":"test","path":"Tests/AcceptanceTests","target_dependencies":["Core","App"]},
          {"name":"AppSmokeTests","type":"test","path":"Tests/AppSmokeTests","target_dependencies":["App"]},
          {"name":"OtherAppTests","type":"test","path":"Tests/OtherAppTests","target_dependencies":["App"]}
        ]}
        """.utf8)

    @Test("the deepest target directory owns a file")
    func owner() throws {
        let map = try PackageTargets(describeJSON: describe)
        #expect(map.owner(of: "Sources/Core/F.swift")?.name == "Core")
        #expect(map.owner(of: "Sources/Core/Extras/G.swift")?.name == "CoreExtras")
        #expect(map.owner(of: "Sources/CoreMore/H.swift") == nil)
        #expect(map.testOwner(of: "Tests/CoreTests/FTests.swift")?.name == "CoreTests")
    }

    @Test("the conventional test target alone, when it exists")
    func conventional() throws {
        #expect(try PackageTargets(describeJSON: describe).testTargets(for: "Core") == ["CoreTests"])
    }

    @Test("otherwise every direct test dependant, sorted")
    func dependants() throws {
        #expect(try PackageTargets(describeJSON: describe).testTargets(for: "App") == ["AcceptanceTests", "AppSmokeTests", "OtherAppTests"])
        #expect(try PackageTargets(describeJSON: describe).testTargets(for: "CoreExtras").isEmpty)
    }
}
