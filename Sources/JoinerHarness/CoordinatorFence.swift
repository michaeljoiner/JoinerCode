import Foundation
import JoinerProcess
import JoinerProtocol

/// What keeps a coordinator that isn't Claude read-only. Claude's fence is its tool flags plus a hook
/// (`CoordinatorTools`); these agents have no such hook, so each one uses what the program itself enforces.
/// Checked on 2026-12-21 by driving the real programs with a scripted model that tried to write: Codex
/// 0.179.0 (terminal and app-server), OpenCode 2 beta-19271 and Pi 1.11.0.
///
/// Not here: Antigravity (its deny rules were not enforced under `agy acp`,
/// github.com/google-antigravity/antigravity-cli/issues/1785) and Gemini CLI (it gets no JoinerCode tools).
public enum CoordinatorFence {
    // MARK: Codex

    /// macOS itself blocks writes and the network for the commands and patches Codex runs. Approval stays
    /// `never`, so nothing can ask its way out. Everything is a `-c` override: `codex app-server` (chat)
    /// takes those and no other flag.
    ///
    /// MCP servers run outside that sandbox. JoinerCode's own needs its approval mode set, since Codex
    /// refuses a tool that changes something when it is sandboxed and may not ask; every other one
    /// (`others`) is switched off.
    public static func codexArgs(others: [String], server: String = "joiner") -> [String] {
        var c = [#"sandbox_mode="read-only""#, #"approval_policy="never""#,
                 "mcp_servers.\(server).default_tools_approval_mode=\"approve\"", "agents.enabled=false"]
        c += codexFeaturesOff.map { "features.\($0)=false" }
        c += others.filter { $0 != server }.map { "mcp_servers.\($0).enabled=false" }
        return c.flatMap { ["-c", $0] }
    }

    /// Subagents, and tools that act outside the sandbox.
    static let codexFeaturesOff = ["multi_agent", "multi_agent_v2", "apps", "plugins", "browser_use", "computer_use",
                                   "in_app_browser", "image_generation"]

    /// The owner's other MCP servers, as Codex reads them for this folder and account. Throws when they
    /// can't be read: a coordinator that might reach one is not started.
    static func codexServers(executable: String, environment: [String: String], cwd: String) throws -> [String] {
        let r = ChildProcess.runBlocking(ChildProcessSpec(
            executable: executable, arguments: ["-c", "features.plugins=false", "mcp", "list", "--json"],
            environment: ProcessInfo.processInfo.environment.merging(environment) { _, new in new },
            currentDirectory: cwd, timeout: .seconds(10)))
        guard r.exitCode == 0, let names = codexServerNames(r.stdout) else {
            throw HarnessError.io("Codex can't coordinate right now: JoinerCode couldn't read its list of MCP servers "
                                  + "(codex mcp list), so it can't switch them off.")
        }
        // The override is a dotted path: a name outside Codex's own rule can't be switched off by one.
        if let odd = names.first(where: { $0.contains { !($0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-")) } }) {
            throw HarnessError.io("Codex can't coordinate while the MCP server \"\(odd)\" is set up: JoinerCode can't switch it off.")
        }
        return names
    }

    static func codexServerNames(_ json: Data) -> [String]? {
        guard let list = (try? JSONSerialization.jsonObject(with: json)) as? [[String: Any]] else { return nil }
        let names = list.compactMap { $0["name"] as? String }
        return names.count == list.count ? names : nil
    }

    // MARK: OpenCode 2

    /// Everything denied, then reading, questions and JoinerCode's tools allowed; the last matching rule
    /// wins. A denied tool isn't offered to the model at all, and Code Mode (`execute`) only reaches allowed
    /// ones. The rules go on the built-in agents too, because an agent's own rules come after the global ones.
    static func opencode2(_ cfg: inout [String: Any], server: String = "joiner") {
        let rules = [["action": "*", "resource": "*", "effect": "deny"]]
            + (["read", "glob", "grep", "list", "question", "external_directory", "execute", server + "_*"])
                .map { ["action": $0, "resource": "*", "effect": "allow"] }
        cfg["permissions"] = rules
        cfg["agents"] = ["build": ["permissions": rules], "plan": ["permissions": rules]]
        cfg["default_agent"] = "build"
    }

    // MARK: Pi

    /// An allowlist: Pi's reading tools and JoinerCode's server. Code Mode is always on, whatever the
    /// capability switch says: Pi 1.11.0 only offers MCP tools through it, so without it the coordinator
    /// couldn't start an agent. Its scripts can only call the tools on this list.
    static func piArgs(server: String = "joiner") -> [String] {
        ["--tools", "read,grep,find,ls,codemode,tool_search,mcp__\(server)__*"]
    }
}
