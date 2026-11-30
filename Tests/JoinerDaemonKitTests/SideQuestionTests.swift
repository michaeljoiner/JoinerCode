import Testing
import Foundation
@testable import JoinerDaemonKit

@Suite struct SideQuestionTests {
    @Test func argumentsForkAndBlockEditingTools() {
        let a = Daemon.sideQuestionArguments(claudeID: "abc", question: "why?")
        #expect(a.starts(with: ["-p", "--resume", "abc", "--fork-session"]))
        #expect(a.contains("--disallowedTools"))
        #expect(Set(["Edit", "Write", "NotebookEdit", "Bash"]).isSubset(of: Set(a)))
        #expect(a.last == "why?")
    }

    @Test func parsesResultField() {
        #expect(Daemon.parseSideAnswer(Data(#"{"type":"result","result":"Because."}"#.utf8)) == "Because.")
        #expect(Daemon.parseSideAnswer(Data("not json".utf8)) == nil)
    }
}
