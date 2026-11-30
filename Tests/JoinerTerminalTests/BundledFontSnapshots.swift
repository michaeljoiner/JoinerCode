import AppKit
import Foundation
import GhosttyTerminal
import Testing
@testable import JoinerTerminal

// Live Ghostty frames of the OLED style in each bundled font, at 1440x900 dark, written only when
// JOINER_TERMINAL_SNAPSHOTS=<dir> is set (same gate and suite as TerminalChromeLiveTests).

private let fontSample: String = {
    let e = "\u{1B}["
    return [
        "\(e)38;5;208m╭─\(e)0m \(e)1mClaude Code\(e)0m  \(e)2m~/Websites/JoinerCode\(e)0m",
        "",
        "\(e)2m>\(e)0m Add an Images panel and bundle the terminal fonts.",
        "",
        "\(e)32m⏺\(e)0m I'll register the fonts at launch, then check Ghostty finds them by family name.",
        "",
        "\(e)32m⏺\(e)0m \(e)1mUpdate\(e)0m(Sources/JoinerTerminal/BundledFonts.swift)",
        "  \(e)2m⎿  Updated with 12 additions\(e)0m",
        "     \(e)2m64\(e)0m   \(e)35mpublic static func\(e)0m register(from folder: URL) -> [String] {",
        "     \(e)32m65 +     for url in files(in: folder) where url.pathExtension != \"woff\" {\(e)0m",
        "     \(e)32m66 +         if !CTFontManagerRegisterFontsForURL(url as CFURL, .process, &error) { … }\(e)0m",
        "     \(e)31m67 -     return all.map(\\.family)\(e)0m",
        "     \(e)2m68\(e)0m   }",
        "",
        "\(e)32m⏺\(e)0m \(e)1mBash\(e)0m(scripts/test.sh --filter BundledFonts)",
        "  \(e)2m⎿  ✔ Test run with 3 tests passed after 0.031 seconds.\(e)0m",
        "",
        "  \(e)3mItalic: minimum width, illicit mmm, www.example.com/a_b => x != y && i <= 10\(e)0m",
        "  \(e)1mBold: 0O 1lI| {}[]() -> => == === != <= >= // /* */ ::\(e)0m",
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
private final class FontShotDelegate: TerminalSurfaceLifecycleDelegate {
    var surface: TerminalSurface?
    func terminalDidAttachSurface(_ surface: TerminalSurface) { self.surface = surface }
    func terminalDidDetachSurface() { surface = nil }
}

extension LiveGhosttySurfaceTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["JOINER_TERMINAL_SNAPSHOTS"] != nil))
    func bundledFontSnapshots() async throws {
        let out = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["JOINER_TERMINAL_SNAPSHOTS"]))
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        BundledFonts.register(from: BundledFontsTests.folder)
        let store = TerminalStyleStore.shared
        let saved = store.choice
        defer {
            store.select(saved.preset)
            store.setFontFamily(saved.fontFamily)
            TerminalEngine.controller.setColorScheme(.dark)
        }
        store.select(.oled)
        TerminalEngine.controller.setColorScheme(.dark)
        let fonts: [(String, String?)] = [("oled-font-default", nil)] + BundledFonts.all.map { ("oled-font-\($0.folder)", $0.family) }
        for (name, family) in fonts {
            store.setFontFamily(family)
            try await shootFont(name: name, in: out)
        }
    }

    private func shootFont(name: String, in out: URL) async throws {
        let size = NSSize(width: 1440, height: 900)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("jc-font-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("sample.txt")
        try fontSample.write(to: file, atomically: true, encoding: .utf8)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -4000, y: -4000), size: size),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        let coordinator = JoinerTerminal.TerminalView.Coordinator()
        let view = LinkClickView(frame: NSRect(origin: .zero, size: size))
        let chrome = SurfaceChrome(view: view, sessionID: "font-snapshot")
        coordinator.chrome = chrome
        coordinator.view = view
        chrome.isShown = true
        view.delegate = coordinator
        view.controller = TerminalEngine.controller
        view.configuration = TerminalSurfaceOptions(backend: .exec, command: "/bin/sh -c 'cat \(file.path); sleep 60'",
                                                    waitAfterCommand: false)
        view.setSurfaceVisible(true)
        chrome.stack.frame = NSRect(origin: .zero, size: size)
        window.contentView = chrome.stack
        let end = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < end, chrome.surface?.viewportText(scale: 2)?.rows.contains(where: { $0.contains("shortcuts") }) != true {
            try? await Task.sleep(for: .milliseconds(25))
        }
        try? await Task.sleep(for: .milliseconds(500))
        if let png = TerminalSnapshot.png(of: chrome.stack, size: size) {
            try png.write(to: out.appendingPathComponent("\(name).png"))
        } else {
            Issue.record("no image for \(name)")
        }
        chrome.retire()
        let before = SurfaceRetirement.freed
        SurfaceRetirement.retire(view)
        let freeBy = ContinuousClock.now + .seconds(8)
        while ContinuousClock.now < freeBy, SurfaceRetirement.freed <= before { try? await Task.sleep(for: .milliseconds(25)) }
        window.contentView = nil
        window.close()
        try? FileManager.default.removeItem(at: dir)
    }
}
