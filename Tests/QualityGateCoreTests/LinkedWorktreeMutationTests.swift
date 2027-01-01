import Foundation
import Testing
@testable import QualityGateCore

/// ``LinkedWorktree/mainCheckout(fromRevParse:)`` given exactly the three lines it reads.
@Suite("LinkedWorktree rev-parse reading")
struct LinkedWorktreeMutationTests {

    @Test("three lines with no trailing newline are enough")
    func exactlyThreeLines() {
        let output = "/repo/.git/worktrees/w\n/repo/.git\nsub"
        #expect(LinkedWorktree.mainCheckout(fromRevParse: output)?.path == "/repo/sub")
    }

    @Test("two lines are not")
    func twoLines() {
        #expect(LinkedWorktree.mainCheckout(fromRevParse: "/repo/.git/worktrees/w\n/repo/.git") == nil)
    }
}
