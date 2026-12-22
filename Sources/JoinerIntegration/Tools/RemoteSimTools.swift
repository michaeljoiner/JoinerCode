import Foundation
import JoinerAppDev
import JoinerDaemonKit
import JoinerProtocol
import JoinerSystem
import Synchronization

/// Simulators on the owner's other Macs. `sim_boot` with a udid of `<host>/<udid>` boots one there if that Mac
/// has room; the usual screen tools then take the same udid. They run in a second router whose commands go
/// over ssh (`RemoteSimRunner`), so refs, screen diffs and waits work as they do for a simulator here.
enum RemoteSimRouting {
    /// Tools that only need `simctl` and `axe`, with nothing kept running and no files on the other Mac.
    static let tools: Set<String> = [
        "sim_install", "sim_launch", "sim_terminate", "sim_open_url", "sim_screenshot", "sim_type", "sim_swipe", "sim_status_bar",
        "sim_dynamic_type", "sim_push", "sim_location", "sim_privacy", "sim_home",
        "ui_tree", "ui_tap", "ui_type", "ui_wait_for", "ui_assert", "app_logs", "device_appearance",
    ]
    /// From the Mac app only (`JoinerToolRouter.appOnlyTools`).
    static let appTools: Set<String> = ["device_hold"]
    private static let routers = Mutex<[RemoteSimRef: JoinerToolRouter]>([:])

    /// One router per simulator, so the refs from its last `ui_tree` are remembered.
    static func router(_ ref: RemoteSimRef, make: () throws -> JoinerToolRouter) rethrows -> JoinerToolRouter {
        if let r = routers.withLock({ $0[ref] }) { return r }
        let r = try make()
        return routers.withLock { all in
            if let have = all[ref] { return have }
            all[ref] = r
            return r
        }
    }
    static func existing(_ ref: RemoteSimRef) -> JoinerToolRouter? { routers.withLock { $0[ref] } }
    static func forget(_ ref: RemoteSimRef) { routers.withLock { $0[ref] = nil } }

    /// The simulators on other Macs the owner has taken over.
    static func held() async -> [String] {
        var out: [String] = []
        for (ref, r) in routers.withLock({ $0 }) where await r.state.edit({ !$0.holds.isEmpty }) { out.append(ref.description) }
        return out
    }
}

extension JoinerToolRouter {
    func dispatchRemoteSim(name: String, args a: ToolArgs, session: SessionID?) async throws -> ToolOutput? {
        guard let key = ["udid", "device"].first(where: { (a.raw[$0] as? String)?.contains("/") == true }),
              let text = a.raw[key] as? String, var ref = RemoteSimRef(text), let sims = BuildHosts.sims,
              let host = sims.service.hosts().first(where: { $0.name.caseInsensitiveCompare(ref.host) == .orderedSame }) else { return nil }
        ref.host = host.name
        do {
            // What the owner took over stays theirs, whichever tool an agent tries.
            try await RemoteSimRouting.existing(ref)?.checkTakeover(ref.udid)
            switch name {
            case "sim_boot":
                let request = try simModeRequest(a)
                let who = session.flatMap { SessionNames.name($0) } ?? "the JoinerCode app"
                // Already running: keep its refs and the owner's hold.
                if !(await sims.running().contains { $0.ref == ref }) { RemoteSimRouting.forget(ref) }
                let i = try await sims.boot(ref, session: session, label: String(who.prefix(80)), mode: request.mode?.rawValue, keep: request.keep)
                return .text("Booted \(i.name) (\(i.mode)) on \(ref.host). Use udid \(ref) with sim_install, sim_launch, sim_screenshot, ui_tree, ui_tap and the other screen tools. "
                             + "Call sim_shutdown when finished; it also shuts down when your session ends, after 15 minutes unused, or if the connection drops.")
            case "sim_shutdown":
                try await sims.shutdown(ref, session: session)
                RemoteSimRouting.forget(ref)
                return .text("Shut down \(ref).")
            case "device_viewing":
                // The open frame stream is what keeps it from counting as unused; this only marks it used.
                _ = try await sims.use(ref, session: session)
                return .text("Noted.")
            default: break
            }
            guard RemoteSimRouting.tools.contains(name) || RemoteSimRouting.appTools.contains(name) else {
                throw ToolError("\(name) doesn't work on a simulator on another Mac. These do: " + RemoteSimRouting.tools.sorted().joined(separator: ", ") + ".")
            }
            let info = try await sims.use(ref, session: session)
            let there = try RemoteSimRouting.router(ref) {
                // Its own admission controller: leases here say nothing about devices there.
                JoinerToolRouter(admission: AdmissionController(), runner: try sims.runner(for: ref), credentials: credentials,
                                 http: http, playCredentials: playCredentials, projectRoot: projectRoot, messages: sendMessage)
            }
            var raw = a.raw
            raw[key] = ref.udid
            if name == "device_hold" { raw["name"] = "\(info.name) on \(ref.host)" }
            var out = try await there.dispatch(name: name, args: ToolArgs(raw), session: session)
            // The agent must keep using the full name: the bare udid means a simulator here.
            out.blocks = out.blocks.map { b in
                if case .text(let t) = b { return .text(t.replacingOccurrences(of: ref.udid, with: ref.description)) }
                return b
            }
            return out
        } catch let e as BuildHostError { throw ToolError(e.message) }
    }

