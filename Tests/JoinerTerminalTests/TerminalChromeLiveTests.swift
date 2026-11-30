import AppKit
import CoreImage
import Foundation
import GhosttyTerminal
import IOSurface
import Testing
@testable import JoinerTerminal

// Live checks for the terminal's extras on real Ghostty surfaces in an offscreen window, gated like
// the rest of LiveGhosttySurfaceTests. JOINER_TERMINAL_SNAPSHOTS=<dir> also writes PNGs of each style.

private enum LiveChrome {
    static let env = ProcessInfo.processInfo.environment
    static var snapshotDir: URL? { env["JOINER_TERMINAL_SNAPSHOTS"].map { URL(fileURLWithPath: $0) } }
}

/// What an agent's terminal typically shows, with ANSI colors.
private let sample: String = {
    let e = "\u{1B}["
    return [
        "\(e)38;5;208m╭─\(e)0m \(e)1mClaude Code\(e)0m  \(e)2m~/Websites/JoinerCode\(e)0m",
        "",
        "\(e)2m>\(e)0m Make the terminal the only agent view and give it a find bar.",
        "",
        "\(e)32m⏺\(e)0m I'll start with the surface cache, then add the find bar.",
        "",
        "\(e)32m⏺\(e)0m \(e)1mRead\(e)0m(Sources/JoinerTerminal/TerminalSurfaceCache.swift)",
        "  \(e)2m⎿  Read 251 lines\(e)0m",
        "",
        "\(e)32m⏺\(e)0m \(e)1mUpdate\(e)0m(Sources/JoinerTerminal/TerminalView.swift:42)",
        "  \(e)2m⎿  Updated with 3 additions and 1 removal\(e)0m",
        "     \(e)2m40\(e)0m       public var focusRequest: Int?",
        "     \(e)31m41 -     public var isVisible: Bool\(e)0m",
        "     \(e)32m41 +     public var isVisible: Bool = true\(e)0m",
        "     \(e)32m42 +     public var turnActive: Bool?\(e)0m",
        "",
        "\(e)32m⏺\(e)0m \(e)1mBash\(e)0m(scripts/test.sh --filter TerminalStyle)",
        "  \(e)2m⎿  ✔ Test run with 31 tests passed after 0.412 seconds.\(e)0m",
        "",
        "\(e)32m⏺\(e)0m Done. Screenshot saved to marketing/shots/terminal.png, docs at",
        "  \(e)4;34mhttps://ghostty.org/docs/config\(e)0m. \(e)33mWarning:\(e)0m padding needs a new surface.",
        "",
        "\(e)36m✻ Thinking…\(e)0m \(e)2m(esc to interrupt)\(e)0m",
        "",
        "\(e)2m╭" + String(repeating: "─", count: 62) + "╮\(e)0m",
        "\(e)2m│\(e)0m > \(e)7m \(e)0m" + String(repeating: " ", count: 58) + "\(e)2m│\(e)0m",
        "\(e)2m╰" + String(repeating: "─", count: 62) + "╯\(e)0m",
        "  \(e)2m? for shortcuts\(e)0m",
    ].joined(separator: "\r\n")
}()

@MainActor
private final class Recorder: TerminalSurfaceLifecycleDelegate, TerminalSurfaceScrollbarDelegate, TerminalSurfaceSearchDelegate {
    var surface: TerminalSurface?
    var scrollbar: TerminalScrollbar?
    var started = false
    var total: Int?
    func terminalDidAttachSurface(_ surface: TerminalSurface) { self.surface = surface }
    func terminalDidDetachSurface() { surface = nil }
    func terminalDidUpdateScrollbar(_ s: TerminalScrollbar) { scrollbar = s }
    func terminalDidStartSearch(needle: String?) { started = true }
    func terminalDidEndSearch() {}
    func terminalDidUpdateSearchTotal(_ total: Int?) { self.total = total }
    func terminalDidUpdateSearchSelected(_ selected: Int?) {}
}

@MainActor
private func wait(_ timeout: Duration, until done: () -> Bool) async -> Bool {
    let end = ContinuousClock.now + timeout
    while ContinuousClock.now < end {
        if done() { return true }
        try? await Task.sleep(for: .milliseconds(25))
    }
    return done()
}

