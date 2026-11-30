import AppKit
import Foundation
import GhosttyKit
import GhosttyTerminal
import Metal
import Testing
@testable import JoinerTerminal

// Guards for engine updates (scripts/update-ghostty.sh runs these before it moves the engine).
// The first group needs no window or GPU. The live suite opens real surfaces in an offscreen
// window; it skips without a Metal device unless JOINER_GHOSTTY_REQUIRE_LIVE=1, and
// JOINER_GHOSTTY_LIVE=0 turns it off.

private let repoRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

@Test func engineReportsItsVersion() {
    let info = GhosttyBuildInfo.current
    #expect(info.engineVersion.range(of: #"^\d+\.\d+\.\d+"#, options: .regularExpression) != nil,
            "ghostty_info() version was \(info.engineVersion)")
    #expect(info.buildMode != "unknown")
    #expect(info.summary.contains(info.packageVersion))
}

@Test func buildInfoSplitsTheCommit() {
    let info = GhosttyBuildInfo(engineVersion: "1.3.2-HEAD+1e9e14af5", buildMode: "ReleaseFast", packageVersion: "x")
    #expect(info.engineCommit == "1e9e14af5")
    #expect(info.engineCommitURL?.absoluteString == "https://github.com/ghostty-org/ghostty/commit/1e9e14af5")
    #expect(GhosttyBuildInfo(engineVersion: "1.4.0", buildMode: "", packageVersion: "x").engineCommit == nil)
}

/// GhosttyPin.swift has to move with the engine, or About shows the wrong version. Local builds
/// record what they were built from in Vendor/libghostty-spm/ENGINE; with the package's prebuilt
/// engine the pin is in Package.resolved.
@Test func pinMatchesWhatIsLinked() throws {
    let engine = repoRoot.appendingPathComponent("Vendor/libghostty-spm/ENGINE")
    if let text = try? String(contentsOf: engine, encoding: .utf8), GhosttyPin.engineRef.isEmpty == false {
        func value(_ key: String) -> String? {
            text.split(separator: "\n").first { $0.hasPrefix(key + "=") }.map { String($0.dropFirst(key.count + 1)) }
        }
        #expect(value("GHOSTTY_REF") == GhosttyPin.engineRef)
        #expect(value("GHOSTTY_COMMIT") == GhosttyPin.engineCommit)
        #expect(value("SPM_REF") == GhosttyPin.packageVersion)
        let reported = GhosttyBuildInfo.current.engineVersion
        #expect(reported == GhosttyPin.engineRef.trimmingCharacters(in: CharacterSet(charactersIn: "v")),
                "linked engine reports \(reported), ENGINE says \(GhosttyPin.engineRef)")
        return
    }
    let url = repoRoot.appendingPathComponent("Package.resolved")
    let data = try Data(contentsOf: url)
    let root = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    let pins = try #require(root["pins"] as? [[String: Any]])
    let pin = try #require(pins.first { ($0["identity"] as? String) == "libghostty-spm" })
    let version = (pin["state"] as? [String: Any])?["version"] as? String
    #expect(version == GhosttyPin.packageVersion,
            "Package.resolved pins \(version ?? "nil"); run scripts/update-ghostty.sh instead of editing by hand")
    // The linked binary is the one the package's manifest names (`upstream.<sha12>` asset).
    let manifest = repoRoot.appendingPathComponent(".build/checkouts/libghostty-spm/Package.swift")
    guard let text = try? String(contentsOf: manifest, encoding: .utf8) else { return }
    guard let match = text.range(of: #"upstream\.[0-9a-f]{12}"#, options: .regularExpression) else {
        Issue.record("libghostty-spm's Package.swift no longer names an upstream.<sha> asset"); return
    }
    let assetSHA = String(text[match].dropFirst("upstream.".count))
    let commit = try #require(GhosttyBuildInfo.current.engineCommit, "engine version has no +commit")
    #expect(assetSHA.hasPrefix(commit), "engine \(commit) vs asset \(assetSHA)")
}

/// ⌘-click on plain words reads private wrapper state. This fails when an update moved it.
@MainActor @Test func privateSurfaceLayoutIsIntact() {
    #expect(GhosttyBuildInfo.privateSurfaceAccessIntact,
            "GhosttyTerminal.TerminalView no longer has core.surface; fix LinkClickView.rawSurface")
}

