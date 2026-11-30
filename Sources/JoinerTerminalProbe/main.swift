// Debug harness: opens N Ghostty surfaces and prints the process footprint.
// Usage: JoinerTerminalProbe [counts...]   e.g. JoinerTerminalProbe 0 1 5 10
import AppKit
import SwiftUI
import JoinerTerminal
import GhosttyTerminal
import GhosttyKit

func footprintMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
}

@MainActor
func settle(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }

@MainActor
func run() async {
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    if CommandLine.arguments.dropFirst().first == "exit" {
        // Runs a quoted-args command and checks onTitleChange/onExit fire.
        let w = NSWindow(contentRect: NSRect(x: 60, y: 80, width: 640, height: 400),
                         styleMask: [.titled], backing: .buffered, defer: false)
        w.contentView = NSHostingView(rootView: TerminalView(
            sessionID: "exit-test",
            attachCommand: [CommandLine.arguments[2]])
            .onTitleChange { print("title:", $0) }
            .onExit { print("exited") })
        w.orderFrontRegardless()
        await settle(9)
        exit(0)
    }
    if CommandLine.arguments.dropFirst().first == "drop" { await dropProbe() }
    if CommandLine.arguments.dropFirst().first == "links" { await linksProbe() }
    if CommandLine.arguments.dropFirst().first == "words" { await wordsProbe() }
    if let mode = CommandLine.arguments.dropFirst().first, mode.hasPrefix("teardown") {
        await teardown(old: mode.hasPrefix("teardown-old"), detachFirst: mode.hasSuffix("-detached"),
                       colors: mode.hasSuffix("-color"))
    }
    let counts = CommandLine.arguments.dropFirst().compactMap(Int.init)
    let steps = counts.isEmpty ? [0, 1, 5, 10, 0] : counts
    var windows: [NSWindow] = []
    print("start footprint \(String(format: "%.1f", footprintMB())) MB")
    for n in steps {
        windows.forEach { $0.close() }
        windows.removeAll()
        await settle(1)
        for i in 0..<n {
            let w = NSWindow(contentRect: NSRect(x: 40 + i * 20, y: 80 + i * 20, width: 640, height: 400),
                             styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            w.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: TerminalView(
                sessionID: "probe-\(i)", attachCommand: ["/bin/sh", "-c", "echo hello; exec cat"]))
            w.contentView = host
            w.orderFrontRegardless()
            windows.append(w)
        }
        await settle(4)
        print("surfaces=\(n) footprint \(String(format: "%.1f", footprintMB())) MB")
    }
    exit(0)
}

/// Drops a surface whose program floods title changes, the shape that deadlocked the app.
/// `teardown` goes through SurfaceRetirement; `teardown-old` frees inline the way the app used to.
/// A watchdog thread reports HUNG if the main thread stops answering.
@MainActor
func teardown(old: Bool, detachFirst: Bool, colors: Bool) async {
    let osc = colors ? "\\033]11;rgb:%02x/20/20\\007" : "\\033]2;spinner %d\\007"
    let flood = ["/bin/sh", "-c", "i=0; while :; do i=$(( (i+1) % 200 )); printf '\(osc)' $i; done"]
    let w = NSWindow(contentRect: NSRect(x: 60, y: 80, width: 640, height: 400),
                     styleMask: [.titled], backing: .buffered, defer: false)
    w.isReleasedWhenClosed = false
    var titles = 0
    w.contentView = NSHostingView(rootView: TerminalView(sessionID: "flood", attachCommand: flood)
        .onTitleChange { _ in titles += 1 })
    w.orderFrontRegardless()
    await settle(2)
    print("titles seen before teardown: \(titles)")

    let beat = Heartbeat()
    Thread.detachNewThread {
        while true {
            Thread.sleep(forTimeInterval: 1)
            if beat.secondsSinceBeat > 10 { print("HUNG: main thread stuck for 10 s"); exit(2) }
        }
    }
    Task { @MainActor in while true { beat.beat(); try? await Task.sleep(for: .milliseconds(100)) } }

    let start = ContinuousClock.now
    if old {
        // The old dismantle: free on the spot while the program is still writing.
        if let v = findGhosttyView(in: w.contentView) {
            if detachFirst {
                // Out of the window but alive: the wrapper stops ticking the app.
                v.removeFromSuperview()
                await settle(1)
            }
            v.delegate = nil; v.controller = nil
        }
        print("freed inline in \(ContinuousClock.now - start)")
    } else {
        if detachFirst, let v = findGhosttyView(in: w.contentView) {
            v.removeFromSuperview()
            await settle(1)
        }
        w.contentView = NSView()   // SwiftUI dismantles the terminal
        while SurfaceRetirement.freed == 0 { try? await Task.sleep(for: .milliseconds(10)) }
        print("freed via retirement in \(ContinuousClock.now - start)")
    }
    exit(0)
}

