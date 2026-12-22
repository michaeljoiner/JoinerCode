import Foundation
import JoinerAppDev
import JoinerDaemonKit
import JoinerHarness
import JoinerProtocol

// The `cu_` tools: background computer use on the Mac (JoinerAppDev `CUEngine`). Returns nil for names this
// file does not own.
extension JoinerToolRouter {
    func dispatchComputerUse(name: String, args a: ToolArgs, session: SessionID?) async throws -> ToolOutput? {
        guard name.hasPrefix("cu_") else { return nil }
        let cu = CUEngine.shared
        let s = session.map { "\($0)" }
        let reply: CUReply
        switch name {
        case "cu_apps": reply = await cu.apps(session: s)
        case "cu_launch":
            guard let s else { throw ToolError("cu_launch needs an agent session.") }
            reply = await cu.launch(session: s, app: try a.string("app"), documentPath: try a.optString("document"))
        case "cu_snapshot":
            reply = await cu.snapshot(session: s, app: try a.optString("app"), window: try a.optString("window"),
                                      ref: try a.optString("ref"), scope: try a.optString("scope"), maxLines: try a.optInt("maxLines"))
        case "cu_screenshot":
            reply = await cu.screenshot(session: s, app: try a.optString("app"), window: try a.optString("window"))
        case "cu_click":
            reply = await cu.click(session: s, app: try a.optString("app"), ref: try a.optString("ref"),
                                   x: try a.optDouble("x"), y: try a.optDouble("y"), space: try a.optString("space"),
                                   button: try a.optString("button"), count: try a.optInt("count"),
                                   window: try a.optString("window"), foreground: try a.bool("foreground", default: false))
        case "cu_type":
            reply = await cu.type(session: s, app: try a.optString("app"), text: try a.string("text"), ref: try a.optString("ref"),
                                  replace: try a.bool("replace", default: false), submit: try a.bool("submit", default: false))
        case "cu_key":
            reply = await cu.key(session: s, app: try a.optString("app"), keys: try a.string("keys"), ref: try a.optString("ref"),
                                 repeatCount: try a.optInt("repeat"))
        case "cu_scroll":
            reply = await cu.scroll(session: s, app: try a.optString("app"), ref: try a.optString("ref"), x: try a.optDouble("x"),
                                    y: try a.optDouble("y"), direction: try a.string("direction"), amount: try a.optDouble("amount"))
        case "cu_menu":
            var path = try a.stringArray("path")
            // "File > New" as one string works too.
            if path.count == 1, path[0].contains(">") { path = path[0].split(separator: ">").map { $0.trimmingCharacters(in: .whitespaces) } }
            reply = await cu.menu(session: s, app: try a.optString("app"), path: path)
        case "cu_wait_for":
            reply = await cu.waitFor(session: s, app: try a.optString("app"), text: try a.optString("text"), ref: try a.optString("ref"),
                                     gone: try a.bool("gone", default: false), timeout: try a.optDouble("timeout"))
        case "cu_release":
            guard let s else { throw ToolError("cu_release needs an agent session.") }
            reply = await cu.release(session: s, app: try a.optString("app"))
        case "cu_status":     // Settings asks joinerd about its own grants (app-only)
            // request: "accessibility", "screen" or "both" asks macOS now (the owner pressed a button);
            // ask: true is the older form, once per joinerd run.
            switch try a.optString("request") {
            case "accessibility": CUPermissions.requestAccessibility()
            case "screen": CUPermissions.requestScreenRecording()
            case "both": CUPermissions.requestAccessibility(); CUPermissions.requestScreenRecording()
            default: if try a.bool("ask", default: false) { _ = CUPermissions.accessibilityAsking }
            }
            reply = .ok(CUPermissions.summary)
        case "cu_stop_all":   // the Mac app's Stop Computer Use (app-only, see `appOnlyTools`)
            let n = await cu.stopAll()
            reply = .ok(n == 0 ? "No agent was using an app." : "Stopped computer use in \(n) app\(n == 1 ? "" : "s").")
        default:
            return .fail("Unknown tool: \(name)")
        }
        var blocks: [ToolOutput.Block] = []
        if let jpeg = reply.jpeg { blocks.append(.image(jpeg, mimeType: "image/jpeg")) }
        blocks.append(.text(reply.text))
        return ToolOutput(ok: reply.ok, blocks: blocks)
    }
}

