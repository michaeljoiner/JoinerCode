import AppKit
import SwiftUI
import Testing
import JoinerProtocol
@testable import JoinerMacUI

/// The Add a Computer sheet. Writes `win-add-computer.png` only when JOINER_SNAPSHOT_DIR is set.
@MainActor
@Suite(.serialized) struct AddComputerSnapshots {
    @Test func sheet() async throws {
        guard WindowSnapshots.dir != nil else { return }
        let model = AppModel(offline: ())
        let size = NSSize(width: JC.z(560), height: JC.z(600))
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -9000, y: -9000), size: size), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: AddComputerSheet(existing: [], onSave: { _, _ in }, onCancel: {})
            .environment(model).preferredColorScheme(.dark))
        window.orderFrontRegardless()
        await UIPump.pump(1.5)
        try await WindowSnapshots.shoot(AppAtRestPerfTests.Hosted(model: model, window: window), "add-computer")
    }
}
