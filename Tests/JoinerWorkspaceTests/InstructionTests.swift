import Testing
import Foundation
import JoinerProtocol
@testable import JoinerWorkspace

@Suite struct InstructionTests {
    func resolver(_ home: String) -> InstructionResolver {
        InstructionResolver(home: home, managedClaudePath: home + "/managed/CLAUDE.md")
    }

    @Test func tokensAndComments() {
        #expect(InstructionText.tokens(String(repeating: "a", count: 36)) == 10)
        let t = "keep\n<!-- hidden\nmulti -->\nalso keep\n"
        #expect(InstructionText.stripComments(t, keepLines: false) == "keep\nalso keep\n")
        #expect(InstructionText.stripComments(t, keepLines: true).components(separatedBy: "\n").count == t.components(separatedBy: "\n").count)
    }

    @Test func claudeOrderingAndImports() throws {
        let home = tempDir("home"), root = tempDir("proj")
        write(home + "/managed/CLAUDE.md", "managed\n")
        write(home + "/.claude/CLAUDE.md", "user\n")
        write(home + "/.claude/rules/u.md", "user rule\n")
        write(root + "/CLAUDE.md", "root\nSee @docs/a.md and `@docs/code.md` and mail me@x.com\n```\n@docs/fence.md\n```\n")
        write(root + "/docs/a.md", "a\n@b.md\n")
        write(root + "/docs/b.md", "b\n")
        write(root + "/docs/code.md", "no\n")
        write(root + "/docs/fence.md", "no\n")
        write(root + "/CLAUDE.local.md", "local\n")
        write(root + "/.claude/CLAUDE.md", "dot\n")
        write(root + "/.claude/rules/always.md", "always\n")
        write(root + "/.claude/rules/ts.md", "---\npaths: src/**/*.ts\n---\nts rule\n")
        write(root + "/sub/CLAUDE.md", "nested\n")
        write(root + "/AGENTS.md", "agents\n")
        write(home + "/.claude/projects/" + String(root.map { $0.isLetter || $0.isNumber ? $0 : "-" }) + "/memory/MEMORY.md",
              (1...300).map { "m\($0)" }.joined(separator: "\n"))

        let s = resolver(home).resolve(project: project(root), harnessID: "claude", account: nil)
        let names = s.sources.map { ($0.path.replacingOccurrences(of: root, with: "R").replacingOccurrences(of: home, with: "H"), $0.scope, $0.load) }
        let order = names.map(\.0)
        #expect(order == ["H/managed/CLAUDE.md", "H/.claude/CLAUDE.md", "H/.claude/rules/u.md", "R/CLAUDE.md", "R/docs/a.md", "R/docs/b.md",
                          "R/CLAUDE.local.md", "R/.claude/CLAUDE.md", "R/.claude/rules/always.md", "R/.claude/rules/ts.md",
                          "R/sub/CLAUDE.md", "R/AGENTS.md", s.sources.last!.path.replacingOccurrences(of: home, with: "H")])
        let byPath = Dictionary(uniqueKeysWithValues: s.sources.map { ($0.path.replacingOccurrences(of: root, with: "R"), $0) })
        #expect(byPath["R/docs/a.md"]?.scope == .imported)
        #expect(byPath["R/docs/b.md"]?.scope == .imported)
        #expect(byPath["R/.claude/rules/ts.md"]?.load == .glob)
        #expect(byPath["R/.claude/rules/ts.md"]?.glob == "src/**/*.ts")
        #expect(byPath["R/sub/CLAUDE.md"]?.load == .lazy)
        #expect(byPath["R/AGENTS.md"]?.load == .ignored)
        let mem = try #require(s.sources.last)
        #expect(mem.scope == .memory && mem.lines == 200)
        let expected = s.sources.filter { $0.load == .launch }.reduce(0) { $0 + $1.tokens }
        #expect(s.launchTokens == expected && expected > 0)
    }

    @Test func agentsMdLoadsWithoutClaudeMd() {
        let home = tempDir("home"), root = tempDir("proj")
        write(root + "/AGENTS.md", "agents\n")
        let s = resolver(home).resolve(project: project(root), harnessID: "claude", account: nil)
        #expect(s.sources.first { $0.path.hasSuffix("AGENTS.md") }?.load == .launch)
        let mem = s.sources.first { $0.scope == .memory }
        #expect(mem?.note?.contains("location unverified") == true)
    }

    @Test func importDepthStopsAtFour() {
        let home = tempDir("home"), root = tempDir("proj")
        write(root + "/CLAUDE.md", "@h1.md\n")
        for i in 1...5 { write(root + "/h\(i).md", "text\n@h\(i + 1).md\n") }
        write(root + "/h6.md", "end\n")
        let s = resolver(home).resolve(project: project(root), harnessID: "claude", account: nil)
        let imported = s.sources.filter { $0.scope == .imported }.map { ($0.path as NSString).lastPathComponent }
        #expect(imported == ["h1.md", "h2.md", "h3.md", "h4.md"])
    }

    @Test func openCode() {
        let home = tempDir("home"), root = tempDir("proj")
        write(root + "/AGENTS.md", "a\n"); write(root + "/CLAUDE.md", "c\n")
        write(home + "/.claude/CLAUDE.md", "global\n")
        write(root + "/rules/x.md", "x\n")
        write(root + "/opencode.json", #"{"instructions": ["rules/*.md", "https://example.com/r.md"]}"#)
        let s = resolver(home).resolve(project: project(root), harnessID: "opencode", account: nil)
        let m = Dictionary(uniqueKeysWithValues: s.sources.map { ($0.path, $0) })
        #expect(m[root + "/AGENTS.md"]?.load == .launch)
        #expect(m[root + "/CLAUDE.md"]?.load == .ignored)
        #expect(m[home + "/.claude/CLAUDE.md"]?.load == .launch)
        #expect(m[root + "/rules/x.md"]?.load == .launch)
        #expect(m["https://example.com/r.md"]?.note == "remote, not counted")
    }

    @Test func antigravityAndPi() {
        let home = tempDir("home"), root = tempDir("proj")
        write(root + "/AGENTS.md", "a\n"); write(root + "/GEMINI.md", "g\n"); write(home + "/.gemini/GEMINI.md", "u\n")
        write(home + "/.pi/agent/AGENTS.md", "p\n")
        let a = resolver(home).resolve(project: project(root), harnessID: "agy", account: nil)
        #expect(a.sources.first { $0.path.hasSuffix("/GEMINI.md") && $0.scope == .project }?.load == .launch)
        #expect(a.sources.first { $0.path == root + "/AGENTS.md" }?.load == .ignored)
        let p = resolver(home).resolve(project: project(root), harnessID: "pi", account: nil)
        #expect(p.sources.contains { $0.path == home + "/.pi/agent/AGENTS.md" } && p.sources.contains { $0.path == root + "/AGENTS.md" })
    }

    @Test func globMatcher() {
        let m = GlobMatcher(patterns: [".env*", "!.env.example", "config/*.json", "/top.txt", "build/"])
        #expect(m.matches(".env") && m.matches("sub/.env.local") && !m.matches(".env.example"))
        #expect(m.matches("config/a.json") && !m.matches("config/x/a.json"))
        #expect(m.matches("top.txt") && !m.matches("sub/top.txt"))
        #expect(m.matches("build/out.o"))
        #expect(GlobMatcher(patterns: ["src/**/*.{ts,tsx}"]).matches("src/a/b/c.tsx"))
    }
}

