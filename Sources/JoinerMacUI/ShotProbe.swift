#if DEBUG
import AppKit

/// Test mode for checking pages without screen recording permission, never set by a normal launch:
///   JOINER_SHOT_DIR=DIR   once connected, open the Builds page and write the main window to DIR/builds.png,
///                         then open the newest remote job's log and write DIR/builds-log.png.
/// The window draws itself into a bitmap (`cacheDisplay`), so no capture permission is needed.
@MainActor
enum ShotProbe {
    private static let dir = ProcessInfo.processInfo.environment["JOINER_SHOT_DIR"].flatMap { $0.isEmpty ? nil : $0 }
    private static var started = false

    static func startIfRequested(model: AppModel) {
        guard let dir, !started else { return }
        started = true
        Task { @MainActor in
            // Test mode only: wait for the first snapshot (up to 30 s), then let the window settle.
            for _ in 0..<60 where !model.store.connected { try? await Task.sleep(for: .milliseconds(500)) }
            try? await Task.sleep(for: .seconds(3))
            model.select(.builds)
            try? await Task.sleep(for: .seconds(4))
            write(to: dir + "/builds.png")
            if let job = model.store.remoteJobs.first {
                await model.builds.openLog(job.id)
                try? await Task.sleep(for: .seconds(3))
                write(to: dir + "/builds-log.png")
            }
        }
    }

    private static func write(to path: String) {
        guard let view = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil && $0.frame.width > 600 })?.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }
}
#endif
