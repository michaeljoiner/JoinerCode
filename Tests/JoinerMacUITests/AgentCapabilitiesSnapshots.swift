import AppKit
import SwiftUI
import Testing
import JoinerProtocol
@testable import JoinerMacUI

/// Settings > Harnesses > Agent capabilities, with Chrome switched off. Writes `win-capabilities.png`
/// only when JOINER_SNAPSHOT_DIR is set; the switches come from a temporary file.
@MainActor
@Suite(.serialized) struct AgentCapabilitiesSnapshots {
    @Test func card() async throws {
        guard WindowSnapshots.dir != nil else { return }
        let url = FileManager.default.temporaryDirectory.appending(path: "caps-\(UUID().uuidString).json")
        var f = AgentCapabilitiesFile()
        if let chrome = AgentCapability.all.first(where: { $0.id == "chrome" }) { f.set(chrome, on: false) }
        f.write(to: url)
        let model = AppModel(offline: ())
        let harnesses = [("claude", "Claude Code"), ("codex", "Codex"), ("pi", "Pi")].map {
            HarnessInfo(id: $0.0, displayName: $0.1, glyph: "sparkle", colorHex: "#D97757", installed: true,
                        statusStrategy: .heuristic, supportsAccounts: true)
        }
        model.store.apply(.snapshot(FullState(harnesses: harnesses, system: AppAtRestPerfTests.system(0.2), policy: .recommended)))
        let window = NSWindow(contentRect: NSRect(x: -9000, y: -9000, width: 760, height: 900), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: ScrollView { AgentCapabilitiesCard(url: url).padding(28) }
            .environment(model).frame(width: 760, height: 900).background(Color(white: 0.11)))
        window.orderFrontRegardless()
        await UIPump.pump(1.5)
        try await WindowSnapshots.shoot(AppAtRestPerfTests.Hosted(model: model, window: window), "capabilities")
    }
}
