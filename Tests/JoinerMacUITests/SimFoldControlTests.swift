import AppKit
import SwiftUI
import Testing
import JoinerProtocol
@testable import JoinerMacUI

/// The fold button on a simulator tile: shown for folding device types only, one icon that says
/// what a click does.
@MainActor
@Suite(.serialized) struct SimFoldControlTests {
    typealias F = OverviewFixtures
    typealias W = WindowSnapshots

    @Test func foldableByDeviceTypeOnly() {
        #expect(SimFoldControl.isFoldable(deviceTypeIdentifier: "com.apple.CoreSimulator.SimDeviceType.iPhone-Duo"))
        #expect(SimFoldControl.isFoldable(deviceTypeIdentifier: "com.apple.CoreSimulator.SimDeviceType.V68"))
        #expect(!SimFoldControl.isFoldable(deviceTypeIdentifier: "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro"))
        #expect(!SimFoldControl.isFoldable(deviceTypeIdentifier: nil))
    }

    @Test func deviceTypeComesFromTheDeviceListNotTheName() {
        let json = Data("""
        {"devices": {"com.apple.CoreSimulator.SimRuntime.iOS-27-1": [
          {"udid": "A", "name": "Relay Duo", "state": "Booted", "deviceTypeIdentifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-Duo"},
          {"udid": "B", "name": "iPhone Duo", "state": "Booted", "deviceTypeIdentifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro"}
        ]}}
        """.utf8)
        #expect(SimFoldControl.isFoldable(deviceTypeIdentifier: SimFoldControl.deviceType(udid: "A", listJSON: json)))
        #expect(!SimFoldControl.isFoldable(deviceTypeIdentifier: SimFoldControl.deviceType(udid: "B", listJSON: json)))
        #expect(SimFoldControl.deviceType(udid: "C", listJSON: json) == nil)
        #expect(SimFoldControl.deviceType(udid: "A", listJSON: Data("nope".utf8)) == nil)
    }

    @Test func buttonSaysWhatAClickDoes() {
        #expect(SimFoldControl.folded(hingeAngle: nil) == nil)
        #expect(SimFoldControl.folded(hingeAngle: 0) == true)
        #expect(SimFoldControl.folded(hingeAngle: 90) == false)
        #expect(SimFoldControl.folded(hingeAngle: 180) == false)
        #expect(SimFoldControl.help(folded: true) == "Unfold" && SimFoldControl.request(folded: true) == "unfolded")
        #expect(SimFoldControl.help(folded: false) == "Fold" && SimFoldControl.request(folded: false) == "folded")
        #expect(SimFoldControl.request(folded: nil) == "toggle")
        for f in [true, false, nil] as [Bool?] {
            #expect(NSImage(systemSymbolName: SimFoldControl.symbol(folded: f), accessibilityDescription: nil) != nil)
        }
    }

    /// The Devices panel with an open Duo (renamed, so only its type marks it foldable) and an ordinary
    /// iPhone: the fold button sits after rotate on the Duo only. Writes `win-devices-fold.png` (and a
    /// folded one) when JOINER_SNAPSHOT_DIR is set.
    @Test func devicesPanelShowsFoldOnTheDuoOnly() async throws {
        guard W.dir != nil else { return }
        LiveDevicePreviewSource.noteFolds(id: "DUO-1", true)
        LiveDevicePreviewSource.noteFolds(id: "IPH-1", false)
        func system(hinge: Double) -> SystemSnapshot {
            var s = AppAtRestPerfTests.system(0.2)
            s.devices = [
                DeviceLease(id: "DUO-1", platform: .ios, name: "Relay Duo", holderSessionID: "b-reader",
                            hingeAngle: hinge, simMode: "slim", memoryBytes: 900 << 20),
                DeviceLease(id: "IPH-1", platform: .ios, name: "iPhone 17 Pro", holderSessionID: "b-agent1",
                            simMode: "slim", memoryBytes: 820 << 20),
            ]
            s.maxDevices = 5
            return s
        }
        for (name, hinge) in [("devices-fold", 180.0), ("devices-fold-folded", 0)] {
            let h = await W.host(.project(F.bible.id), width: 1440, height: 900, system: system(hinge: hinge)) { m in
                m.panels[F.bible.id] = .devices
                m.deviceTabs[F.bible.id] = .live
            }
            try await W.shoot(h, name)
        }
    }
}