    func remoteSimsTool(_ a: ToolArgs) async throws -> ToolOutput {
        guard let sims = BuildHosts.sims else { return .text(Self.noBuildHosts) }
        let running = await sims.running()
        let only = try a.optString("host").flatMap { $0.isEmpty ? nil : $0 }
        func line(_ i: RemoteSims.Info) -> String {
            "\(i.ref) | \(i.name) | running, \(i.mode)" + (i.session.map { ", held by " + (SessionNames.name($0) ?? "\($0)") } ?? "")
        }
        if try a.bool("bootedOnly", default: false) {
            let shown = running.filter { only == nil || $0.ref.host.caseInsensitiveCompare(only ?? "") == .orderedSame }
            return .text(shown.isEmpty ? "No simulators are running on other Macs." : shown.map(line).joined(separator: "\n"))
        }
        let lists: [RemoteSims.HostList]
        do { lists = try await sims.list(host: only) } catch let e as BuildHostError { throw ToolError(e.message) }
        guard !lists.isEmpty else { return .text(Self.noBuildHosts) }
        return .text(lists.map { l -> String in
            guard let s = l.sims else { return "\(l.host.name): \(l.problem ?? "no answer")" }
            var head = "\(l.host.name): \(l.memoryGB) GB of memory"
            if !l.hasSimslim { head += ", no simslim" + (l.memoryGB < 12 ? " (needed there: \(SimSlim.installHint))" : "") }
            if !l.hasAXe { head += ", no AXe, so ui_tree and ui_tap won't work (\(SimulatorUI.installHint))" }
            let rows = s.devices.filter(\.isAvailable).map { d -> String in
                if let i = running.first(where: { $0.ref.host == l.host.name && $0.ref.udid == d.udid }) { return line(i) }
                return "\(l.host.name)/\(d.udid) | \(d.name) | \(s.runtime(for: d)?.name ?? "?") | " + (d.isBooted ? "booted by someone at that Mac" : d.state)
            }
            return ([head] + (rows.isEmpty ? ["(no simulators)"] : rows)).joined(separator: "\n")
        }.joined(separator: "\n\n"))
    }

    // MARK: Moving an agent

    /// Only the owner: the Mac app, or `joiner remote move` in their own terminal. An agent's call is refused.
    func agentMoveTool(_ a: ToolArgs, _ session: SessionID?) async throws -> ToolOutput {
        guard session == nil else {
            throw ToolError("Only the owner can move an agent. They can run: joiner remote move SESSION HOST in a terminal of their own.")
        }
        guard let moves = BuildHosts.moves else { return .fail("No build computers are set up. Add one with: joiner remote add NAME HOST") }
        func json(_ m: AgentMove) -> [String: Any] {
            ["id": m.id, "session": m.sessionID, "title": m.title, "host": m.host, "cwd": m.cwd, "state": m.state.rawValue]
        }
        do {
            switch try a.string("action") {
            case "move":
                let id = try a.string("session"), host = try a.string("host")
                let source: AgentMoveHub.Source
                switch await AgentMoveHub.source(id) {
                case .no(let why): return .fail(why)
                case .source(let s): source = s
                }
                if source.working, try !a.bool("now", default: false) {
                    return .fail("\(source.title) is working. Wait until it is done, or add --now to stop it mid-turn.")
                }
                let out = try await moves.move(.init(sessionID: id, title: source.title, cwd: source.cwd, conversationID: source.conversationID,
                                                     transcript: URL(fileURLWithPath: source.transcriptPath)), to: host) {
                    guard await AgentMoveHub.stop(id) else { throw BuildHostError("\(source.title) did not stop, so nothing was moved.") }
                }
                let m = out.move, w = out.work
                var lines = ["Moved \(m.title) to \(m.host): \(m.cwd), branch \(w.branch), \(ByteCountFormatter.string(fromByteCount: Int64(w.bytes), countStyle: .file)) of git data."]
                if !w.leftOut.isEmpty { lines.append("Left out because they look like secrets (copy them yourself if it needs them): " + Self.some(w.leftOut)) }
                if !w.committedSecrets.isEmpty { lines.append("Already committed, so they went along with the history: " + Self.some(w.committedSecrets)) }
                lines += w.notes
                lines.append("Open it there: joiner remote resume \(m.id)")
                lines.append("The agent here is stopped and unchanged. Once you're happy: joiner remote confirm \(m.id). To take the copy back out: joiner remote cancel \(m.id), then resume the agent here.")
                return .structured(lines.joined(separator: "\n"), json(m).merging(["leftOut": w.leftOut]) { x, _ in x })
            case "list":
                let all = await moves.all()
                if all.isEmpty { return .text("No agents have been moved.") }
                return .structured(all.reversed().map { "\($0.id) | \($0.title) | \($0.host):\($0.cwd) | \($0.state.rawValue)" }.joined(separator: "\n"),
                                   ["moves": all.map(json)])
            case "resume":
                let m = try await moves.find(try a.string("move"))
                guard m.state != .cancelled else { return .fail("Move \(m.id) was cancelled; the agent is here.") }
                return .structured("Opens \(m.title) on \(m.host).", ["argv": try moves.resumeArgv(m)])
            case "confirm":
                let m = try await moves.confirm(try a.string("move"))
                return .structured("Confirmed. \(m.title) lives on \(m.host) now. The stopped agent here is kept; close its tab when you don't need it.", json(m))
            case "cancel":
                let m = try await moves.cancel(try a.string("move"))
                return .structured("Took the copy of \(m.title) off \(m.host). Resume the agent here to carry on.", json(m))
            default: throw ToolError("action is move, list, resume, confirm or cancel.")
            }
        } catch let e as BuildHostError { return .fail(e.message) }
    }

    private static func some(_ p: [String]) -> String {
        p.prefix(12).joined(separator: ", ") + (p.count > 12 ? " and \(p.count - 12) more" : "")
    }
}
