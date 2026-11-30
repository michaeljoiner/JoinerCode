import AppKit
import SwiftUI
import Testing
import JoinerProtocol
@testable import JoinerMacUI

/// The whole window (sidebar, Overview or a project) with fourteen agents, hosted for real, measuring
/// what the daemon's steady traffic costs the main thread while nothing the person looks at changes:
/// live ticks (activity, context, memory), system snapshots every few seconds, an agent finishing.
/// Prints `[rest-perf] ...`; bounds are loose and catch "everything redraws on every tick".
@MainActor
@Suite(.serialized) struct AppAtRestPerfTests {
    typealias F = OverviewFixtures

    /// The fixture's agents plus more working ones, fourteen in all, ten working.
    static var sessions: [Session] {
        var list = F.sessions
        for i in 0..<4 {
            list.append(F.session("extra\(i)", [F.bible, F.tennis, F.walkie, F.jobs][i], "worker \(i)", .working,
                                  activity: "Editing File\(i).swift", updated: 0.1, context: 30))
        }
        return list.filter { $0.state != .exited } + list.filter { $0.state == .exited }.prefix(14 - list.filter { $0.state != .exited }.count)
    }

    static func system(_ cpu: Double) -> SystemSnapshot {
        SystemSnapshot(memoryTotalBytes: 24 << 30, memoryUsedBytes: 14 << 30, memoryPressure: .normal, swapUsedBytes: 0, cpuUsage: cpu,
                       loadAverage1m: 3.2, thermal: .nominal, diskFreeBytes: 40 << 30, devices: [], maxDevices: 2, heavyJobs: [],
                       verdict: AdmissionVerdict(level: .go))
    }

    struct Hosted {
        let model: AppModel
        let window: NSWindow
    }

    static func host(selection: Selection, agent: SessionID? = nil, panel: SidePanel? = nil) async -> Hosted {
        let model = AppModel(offline: ())
        let list = sessions
        model.store.apply(.snapshot(FullState(projects: [F.bible, F.tennis, F.mow, F.walkie, F.jobs], accounts: F.accounts,
                                              sessions: list, attention: F.attention, system: system(0.2),
                                              tasks: [], proposals: F.proposals)))
        model.rebuildRows()
        if let agent, let s = list.first(where: { $0.id == agent }) { model.selectedSession[s.projectID] = s.id }
        model.selection = selection
        if let panel, case .project(let p) = selection { model.panels[p] = panel }
        let window = NSWindow(contentRect: NSRect(x: -9000, y: -9000, width: 1500, height: 950), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: RootView().environment(model).frame(width: 1500, height: 950))
        window.orderFrontRegardless()
        await UIPump.pump(3)
        return Hosted(model: model, window: window)
    }

    static func close(_ h: Hosted) async {
        h.window.contentView = nil
        h.window.orderOut(nil)
        await UIPump.pump(0.2)
    }

    /// One live tick per working agent, the way the daemon's status reports arrive.
    static func tickAll(_ h: Hosted, _ k: Int) {
        for var s in h.model.store.sessions where s.state == .working {
            s.activity = "Step \(k) of \(s.id)"
            s.updatedAt = .now
            s.metrics = SessionMetrics(contextPercent: Double(30 + k % 50))
            s.residentBytes = UInt64(200 + k) << 20
            h.model.store.apply(.sessionUpserted(s))
        }
    }

    /// Measures CPU for the whole test process, so it only means something run alone:
    /// `JOINER_PERF=1 swift test --no-parallel --filter AppAtRestPerfTests`.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["JOINER_PERF"] != nil, "Set JOINER_PERF=1 and run alone"))
    func steadyTrafficIsCheap() async throws {
        var report: [String] = []
        for (name, selection, agent, panel) in [("overview", Selection.overview, nil as SessionID?, nil as SidePanel?),
                                                ("project+terminal", Selection.project(F.bible.id), "b-reader", nil),
                                                ("project+terminal+board", Selection.project(F.bible.id), "b-reader", .board)] {
            let h = await Self.host(selection: selection, agent: agent, panel: panel)
            let idle = await UIPump.idle(2) / 2
            var k = 0
            // Ten agents tick once each (what a busy second looks like).
            let ticks = await UIPump.median { k += 1; Self.tickAll(h, k) }
            let system = await UIPump.median { k += 1; h.model.store.apply(.system(Self.system(Double(k % 10) / 10))) }
            // An agent off screen finishes (a structural change: state).
            let done = await UIPump.cost {
                if var s = h.model.store.session("t-gameplay") { s.state = .done; h.model.store.apply(.sessionUpserted(s)); h.model.rebuildRows() }
            }
            report.append(String(format: "[rest-perf] %@: idle %.1f ms/s, ten live ticks %.1f ms, system snapshot %.1f ms, agent finished %.1f ms (each over 0.4 s)",
                                 name, idle, ticks, system, done))
            await Self.close(h)
            #expect(idle < 30)
        }
        for line in report { print(line) }
    }
}
