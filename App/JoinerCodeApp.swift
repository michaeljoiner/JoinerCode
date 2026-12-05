import SwiftUI
import JoinerMacUI

@main
struct JoinerCodeApp: App {
    init() {
        // First, before AppKit is asked for a scroll bar style: bars show only while scrolling.
        OverlayScrollers.install()
        // One copy at a time. A second one (the build's DerivedData copy, opened by macOS for a
        // notification or a link) connected to the daemon and drew everything a second time. A copy
        // that is still quitting (a restart) gets a moment to go first.
        // A perf run (JOINER_SOCKET names a test daemon) is allowed beside the real app.
        // So is a copy opened for another computer (JOINER_REMOTE, File > Open in New Window).
        let env = ProcessInfo.processInfo.environment
        guard let id = Bundle.main.bundleIdentifier, env["JOINER_SOCKET"] == nil, env["JOINER_REMOTE"] == nil else { return }
        let me = NSRunningApplication.current
        func other() -> NSRunningApplication? {
            NSRunningApplication.runningApplications(withBundleIdentifier: id).first { $0 != me && !$0.isTerminated }
        }
        for _ in 0..<30 where other() != nil { Thread.sleep(forTimeInterval: 0.1) }
        if let running = other() {
            running.activate()
            exit(0)
        }
    }

    var body: some Scene {
        JoinerCodeScenes()
    }
}