/// Connects `CUEngine` to the daemon: approval and Stop cards on the session (Mac app and phones), agent
/// names, the owner's fallback switch, and a JSON-lines action log per session.
enum ComputerUseWiring {
    /// How long an approval card waits. Under two minutes, so the agent's tool call returns before Claude
    /// Code moves it to the background.
    static let approvalTimeout: TimeInterval = 110

    static var logDir: URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Logs/JoinerCode/computer-use")
    }

    static func host(daemon: @escaping @Sendable () -> Daemon?, label: @escaping @Sendable (String) -> String?,
                     settingsURL: URL = HarnessPaths.default.capabilitiesURL) -> CUHost {
        CUHost(
            approve: { session, app, warning in
                guard let daemon = daemon() else { return false }
                let card = approvalCard(session: session, agent: label(session), app: app, warning: warning)
                return await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                    Task { _ = await daemon.raiseOwnerCard(card, timeout: approvalTimeout, needsOwner: true) { cont.resume(returning: $0) } }
                }
            },
            showControl: { session, app, onStop in
                guard let daemon = daemon() else { return nil }
                let card = controlCard(session: session, agent: label(session), app: app)
                let id = card.id
                return await daemon.raiseOwnerCard(card, timeout: nil, needsOwner: false) { allowed in
                    if !allowed { onStop(id) }
                }
            },
            endCard: { id in daemon()?.endOwnerCard(id) },
            sessionLabel: label,
            foregroundFallback: { CapabilitySettings.load(from: settingsURL).foregroundFallback == true },
            log: { session, line in appendLog(session: session, line: line) })
    }

    static func approvalCard(session: String, agent: String?, app: String, warning: String?) -> Attention {
        let options = [AttentionOption(id: "allow", label: "Allow", keystrokes: "", isPrimary: warning == nil, role: .allow),
                       AttentionOption(id: "deny", label: "Deny", keystrokes: "", isPrimary: warning != nil, role: .deny)]
        var detail = "It works in the background: your cursor and the app in front stay yours. Allowed until the agent ends; Stop takes it back."
        if let warning { detail = "Warning: \(warning)\n" + detail }
        var a = Attention(sessionID: session, kind: .permission, title: "Let \(agent ?? "this agent") control \(app) this session?",
                          detail: detail, options: options)
        a.risk = .high   // control of another app: never from the lock screen
        return a
    }

    static func controlCard(session: String, agent: String?, app: String) -> Attention {
        let stop = AttentionOption(id: "stop", label: "Stop", keystrokes: "", isPrimary: true, role: .deny)
        return Attention(sessionID: session, kind: .resources, title: "\(agent ?? "An agent") is using \(app) in the background",
                         detail: "Stop takes \(app) back; the agent has to ask again. Control > Stop Computer Use stops every agent.",
                         options: [stop])
    }

    /// One JSON line per action in `~/Library/Logs/JoinerCode/computer-use/<session>.jsonl`.
    static func appendLog(session: String, line: String) {
        guard !session.isEmpty, !session.contains("/") else { return }
        let fm = FileManager.default
        try? fm.createDirectory(at: logDir, withIntermediateDirectories: true)
        let url = logDir.appending(path: "\(session).jsonl")
        let data = Data((line + "\n").utf8)
        if let h = try? FileHandle(forWritingTo: url) {
            defer { try? h.close() }
            _ = try? h.seekToEnd()
            try? h.write(contentsOf: data)
        } else {
            try? data.write(to: url)
        }
    }
}