// In the same serialized suite as the other live surfaces: two suites sharing the one Ghostty app
// in parallel make `nativeCloseStillMissing` see another test's close.
extension LiveGhosttySurfaceTests {
    /// Opens a surface printing `sample`, in a window of `size`.
    private func open(size: NSSize = NSSize(width: 900, height: 560), delegate: any TerminalSurfaceViewDelegate,
                      view given: LinkClickView? = nil, content: NSView? = nil, dark: Bool = true)
        throws -> (NSWindow, LinkClickView, URL) {
        _ = NSApplication.shared
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("jc-term-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("sample.txt")
        try sample.write(to: file, atomically: true, encoding: .utf8)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -4000, y: -4000), size: size),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let view = given ?? LinkClickView(frame: NSRect(origin: .zero, size: size))
        view.delegate = delegate
        view.controller = TerminalEngine.controller
        view.configuration = TerminalSurfaceOptions(backend: .exec, command: "/bin/sh -c 'cat \(file.path); sleep 60'",
                                                    waitAfterCommand: false)
        view.setSurfaceVisible(true)
        content?.frame = NSRect(origin: .zero, size: size)
        window.contentView = content ?? view
        return (window, view, dir)
    }

    private func close(_ window: NSWindow, _ view: LinkClickView, _ dir: URL) async {
        let before = SurfaceRetirement.freed
        SurfaceRetirement.retire(view)
        _ = await wait(.seconds(8)) { SurfaceRetirement.freed > before }
        window.contentView = nil
        window.close()
        try? FileManager.default.removeItem(at: dir)
    }

    /// Every preset's config loads in Ghostty without a diagnostic.
    @Test func presetConfigsLoadCleanly() {
        for p in TerminalStyle.Preset.allCases {
            let s = TerminalStyle.preset(p)
            let c = TerminalController(configSource: .generated(TerminalEngine.overrides), theme: s.theme,
                                       terminalConfiguration: s.configuration(fontSize: 14, glassOpacity: 0.3, defaultFamily: "Menlo"))
            #expect(c.lastConfigurationIssue == nil, "\(p): \(c.lastConfigurationIssue ?? "")")
        }
    }

    /// The viewport reader, hints, scrollbar and search all work on a real surface; a padding
    /// change reaches a live surface without rebuilding it.
    @Test func chromeWorksOnALiveSurface() async throws {
        let r = Recorder()
        let (window, view, dir) = try open(delegate: r)
        defer { TerminalEngine.apply(style: TerminalStyleStore.shared.style) }
        #expect(await wait(.seconds(10)) {
            r.surface?.viewportText(scale: 2)?.rows.contains { $0.contains("Thinking") } == true
        }, "sample never showed")
        guard let surface = r.surface, let text = surface.viewportText(scale: window.backingScaleFactor) else { return }
        let hints = TerminalHints.scan(text.rows)
        #expect(hints.contains { $0.text == "Sources/JoinerTerminal/TerminalView.swift:42" })
        #expect(hints.contains { $0.text == "https://ghostty.org/docs/config" && $0.kind == .url })
        #expect(text.cellSize.width > 4 && text.origin.x >= 0)
        #expect(await wait(.seconds(5)) { r.scrollbar != nil }, "no scrollbar report")

        // start_search reports false here (the chrome then shows its bar itself); search: starts one too.
        surface.performBindingAction("start_search")
        #expect(surface.performBindingAction("search:Update"))
        #expect(await wait(.seconds(5)) { (r.total ?? 0) >= 1 }, "search found nothing")
        #expect(r.started)
        surface.performBindingAction("end_search")

        // Padding: more padding, fewer columns, same surface.
        let before = try #require(surface.gridMetrics?.columns)
        var wide = TerminalEngine.style
        wide.paddingX += 60
        TerminalEngine.apply(style: wide)
        let narrowed = await wait(.seconds(5)) { (surface.gridMetrics?.columns ?? before) < before }
        #expect(narrowed, "padding didn't reach the live surface")
        #expect(r.surface === surface)
        await close(window, view, dir)
    }

    /// PNGs of each style (and the find bar and hint mode) at 1440x900, when asked for.
    @Test(.enabled(if: LiveChrome.snapshotDir != nil)) func snapshots() async throws {
        let out = try #require(LiveChrome.snapshotDir)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let store = TerminalStyleStore.shared
        let saved = store.choice
        defer {
            store.select(saved.preset)
            TerminalEngine.controller.setColorScheme(.dark)
        }
        for preset in TerminalStyle.Preset.allCases {
            for dark in [true, false] {
                store.select(preset)
                try await shoot(dark: dark, name: "\(preset.rawValue)-\(dark ? "dark" : "light")", in: out)
            }
        }
        store.select(.oled)
        try await shoot(dark: true, name: "oled-find", in: out) { chrome in
            chrome.startSearch()
            chrome.findBar?.field.stringValue = "Update"
            chrome.search("Update")
        }
        try await shoot(dark: true, name: "oled-hints", in: out) { chrome in chrome.showHints() }
    }

    private func shoot(dark: Bool, name: String, in out: URL, setup: ((SurfaceChrome) -> Void)? = nil) async throws {
        let size = NSSize(width: 1440, height: 900)
        let coordinator = JoinerTerminal.TerminalView.Coordinator()
        let view = LinkClickView(frame: NSRect(origin: .zero, size: size))
        let chrome = SurfaceChrome(view: view, sessionID: "snapshot")
        coordinator.chrome = chrome
        coordinator.view = view
        chrome.isShown = true
        TerminalEngine.controller.setColorScheme(dark ? .dark : .light)
        let r = try open(size: size, delegate: coordinator, view: view, content: chrome.stack, dark: dark)
        #expect(await wait(.seconds(10)) { chrome.surface?.viewportText(scale: 2)?.rows.contains { $0.contains("shortcuts") } == true })
        // Four turns down a long scrollback, viewed from partway up.
        for total in [100, 180, 260, 340] as [UInt64] {
            chrome.didUpdateScrollbar(TerminalScrollbar(total: total, offset: total - 60, len: 60))
            chrome.markTurn()
        }
        chrome.didUpdateScrollbar(TerminalScrollbar(total: 400, offset: 250, len: 60))
        setup?(chrome)
        try? await Task.sleep(for: .milliseconds(500))
        if let png = TerminalSnapshot.png(of: chrome.stack, size: size) {
            try png.write(to: out.appendingPathComponent("\(name).png"))
        } else {
            Issue.record("no image for \(name)")
        }
        chrome.retire()
        await close(r.0, view, r.2)
    }
}