// MARK: - Live surfaces

private enum Live {
    static let env = ProcessInfo.processInfo.environment
    static let required = env["JOINER_GHOSTTY_REQUIRE_LIVE"] == "1"
    static var enabled: Bool {
        env["JOINER_GHOSTTY_LIVE"] != "0" && (required || MTLCreateSystemDefaultDevice() != nil)
    }
}

@MainActor
private final class CloseRecorder: TerminalSurfaceCloseDelegate, TerminalSurfaceTitleDelegate {
    var closed = false
    var titles: [String] = []
    func terminalDidClose(processAlive: Bool) { closed = true }
    func terminalDidChangeTitle(_ title: String) { titles.append(title) }
}

@MainActor
private struct Harness {
    let window: NSWindow
    let view: LinkClickView

    init(command: String?, delegate: (any TerminalSurfaceViewDelegate)?) {
        _ = NSApplication.shared
        window = NSWindow(contentRect: NSRect(x: -3000, y: -3000, width: 480, height: 300),
                          styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        view = LinkClickView(frame: NSRect(x: 0, y: 0, width: 480, height: 300))
        view.delegate = delegate
        view.controller = TerminalEngine.controller
        view.configuration = TerminalSurfaceOptions(backend: .exec, command: command, waitAfterCommand: false)
        view.setSurfaceVisible(true)
        window.contentView = view
    }

    /// Ticks the main actor until `done` or the timeout.
    func wait(_ timeout: Duration, until done: () -> Bool) async -> Bool {
        let end = ContinuousClock.now + timeout
        while ContinuousClock.now < end {
            if done() { return true }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return done()
    }

    func tearDown() async {
        let before = SurfaceRetirement.freed
        SurfaceRetirement.retire(view)
        _ = await wait(.seconds(8)) { SurfaceRetirement.freed > before }
        window.contentView = nil
        window.close()
    }
}

@Suite(.serialized, .enabled(if: Live.enabled, "needs a Metal device (JOINER_GHOSTTY_REQUIRE_LIVE=1 forces it)"))
@MainActor
struct LiveGhosttySurfaceTests {
    /// The reflection in LinkClickView.rawSurface reaches a real ghostty_surface_t.
    @Test func rawSurfaceIsReachable() async {
        let h = Harness(command: "/bin/sleep 30", delegate: nil)
        let reached = await h.wait(.seconds(10)) { h.view.rawSurface != nil }
        #expect(reached, "LinkClickView.rawSurface stayed nil on a live surface: the wrapper's private layout changed")
        if reached { _ = h.view.wordUnderPointer() }  // must not crash
        await h.tearDown()
    }

    /// The `sh` wrapper's title sentinel is how JoinerCode learns a command ended.
    @Test func sentinelReportsExit() async throws {
        let coordinator = JoinerTerminal.TerminalView.Coordinator()
        var exited = false
        coordinator.onExit = { exited = true }
        let command = try #require(TerminalEngine.commandString(["/bin/sleep", "0.5"]))
        let h = Harness(command: command, delegate: coordinator)
        coordinator.view = h.view
        #expect(await h.wait(.seconds(10)) { exited }, "no exit sentinel within 10 s")
        await h.tearDown()
    }

    /// Records upstream's forced `wait-after-command` for command surfaces. When an update makes
    /// Ghostty call close_surface_cb on its own, this known issue stops reproducing and the test
    /// fails, which is the cue to drop the sentinel wrapper in TerminalEngine.commandString.
    @Test func nativeCloseStillMissing() async {
        let recorder = CloseRecorder()
        let h = Harness(command: "/bin/sleep 0.5", delegate: recorder)
        let exitedNatively = await h.wait(.seconds(10)) {
            h.view.rawSurface.map { ghostty_surface_process_exited($0) } ?? false
        }
        #expect(exitedNatively, "the child never exited, so this test proves nothing")
        _ = await h.wait(.seconds(1)) { recorder.closed }
        withKnownIssue("libghostty forces wait-after-command when a surface has a command") {
            #expect(recorder.closed)
        }
        await h.tearDown()
    }
}