@Suite struct LintTests {
    func linter(_ home: String) -> InstructionLinter { InstructionLinter(git: Git(runner: realRunner), home: home) }
    func rules(_ f: [LintFinding]) -> Set<String> { Set(f.map(\.ruleID)) }

    @Test func sizeRules() async {
        let root = await makeRepo(), home = tempDir("home")
        write(root + "/CLAUDE.md", (1...210).map { "line number \($0)" }.joined(separator: "\n"))
        write(root + "/AGENTS.md", String(repeating: "x", count: 41 * 1024))
        let f = await linter(home).lint(project: project(root))
        #expect(f.contains { $0.ruleID == "too-many-lines" && $0.path.hasSuffix("CLAUDE.md") })
        #expect(f.contains { $0.ruleID == "file-too-large" && $0.path.hasSuffix("AGENTS.md") })
    }

    @Test func importRules() async {
        let root = await makeRepo(), home = tempDir("home")
        write(root + "/CLAUDE.md", "@missing.md\n@h1.md\n")
        for i in 1...5 { write(root + "/h\(i).md", "t\n@h\(i + 1).md\n") }
        write(root + "/h6.md", "end\n")
        let f = await linter(home).lint(project: project(root))
        #expect(f.contains { $0.ruleID == "broken-import" && $0.line == 1 })
        #expect(f.contains { $0.ruleID == "import-depth" && $0.path.hasSuffix("h4.md") })
    }