/// Renders a stack: Ghostty's frame from its IOSurface, then the AppKit overlays on top.
@MainActor
enum TerminalSnapshot {
    static func png(of stack: TerminalStackView, size: NSSize) -> Data? {
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        let bounds = NSRect(origin: .zero, size: size)
        NSColor.black.setFill()
        bounds.fill()
        if let frame = surfaceImage(stack.surfaceView) {
            ctx.cgContext.draw(frame, in: bounds)
        }
        // The overlays' layers, flipped into AppKit's bottom-left space.
        let cg = ctx.cgContext
        for overlay in stack.subviews where overlay !== stack.surfaceView {
            // Glass doesn't render through a layer: the find bar is cached as AppKit draws it.
            if overlay is TerminalFindBar, let cache = overlay.bitmapImageRepForCachingDisplay(in: overlay.bounds) {
                overlay.cacheDisplay(in: overlay.bounds, to: cache)
                let r = NSRect(x: overlay.frame.minX, y: size.height - overlay.frame.maxY, width: overlay.frame.width, height: overlay.frame.height)
                NSGraphicsContext.saveGraphicsState()
                NSBezierPath(roundedRect: r, xRadius: r.height / 2, yRadius: r.height / 2).addClip()
                cache.draw(in: r)
                NSGraphicsContext.restoreGraphicsState()
                continue
            }
            guard let layer = overlay.layer else { continue }
            overlay.displayIfNeeded()
            cg.saveGState()
            cg.translateBy(x: overlay.frame.minX, y: size.height - overlay.frame.minY)
            cg.scaleBy(x: 1, y: -1)
            layer.render(in: cg)
            cg.restoreGState()
        }
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])
    }

    /// The last frame Ghostty presented, read from the layer's IOSurface contents.
    static func surfaceImage(_ view: NSView) -> CGImage? {
        let layers = [view.layer].compactMap { $0 } + (view.layer?.sublayers ?? [])
        for layer in layers {
            guard let contents = layer.contents, CFGetTypeID(contents as CFTypeRef) == IOSurfaceGetTypeID() else { continue }
            let surface = unsafeBitCast(contents as AnyObject, to: IOSurfaceRef.self)
            let image = CIImage(ioSurface: surface)
            return CIContext().createCGImage(image, from: image.extent)
        }
        return nil
    }
}
