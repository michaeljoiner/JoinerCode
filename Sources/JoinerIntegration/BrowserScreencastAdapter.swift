import Foundation
import JoinerBrowser
import JoinerDaemonKit

/// Feeds the Mac app's browser pane from the daemon's headless Chrome: tab lists, JPEG frames and input.
public final class BrowserScreencastAdapter: BrowserScreencaster, @unchecked Sendable {
    private let engine: BrowserEngine
    private let lock = NSLock()
    private var viewportCache: [String: (size: (w: Double, h: Double), revision: Int, at: Date)] = [:]

    public init(engine: BrowserEngine = .shared) { self.engine = engine }

    public var isAvailable: Bool { BrowserEngine.isAvailable }

    public func contextIDs() async -> [String] { await engine.contextIDs() }

    private func requireContext(_ sid: String) async throws -> BrowserContext {
        guard await engine.contextIDs().contains(sid) else { throw BrowserError("No browser context for \(sid).") }
        return try await engine.context(session: sid)
    }

    public func tabs(sessionID: String) async throws -> [BrowserTabInfo] {
        let ctx = try await requireContext(sessionID)
        let ids = await ctx.tabIDs()
        guard !ids.isEmpty else { return [] }
        let activeID = try? await engine.tabInfo(contextID: sessionID, tabID: nil).id
        var out: [BrowserTabInfo] = []
        for id in ids {
            if let t = try? await engine.tabInfo(contextID: sessionID, tabID: id) {
                out.append(BrowserTabInfo(id: t.id, url: t.url, title: t.title, active: t.id == activeID))
            }
        }
        return out
    }

    public func screencast(sessionID: String, tabID: Int?, maxWidth: Int) async throws -> AsyncStream<ScreencastRecord> {
        try await engine.screencast(contextID: sessionID, tabID: tabID, maxWidth: maxWidth)
    }

    public func input(sessionID: String, tabID: Int?, event e: BrowserInputEvent) async throws {
        switch e.kind {
        case .mouse:
            var x = e.x ?? 0, y = e.y ?? 0
            if let nx = e.nx, let ny = e.ny {
                let size = try await viewportSize(sessionID, tabID)
                x = nx * size.w; y = ny * size.h
            }
            let type: String
            switch e.type {
            case "down": type = "mousePressed"
            case "up": type = "mouseReleased"
            case "wheel": type = "mouseWheel"
            default: type = "mouseMoved"
            }
            try await engine.forwardMouse(contextID: sessionID, tabID: tabID, type: type, x: x, y: y, button: e.button,
                                          clickCount: e.clickCount, deltaX: e.deltaX, deltaY: e.deltaY, modifiers: e.modifiers)
        case .key:
            let type: String
            switch e.type {
            case "up": type = "keyUp"
            case "char": type = "char"
            default: type = e.text == nil ? "rawKeyDown" : "keyDown"
            }
            try await engine.forwardKey(contextID: sessionID, tabID: tabID, type: type, key: e.key, code: e.code, text: e.text,
                                        keyCode: e.keyCode, modifiers: e.modifiers)
        case .text:
            guard let t = e.text, !t.isEmpty else { return }
            try await engine.forwardText(contextID: sessionID, tabID: tabID, text: t)
        }
    }

    /// CSS size of the page viewport. The last screencast frame's metadata gives it with no page
    /// script; without a frame (or right after an emulation change) the page is asked once, and that
    /// answer is cached until the context's emulation changes or 3 s pass.
    private func viewportSize(_ sid: String, _ tab: Int?) async throws -> (w: Double, h: Double) {
        if let s = await engine.viewportSize(contextID: sid, tabID: tab) { return s }
        let key = "\(sid)#\(tab ?? -1)"
        let revision = await engine.emulationRevision(contextID: sid)
        if let c = lock.withLock({ viewportCache[key] }), c.revision == revision, Date().timeIntervalSince(c.at) < 3 { return c.size }
        let ctx = try await requireContext(sid)
        let text = try await ctx.evaluate(tabID: tab, expression: "JSON.stringify([innerWidth, innerHeight])")
        guard let size = Self.parseSize(text) else { throw BrowserError("Could not read the viewport size.") }
        lock.withLock { viewportCache[key] = (size, revision, Date()) }
        return size
    }

    static func parseSize(_ text: String) -> (w: Double, h: Double)? {
        guard let re = try? NSRegularExpression(pattern: #"\[\s*([0-9.]+)\s*,\s*([0-9.]+)\s*\]"#),
              let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let a = Range(m.range(at: 1), in: text), let b = Range(m.range(at: 2), in: text),
              let w = Double(text[a]), let h = Double(text[b]), w > 0, h > 0 else { return nil }
        return (w, h)
    }
}
