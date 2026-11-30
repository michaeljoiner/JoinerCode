import Foundation
import os
import CoreFoundation

/// Measures how long an agent switch keeps the main thread busy, for Instruments (a `tabSwitch`
/// signpost interval in subsystem `com.joinercode.app`, category `perf`) and for `scripts/perf.sh --gui`.
///
/// The interval runs from `AppModel.pick` to the end of the run loop turn that commits the new layout
/// (a run loop observer after Core Animation's), so it covers evaluating bodies and layout, not the
/// terminal's first frames afterwards.
///
/// Test mode, set by perf.sh and never by a normal launch:
///   JOINER_PERF_SWITCH=N   once a project has two agents, switch between them N times, 600 ms apart
///   JOINER_PERF_OUT=FILE   append one line per switch, `{"ms": 12.3}`
@MainActor
enum PerfProbe {
    private static let signposter = OSSignposter(subsystem: "com.joinercode.app", category: "perf")
    private static var open: (state: OSSignpostIntervalState, start: CFAbsoluteTime)?
    private static var driving = false

    static let switchCount = ProcessInfo.processInfo.environment["JOINER_PERF_SWITCH"].flatMap { Int($0) } ?? 0
    private static let outPath = ProcessInfo.processInfo.environment["JOINER_PERF_OUT"]

    static func tabSwitchBegin() {
        guard open == nil else { return }
        open = (signposter.beginInterval("tabSwitch"), CFAbsoluteTimeGetCurrent())
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, false, 2_100_000) { _, _ in
            MainActor.assumeIsolated { tabSwitchEnd() }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    }

    private static func tabSwitchEnd() {
        guard let o = open else { return }
        open = nil
        signposter.endInterval("tabSwitch", o.state)
        guard let outPath else { return }
        let ms = (CFAbsoluteTimeGetCurrent() - o.start) * 1000
        let line = Data("{\"ms\": \(String(format: "%.2f", ms))}\n".utf8)
        if let h = FileHandle(forWritingAtPath: outPath) {
            defer { try? h.close() }
            _ = try? h.seekToEnd()
            try? h.write(contentsOf: line)
        } else {
            FileManager.default.createFile(atPath: outPath, contents: line)
        }
    }

    /// Starts the test-mode switching once, when two agents of one project exist.
    static func driveIfRequested(model: AppModel) {
        guard switchCount > 0, !driving else { return }
        let pair = model.store.projects.lazy.map { model.store.sessions(in: $0.id) }.first { $0.count >= 2 }
        guard let pair else { return }
        driving = true
        let a = pair[0], b = pair[1]
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            for i in 0..<switchCount {
                model.pick(i % 2 == 0 ? a : b)
                try? await Task.sleep(for: .milliseconds(600))
            }
        }
    }
}
