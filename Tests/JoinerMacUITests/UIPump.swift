import Foundation

/// Turns the main run loop for tests that host real views, and measures what that costs the main thread.
@MainActor
enum UIPump {
    /// Lets SwiftUI and AppKit settle for `seconds`.
    static func pump(_ seconds: Double) async {
        let end = Date().addingTimeInterval(seconds)
        repeat {
            spin(0.004)
            try? await Task.sleep(for: .milliseconds(4))
        } while Date() < end
    }

    static func spin(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    /// This thread's CPU time in milliseconds.
    static func cpu() -> Double { Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e6 }

    /// Main-thread CPU spent turning the run loop for `seconds` after `change`.
    static func cost(_ seconds: Double = 0.4, _ change: () -> Void) async -> Double {
        let start = cpu()
        change()
        await pump(seconds)
        return cpu() - start
    }

    /// Main-thread CPU of a run loop with nothing happening, as a baseline for `cost`.
    static func idle(_ seconds: Double) async -> Double {
        let start = cpu()
        await pump(seconds)
        return cpu() - start
    }

    /// The middle of three runs of `change`, each after the view settled.
    static func median(_ change: () -> Void) async -> Double {
        var runs: [Double] = []
        for _ in 0..<3 {
            await pump(0.3)
            runs.append(await cost(0.4, change))
        }
        return runs.sorted()[1]
    }
}