@MainActor
func findGhosttyView(in v: NSView?) -> GhosttyTerminal.TerminalView? {
    guard let v else { return nil }
    if let t = v as? GhosttyTerminal.TerminalView { return t }
    for s in v.subviews { if let t = findGhosttyView(in: s) { return t } }
    return nil
}

final class Heartbeat: @unchecked Sendable {
    private let lock = NSLock()
    private var last = Date()
    func beat() { lock.lock(); last = Date(); lock.unlock() }
    var secondsSinceBeat: TimeInterval { lock.lock(); defer { lock.unlock() }; return -last.timeIntervalSinceNow }
}

/// Drops a file on the terminal the way Finder does and checks the shell receives its path.
@MainActor
func dropProbe() async {
    let file = FileManager.default.temporaryDirectory.appending(path: "jc-drop-probe.png")
    try? Data([0x89, 0x50, 0x4E, 0x47]).write(to: file)
    let expected = file.path
    // Raw tty, read exactly the path's bytes, report them as the title.
    let cmd = "stty -icanon -echo min 1; v=$(dd bs=1 count=\(expected.utf8.count) 2>/dev/null); printf '\\033]2;got:%s\\007' \"$v\"; sleep 3"
    let w = NSWindow(contentRect: NSRect(x: 60, y: 80, width: 640, height: 400),
                     styleMask: [.titled], backing: .buffered, defer: false)
    var got: String?
    w.contentView = NSHostingView(rootView: TerminalView(sessionID: "drop", attachCommand: ["/bin/sh", "-c", cmd])
        .onTitleChange { if $0.hasPrefix("got:") { got = String($0.dropFirst(4)) } })
    w.orderFrontRegardless()
    await settle(1.5)
    guard let view = findGhosttyView(in: w.contentView) else { print("FAIL: no terminal view"); exit(1) }
    let pb = NSPasteboard(name: NSPasteboard.Name("jc-drop-probe"))
    pb.clearContents()
    pb.writeObjects([file as NSURL])
    let info = FakeDrag(pasteboard: pb, window: w)
    let op = view.draggingEntered(info)
    let ok = view.performDragOperation(info)
    for _ in 0..<30 where got == nil { await settle(0.1) }
    print("dragEntered=\(op == .copy ? "copy" : "none") performed=\(ok)")
    print(got == expected ? "PASS: shell got \(got!)" : "FAIL: shell got \(got ?? "nothing"), wanted \(expected)")
    exit(got == expected ? 0 : 1)
}

/// Prints links and paths, then moves a ⌘-held pointer along the line and lists what Ghostty
/// reports under it.
@MainActor
func linksProbe() async {
    let line = "see https://example.com/docs and Sources/JoinerTerminal/LinkOpener.swift:12 or ~/notes.md"
    let w = NSWindow(contentRect: NSRect(x: 60, y: 80, width: 900, height: 300),
                     styleMask: [.titled], backing: .buffered, defer: false)
    var seen: [String] = []
    w.contentView = NSHostingView(rootView: TerminalView(sessionID: "links",
        attachCommand: ["/bin/sh", "-c", "printf '%s\\n' '\(line)'; exec cat"])
        .linkDirectory(FileManager.default.currentDirectoryPath)
        .onHoverLink { if let u = $0, seen.last != u { seen.append(u) } })
    w.orderFrontRegardless()
    await settle(1.5)
    guard let view = findGhosttyView(in: w.contentView) else { print("FAIL: no terminal view"); exit(1) }
    NSApplication.shared.activate()
    w.makeKeyAndOrderFront(nil)
    w.makeFirstResponder(view)
    await settle(0.3)
    for y in [6.0, 12.0, 20.0, 28.0] {
        for x in stride(from: 4.0, through: 880.0, by: 4.0) {
            view.sendMousePos(x: x, y: y, modifiers: .super_)
            await settle(0.005)
        }
    }
    await settle(0.3)
    print("hover links: \(seen)")
    // ⌘-click the relative path: it must reach LinkOpener, resolved against the link directory.
    var opened: [LinkOpener.Target] = []
    LinkOpener.perform = { opened.append($0); return true }
    for y in [6.0, 12.0, 20.0, 28.0] where opened.isEmpty {
        for x in stride(from: 4.0, through: 880.0, by: 4.0) where opened.isEmpty {
            view.sendMousePos(x: x, y: y, modifiers: .super_)
            await settle(0.005)
            guard seen.last == "Sources/JoinerTerminal/LinkOpener.swift:12" else { continue }
            view.sendMouseButton(state: GHOSTTY_MOUSE_PRESS, button: GHOSTTY_MOUSE_LEFT, modifiers: .super_)
            view.sendMouseButton(state: GHOSTTY_MOUSE_RELEASE, button: GHOSTTY_MOUSE_LEFT, modifiers: .super_)
            await settle(0.3)
            break
        }
    }
    print("opened: \(opened.map { "\($0.url.path) line \($0.line.map(String.init) ?? "-")" })")
    exit(0)
}

