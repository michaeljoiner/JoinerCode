import Foundation
import JoinerBrowser
import JoinerProtocol

// Daemon-side browser tools. When Chrome is installed the daemon runs every `browser_*` tool itself
// through the CDP engine in JoinerBrowser; `preview_*` (dev servers) always run here.
extension JoinerToolRouter {
    func dispatchBrowserExtra(name: String, args a: ToolArgs, session: SessionID?) async throws -> ToolOutput? {
        guard BrowserEngine.toolNames.contains(name) else { return nil }
        let result = await BrowserEngine.shared.call(
            name: name, args: JSONObject(a.raw), session: session.map { "\($0)" }, projectRoot: projectRoot(session))
        let blocks: [ToolOutput.Block] = result.blocks.map {
            switch $0 {
            case .text(let t): return .text(t)
            case .image(let d, let m): return .image(d, mimeType: m)
            }
        }
        // browser_tabs carries a structured copy; the MCP bridge lifts it into `structuredContent`.
        return ToolOutput(ok: result.ok, blocks: blocks, structuredJSON: result.structuredJSON)
    }
}
