import Foundation
import Testing
import JoinerProtocol
@testable import JoinerMCP

@Suite struct RemoteCLITests {
    @Test func oneArgumentIsAShellLineAndSeveralAreArgv() throws {
        guard case .run(let line) = try RemoteCLI.parse(["run", "--", "swift build && swift test"]).get() else { Issue.record("not run"); return }
        #expect(line == ["command": .string("swift build && swift test")])
        guard case .run(let argv) = try RemoteCLI.parse(["run", "--host", "mini", "--pull", "build/A.app", "--pull", "out.log", "--timeout", "600",
                                                         "--", "swift", "test", "--filter", "it's $HOME"]).get() else { Issue.record("not run"); return }
        #expect(argv == ["host": .string("mini"), "timeoutSeconds": .double(600),
                         "pull": .array([.string("build/A.app"), .string("out.log")]),
                         "argv": .array(["swift", "test", "--filter", "it's $HOME"].map(JSONValue.string))])
    }

    @Test func runNeedsADashDashAndACommand() {
        #expect((try? RemoteCLI.parse(["run", "swift", "build"]).get()) == nil)
        #expect((try? RemoteCLI.parse(["run", "--"]).get()) == nil)
        #expect((try? RemoteCLI.parse(["run", "--host", "--", "x"]).get()) == nil)
        #expect((try? RemoteCLI.parse(["run", "--bogus", "--", "x"]).get()) == nil)
        #expect((try? RemoteCLI.parse([]).get()) == nil)
    }

    @Test func addParsesOptionsAndUserAtHost() throws {
        guard case .add(let h) = try RemoteCLI.parse(["add", "mini", "dev@Sams-Mac-mini.local", "--key", "~/.ssh/k"]).get() else {
            Issue.record("not add"); return
        }
        #expect(h == BuildHost(name: "mini", hostname: "Sams-Mac-mini.local", user: "dev", keyPath: "~/.ssh/k"))
        guard case .add(let p) = try RemoteCLI.parse(["add", "studio", "10.0.0.5", "--user", "me", "--port", "2222", "--root", "/Volumes/B/jc"]).get() else {
            Issue.record("not add"); return
        }
        #expect(p.port == 2222 && p.user == "me" && p.remoteRoot == "/Volumes/B/jc")
        #expect((try? RemoteCLI.parse(["add", "mini"]).get()) == nil)
        #expect((try? RemoteCLI.parse(["add", "mini", "bad host"]).get()) == nil)
    }

    @Test func otherVerbs() throws {
        #expect(try RemoteCLI.parse(["ls"]).get() == .list(refresh: false))
        #expect(try RemoteCLI.parse(["ls", "--refresh"]).get() == .list(refresh: true))
        #expect(try RemoteCLI.parse(["test"]).get() == .test(host: nil))
        #expect(try RemoteCLI.parse(["test", "mini"]).get() == .test(host: "mini"))
        #expect(try RemoteCLI.parse(["rm", "mini"]).get() == .remove("mini"))
        #expect(try RemoteCLI.parse(["disable", "mini"]).get() == .setEnabled("mini", false))
    }

    @Test func exitCodeFromStructuredOrText() {
        #expect(RemoteCLI.exitCode(structured: .object(["exitCode": .double(3)]), text: "") == 3)
        #expect(RemoteCLI.exitCode(structured: nil, text: "exit 255: No build Mac named x") == 255)
        #expect(RemoteCLI.exitCode(structured: nil, text: "JoinerCode is not reachable") == nil)
    }

    @Test func catalogHasTheBuildHostTools() throws {
        let run = try #require(ToolCatalog.tool(named: "remote_run"))
        #expect(run.group == .system)
        #expect(ToolCatalog.tool(named: "build_hosts")?.annotations.readOnly == true)
        // The CLI's output files are not part of what agents see.
        let props = run.inputSchema["properties"]?.objectValue ?? [:]
        #expect(props["stdoutFile"] == nil && props["command"] != nil && props["pull"] != nil)
        #expect(SkillPack.basics.markdown.contains("remote run"))
    }
}
