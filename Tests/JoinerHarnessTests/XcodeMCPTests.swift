import Foundation
import Testing
import JoinerProtocol
@testable import JoinerHarness

struct XcodeMCPTests {
    @Test func buildTestAndRunToolsTakeTheBuildSlot() {
        let build = XcodeMCP.heavyCommand(forTool: "mcp__xcode__BuildProject")
        #expect(build == "xcodebuild build (Xcode MCP BuildProject)")
        #expect(XcodeMCP.heavyCommand(forTool: "mcp__xcode__RunSomeTests")?.hasPrefix("xcodebuild test") == true)
        // Reading and searching stay ungated, and so does another server's tool of the same name.
        #expect(XcodeMCP.heavyCommand(forTool: "mcp__xcode__XcodeRead") == nil)
        #expect(XcodeMCP.heavyCommand(forTool: "mcp__other__BuildProject") == nil)
    }

    @Test func preToolUseFromXcodeBuildCarriesTheCommand() {
        let s = Session(projectID: "p", harnessID: "claude", title: "a", cwd: "/tmp")
        let o = HookParser.parseClaude(event: "PreToolUse", json: ["tool_name": "mcp__xcode__BuildProject", "tool_input": [:]], session: s)
        #expect(o.heavyCommand == "xcodebuild build (Xcode MCP BuildProject)")
    }

    /// Every Xcode 27 tool that builds or runs takes the build slot; the cheap ones stay ungated.
    @Test func gatingListCoversEveryBuildingTool() {
        for tool in ["BuildProject", "RunProject", "RunAllTests", "RunSomeTests", "RenderPreview", "RunCodeSnippet",
                     "DeviceInteractionInstallAndRun"] {
            let cmd = XcodeMCP.heavyCommand(forTool: XcodeMCP.toolPrefix + tool)
            #expect(cmd?.contains("xcodebuild ") == true, "\(tool)")
            #expect(XcodeMCP.heavyTools.contains(tool), "\(tool)")
        }
        for tool in ["GetBuildLog", "GetTestList", "StopProject", "GetConsoleOutput", "InvokeDebuggerCommand",
                     "XcodeRefreshCodeIssuesInFile", "XcodeListNavigatorIssues", "DocumentationSearch", "GetTopCrashIssues",
                     "DeviceInteractionSynthesize", "DeviceInteractionEndSession"] {
            #expect(XcodeMCP.heavyCommand(forTool: XcodeMCP.toolPrefix + tool) == nil, "\(tool)")
            #expect(!XcodeMCP.heavyTools.contains(tool), "\(tool)")
        }
    }