    @Test func deadReferenceAndFix() async throws {
        let root = await makeRepo(), home = tempDir("home")
        write(root + "/src/real.swift", "x")
        write(root + "/CLAUDE.md", "keep\nUse `src/real.swift` and `Foo/Bar.swift` here\nrun `swift build` or `a/b` ok\n```\n`Nope/Fence.swift`\n```\n")
        let f = await linter(home).lint(project: project(root))
        let dead = f.filter { $0.ruleID == "dead-reference" }
        #expect(dead.count == 1 && dead[0].line == 2 && dead[0].fixTitle == "Remove line")
        try linter(home).apply(project: project(root), fixID: try #require(dead[0].fixID))
        let after = try String(contentsOfFile: root + "/CLAUDE.md", encoding: .utf8)
        #expect(!after.contains("Foo/Bar.swift") && after.hasPrefix("keep\nrun"))
        #expect(throws: WorkspaceError.self) { try linter(home).apply(project: project(root), fixID: "remove-line:1:/etc/hosts") }
    }

    @Test func duplicatesAcrossFiles() async {
        let root = await makeRepo(), home = tempDir("home")
        write(root + "/CLAUDE.md", "Always run the tests first\nunique one here\n")
        write(root + "/.claude/CLAUDE.md", "Always run the tests first\n")
        let f = await linter(home).lint(project: project(root))
        let d = f.filter { $0.ruleID == "duplicate-line" }
        #expect(d.count == 1 && d[0].severity == .info && d[0].path.hasSuffix(".claude/CLAUDE.md"))
    }

    @Test func localNotIgnoredFix() async throws {
        let root = await makeRepo(), home = tempDir("home")
        write(root + "/CLAUDE.local.md", "mine\n")
        var f = await linter(home).lint(project: project(root))
        let finding = try #require(f.first { $0.ruleID == "local-not-ignored" })
        try linter(home).apply(project: project(root), fixID: try #require(finding.fixID))
        let gi = try String(contentsOfFile: root + "/.gitignore", encoding: .utf8)
        #expect(gi.contains("CLAUDE.local.md"))
        f = await linter(home).lint(project: project(root))
        #expect(!f.contains { $0.ruleID == "local-not-ignored" })
    }

    @Test func globNoMatch() async {
        let root = await makeRepo(), home = tempDir("home")
        write(root + "/src/a.ts", "x")
        write(root + "/.claude/rules/ok.md", "---\npaths: src/**/*.ts\n---\nok\n")
        write(root + "/.claude/rules/bad.md", "---\npaths:\n  - \"lib/**/*.rb\"\n---\nbad\n")
        let f = await linter(home).lint(project: project(root)).filter { $0.ruleID == "glob-no-match" }
        #expect(f.count == 1 && f[0].path.hasSuffix("bad.md") && f[0].line == 2)
    }

    @Test func openCodeDoubleLoad() async {
        let root = await makeRepo(), home = tempDir("home")
        write(root + "/CLAUDE.md", "x\n"); write(home + "/.claude/CLAUDE.md", "g\n")
        let f = await linter(home).lint(project: project(root))
        let d = f.first { $0.ruleID == "opencode-double-load" }
        #expect(d?.severity == .info && d?.fixID == nil)
    }
}