/// ⌘-clicks along lines Ghostty doesn't match as links (a dotless folder, a bare file name) with
/// real mouse events, and lists what opens.
@MainActor
func wordsProbe() async {
    let root = FileManager.default.temporaryDirectory.appending(path: "jc-words-probe")
    try? FileManager.default.removeItem(at: root)
    let duo = root.appending(path: "marketing/youtube/duo")
    try? FileManager.default.createDirectory(at: duo, withIntermediateDirectories: true)
    try? Data().write(to: duo.appending(path: "thumb_a_1280x720.jpg"))
    let text = "Everything is in marketing/youtube/duo/:\\nthumb_a_1280x720.jpg\\n"
    let w = NSWindow(contentRect: NSRect(x: 60, y: 80, width: 700, height: 300),
                     styleMask: [.titled], backing: .buffered, defer: false)
    w.contentView = NSHostingView(rootView: TerminalView(sessionID: "words",
        attachCommand: ["/bin/sh", "-c", "printf '\(text)'; exec cat"]).linkDirectory(root.path))
    w.orderFrontRegardless()
    NSApplication.shared.activate()
    w.makeKeyAndOrderFront(nil)
    await settle(1.5)
    guard let view = findGhosttyView(in: w.contentView) else { print("FAIL: no terminal view"); exit(1) }
    w.makeFirstResponder(view)
    var opened: [String] = []
    LinkOpener.perform = { opened.append($0.url.path.replacingOccurrences(of: root.path, with: "<base>")); return true }
    let height = view.bounds.height
    print("flipped=\(view.isFlipped) height=\(height)")
    for (row, y) in [(1, 30.0), (2, 46.0), (2, 52.0), (3, 64.0)] {
        let before = opened.count
        for x in stride(from: 4.0, through: 400.0, by: 6.0) where opened.count == before {
            let p = view.convert(NSPoint(x: x, y: height - y), to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                guard let e = NSEvent.mouseEvent(with: type, location: p, modifierFlags: .command, timestamp: 0,
                                                 windowNumber: w.windowNumber, context: nil, eventNumber: 0,
                                                 clickCount: 1, pressure: 1) else { continue }
                type == .leftMouseDown ? view.mouseDown(with: e) : view.mouseUp(with: e)
            }
            await settle(0.08)
        }
        print("row \(row) y=\(y): \(opened.count > before ? opened.last! : "nothing opened")")
    }
    exit(0)
}

@MainActor
final class FakeDrag: NSObject, @preconcurrency NSDraggingInfo {
    let draggingPasteboard: NSPasteboard
    let draggingDestinationWindow: NSWindow?
    init(pasteboard: NSPasteboard, window: NSWindow) { draggingPasteboard = pasteboard; draggingDestinationWindow = window }
    var draggingSourceOperationMask: NSDragOperation { .copy }
    var draggingLocation: NSPoint { NSPoint(x: 100, y: 100) }
    var draggedImageLocation: NSPoint { .zero }
    var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 1 }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    func enumerateDraggingItems(options enumOpts: NSDraggingItemEnumerationOptions = [], for view: NSView?,
                                classes classArray: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
                                using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func resetSpringLoading() {}
}

Task { @MainActor in await run() }
NSApplication.shared.run()