    /// Tools that may boot a simulator ask for a device lease; RunProject asks for both.
    @Test func deviceToolsAskForALease() throws {
        let start = try #require(XcodeMCP.heavyCommand(forTool: "mcp__xcode__DeviceInteractionStartSession",
                                                       input: ["deviceIdentifier": "iPhone 17 Pro"]))
        #expect(XcodeMCP.deviceRequest(in: start) == "iPhone 17 Pro")
        let current = try #require(XcodeMCP.heavyCommand(forTool: "mcp__xcode__DeviceInteractionStartWorkspaceSession"))
        #expect(XcodeMCP.deviceRequest(in: current) == "")
        // An empty identifier only lists the targets: nothing boots, nothing is gated.
        #expect(XcodeMCP.heavyCommand(forTool: "mcp__xcode__DeviceInteractionStartSession", input: ["deviceIdentifier": ""]) == nil)
        let run = try #require(XcodeMCP.heavyCommand(forTool: "mcp__xcode__RunProject"))
        #expect(XcodeMCP.deviceRequest(in: run) == "")
        #expect(run.contains("xcodebuild build (Xcode MCP RunProject)"))
        #expect(XcodeMCP.deviceRequest(in: "xcodebuild build (Xcode MCP BuildProject)") == nil)
        #expect(XcodeMCP.endsDeviceUse("mcp__xcode__DeviceInteractionEndSession"))
        #expect(XcodeMCP.endsDeviceUse("mcp__xcode__StopProject"))
        #expect(!XcodeMCP.endsDeviceUse("mcp__xcode__BuildProject"))
    }

    @Test func preToolUseFromADeviceSessionCarriesTheDevice() {
        let s = Session(projectID: "p", harnessID: "claude", title: "a", cwd: "/tmp")
        let o = HookParser.parseClaude(event: "PreToolUse", json: ["tool_name": "mcp__xcode__DeviceInteractionStartSession",
                                                                   "tool_input": ["deviceIdentifier": "ABCD"]], session: s)
        #expect(o.heavyCommand.flatMap(XcodeMCP.deviceRequest(in:)) == "ABCD")
    }

    /// The note steers agents to the tools that need no build, and stays short.
    @Test func instructionsNameTheNoBuildTools() {
        for name in ["XcodeRefreshCodeIssuesInFile", "DocumentationSearch", "RenderPreview", "DeviceInteractionEndSession"] {
            #expect(XcodeMCP.instructions.contains(name), "\(name)")
        }
        #expect(XcodeMCP.instructions.count < 340)
        #expect(!XcodeMCP.instructions.contains("\u{2014}"))
    }

    @Test func statusLineSaysWhetherHeadlessIsOn() {
        #expect(XcodeMCP.headlessEnabled(statusOutput: "Permission: enabled\nmcp-server: not running\n"))
        #expect(!XcodeMCP.headlessEnabled(statusOutput: "Permission: disabled\nmcp-server: not running\n"))
        #expect(!XcodeMCP.headlessEnabled(statusOutput: ""))
    }

    @Test func mcpConfigAddsTheBridgeOnlyWhenAvailable() {
        let plain = HarnessRegistry.claudeMCPConfig(command: ["/j", "mcp"])
        #expect((plain["mcpServers"] as? [String: Any])?.keys.sorted() == ["joiner"])
        let a = XcodeMCP.Availability(bridgePath: "/X/usr/bin/mcpbridge", developerDir: "/X")
        let both = HarnessRegistry.claudeMCPConfig(command: ["/j", "mcp"], xcode: a)
        let xcode = (both["mcpServers"] as? [String: Any])?["xcode"] as? [String: Any]
        #expect(xcode?["command"] as? String == "/X/usr/bin/mcpbridge")
        #expect((xcode?["env"] as? [String: String])?["DEVELOPER_DIR"] == "/X")
    }

    @Test func appleProjectsWantIt() {
        let s = Session(projectID: "p", harnessID: "claude", title: "a", cwd: "/tmp")
        #expect(XcodeMCP.wanted(project: Project(name: "a", kind: .ios, rootPath: "/a"), session: s))
        #expect(XcodeMCP.wanted(project: Project(name: "a", kind: .mac, rootPath: "/a"), session: s))
        #expect(!XcodeMCP.wanted(project: Project(name: "a", kind: .web, rootPath: "/a"), session: s))
    }

    @Test func gatedMatchersCoverBashAndXcodeBuilds() throws {
        let m = HarnessRegistry.preToolUseMatchers(gated: HarnessRegistry.gatedToolNames)
        let sync = try Regex(m.sync), async = try Regex(m.async)
        for name in ["Bash", "mcp__xcode__BuildProject", "mcp__xcode__RunAllTests", "mcp__xcode__RunProject",
                     "mcp__xcode__DeviceInteractionStartSession"] {
            #expect(name.wholeMatch(of: sync) != nil && name.wholeMatch(of: async) == nil, "\(name)")
        }
        for name in ["Read", "mcp__xcode__XcodeRead", "mcp__joiner__system_status"] {
            #expect(name.wholeMatch(of: async) != nil, "\(name)")
        }
    }
}
