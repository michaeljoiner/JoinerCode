import Foundation
import Testing
import JoinerProtocol
@testable import JoinerDaemonKit

@Suite struct PermissionCardDetailTests {
    @Test func destructiveCommandsAreFound() {
        for c in ["rm -rf ~/JoinerBuilds/x", "cd a && rm b", "sudo rm x", "git reset --hard HEAD~1", "git push --force origin main",
                  "git push origin +main", "git -C /x clean -fd", "xcrun simctl erase all", "adb uninstall com.x", "find . -name x -delete",
                  "psql -c 'DROP TABLE users'", "FOO=1 rm x", "ls | xargs rm"] {
            #expect(RiskClassifier.destroys(c), "\(c)")
        }
        for c in ["ls -la", "git push origin main", "git status", "xcrun simctl boot X", "swift build", "echo rm", "grep -rn delete .",
                  "git checkout -b x", "gh pr create", "npm run format"] {
            #expect(!RiskClassifier.destroys(c), "\(c)")
        }
    }

    @Test func theCardNamesTheExactRule() throws {
        var payload: [String: Any] = [
            "tool_name": "Bash", "tool_input": ["command": "npm test", "description": "Run the  tests"],
            "permission_suggestions": [["type": "addRules", "behavior": "allow", "destination": "localSettings",
                                        "rules": [["toolName": "Bash", "ruleContent": "npm test:*"]]] as [String: Any]]]
        let a = try #require(PermissionCard.attention(payload: payload, sessionID: "s", id: "1"))
        #expect(a.request?.summary == "Run the tests")
        #expect(a.request?.alwaysRule == "Bash(npm test:*) in this project")
        #expect(a.request?.destructive == nil && a.allowOption?.isPrimary == true)
        // A part nobody can put in words: no rule is claimed.
        payload["permission_suggestions"] = (payload["permission_suggestions"] as? [Any] ?? []) + [["type": "somethingNew"]]
        #expect(PermissionCard.attention(payload: payload, sessionID: "s", id: "1")?.request?.alwaysRule == nil)
        payload["tool_input"] = ["command": "rm -rf build"]
        let bad = try #require(PermissionCard.attention(payload: payload, sessionID: "s", id: "1"))
        #expect(bad.request?.destructive == true && bad.denyOption?.isPrimary == true && bad.allowOption?.isPrimary == false)
    }

    @Test func theReasonIsWhatWasSaidJustBefore() {
        func line(_ type: String, _ content: String) -> String { #"{"type":"\#(type)","message":{"content":[\#(content)]}}"# }
        let said = line("assistant", #"{"type":"text","text":"Found it.\n\nI'll boot the **simulator** to check."}"#)
        let call = line("assistant", #"{"type":"tool_use","name":"Bash"}"#)
        let result = line("user", #"{"type":"tool_result","content":"ok"}"#)
        func read(_ l: [String]) -> String? { PermissionReason.lastWords(in: Data(l.joined(separator: "\n").utf8)) }
        #expect(read([result, said, call]) == "I'll boot the simulator to check.")
        #expect(read([said, call, result, call]) == nil)
    }
}
