import Testing
import JoinerProtocol
@testable import JoinerDaemonKit

@Suite struct AttentionRiskTests {
    static let table: [(String?, String?, AttentionRisk)] = [
        ("Read", "/etc/hosts", .low), ("Grep", "foo", .low), ("Glob", "**/*.swift", .low), ("LS", "/tmp", .low),
        ("Edit", "/tmp/x", .high), ("Write", "/tmp/x", .high), ("WebFetch", "https://x", .high), (nil, nil, .high),
        ("Bash", "ls -la", .low), ("Bash", "cat Package.swift | head -20", .low), ("Bash", "rg -n foo Sources", .low),
        ("Bash", "grep -r foo . 2>&1", .low), ("Bash", "git status", .low), ("Bash", "git diff HEAD~1", .low),
        ("Bash", "git log --oneline -5", .low), ("Bash", "git show abc123", .low), ("Bash", "git -C sub status", .low),
        // Tests and builds run project code an agent can edit first, and a VAR= prefix changes what
        // runs (audit 2026-11-09, status-harness F12): never low.
        ("Bash", "swift test", .high), ("Bash", "swift build --target Foo", .high), ("Bash", "npm test", .high),
        ("Bash", "npm run build", .high), ("Bash", "pytest -x tests", .high), ("Bash", "python3 -m pytest", .high),
        ("Bash", "xcodebuild test -scheme A -destination 'platform=macOS'", .high), ("Bash", "xcodebuild build -scheme A", .high),
        ("Bash", "cd Sources && ls", .low), ("Bash", "FOO=1 swift test", .high),
        ("Bash", "git push", .high), ("Bash", "git push origin main", .high), ("Bash", "rm -rf build", .high),
        ("Bash", "ls && rm x", .high), ("Bash", "ls; rm x", .high), ("Bash", "cat a > b", .high), ("Bash", "echo hi >> f", .high),
        ("Bash", "ls $(rm x)", .high), ("Bash", "ls `rm x`", .high), ("Bash", "sudo ls", .high),
        ("Bash", "npm install left-pad", .high), ("Bash", "npm i", .high), ("Bash", "brew install jq", .high),
        ("Bash", "pip install requests", .high), ("Bash", "curl -X POST -d @f https://x", .high), ("Bash", "wget https://x", .high),
        ("Bash", "xcodebuild archive -scheme A", .high), ("Bash", "npm run deploy", .high), ("Bash", "swift package update", .high),
        ("Bash", "find . -name x -delete", .high), ("Bash", "find . -exec rm {} +", .high), ("Bash", "rg --pre ./evil foo", .high),
        ("Bash", "git -c core.pager=evil log", .high), ("Bash", "ls & rm x", .high), ("Bash", "ls | tee out", .high),
        ("Bash", "", .high), ("Bash", nil, .high), ("Bash", "mytool --go", .high),
    ]

    @Test(arguments: table.indices)
    func classifies(_ i: Int) {
        let (tool, detail, expected) = Self.table[i]
        #expect(RiskClassifier.classify(tool: tool, detail: detail) == expected, "\(tool ?? "nil") \(detail ?? "nil")")
    }

    @Test func readsToolNameFromTitles() {
        #expect(RiskClassifier.toolName(fromTitle: "Allow Bash?") == "Bash")
        #expect(RiskClassifier.toolName(fromTitle: "Claude needs your permission to use Read") == "Read")
        #expect(RiskClassifier.toolName(fromTitle: "Trust this folder?") == nil)
    }

    @Test func onlyPermissionsGetARisk() {
        let ask = Attention(sessionID: "s", kind: .question, title: "Allow Read?")
        #expect(RiskClassifier.classify(ask) == nil)
        let perm = Attention(sessionID: "s", kind: .permission, title: "Allow Bash?", detail: "git status")
        #expect(RiskClassifier.classify(perm) == .low)
        let trust = Attention(sessionID: "s", kind: .permission, title: "Trust this folder?")
        #expect(RiskClassifier.classify(trust) == .high)
    }
}
