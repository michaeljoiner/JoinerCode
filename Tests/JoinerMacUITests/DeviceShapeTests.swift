import AppKit
import Testing
@testable import JoinerMacUI

@MainActor @Suite struct DeviceShapeTests {
    /// The frame takes the picture's shape, so filling it never cuts anything off, and it stays inside the
    /// box the panel and the pop-out window plan for.
    @Test func framesKeepTheScreensShape() {
        let sizes = [(1206, 2622), (750, 1334), (1280, 2856), (1080, 1920), (1440, 3200), (2064, 2752), (2752, 2064), (2622, 1206), (1398, 2034)]
        for (w, h) in sizes {
            let px = CGSize(width: w, height: h), box = DeviceFrame.screenSize(forPixels: px)
            let cut = abs(box.width / box.height - px.width / px.height) / (px.width / px.height)
            #expect(cut < 0.01, "\(w)x\(h) got \(box)")
            if h >= w { #expect(box.width <= DeviceFrame.screen.width && box.height <= DeviceFrame.screen.height) }
        }
        #expect(DeviceFrame.screenSize(forPixels: nil) == DeviceFrame.screen)
    }

    @Test func fitLeavesRoomForALandscapeTablet() {
        let box = DeviceFrame.screenSize(forPixels: CGSize(width: 2752, height: 2064))
        let tile = CGSize(width: DeviceFrame.wideTileWidth, height: box.height + 2 * DeviceFrame.inset)
        let area = CGSize(width: 600, height: 400)
        let s = DevicesPanel.fitScale(count: 1, tile: tile, area: area)
        #expect(tile.height * s + DevicesPanel.tileChrome <= area.height)
        #expect(tile.width * s <= area.width)
    }

    private func display(_ w: Int, _ h: Int, _ scale: Double, _ r: [Double], type: String = "integrated") -> [String: Any] {
        ["displayType": type, "width": w, "height": h, "scale": scale,
         "cornerRadiusUL": r[0], "cornerRadiusUR": r[1], "cornerRadiusLL": r[2], "cornerRadiusLR": r[3]]
    }

    @Test func readsSimulatorProfiles() throws {
        let dir = URL(fileURLWithPath: "/types/x")
        let pro = DeviceShape.simulator(capabilities: ["capabilities": [
            "DeviceCornerRadius": 62.0, "DeviceSupportsDynamicIsland": true,
            "displays": [display(1206, 2622, 3, [62, 62, 62, 62]), display(7680, 4320, 3, [0, 0, 0, 0], type: "scene")],
        ] as [String: Any]], profile: ["sensorBarImage": "blank"], resources: dir)
        #expect(pro.displays.count == 1)
        #expect(pro.sensor == .island(top: 14))
        #expect(abs(pro.cornerFraction(for: CGSize(width: 2622, height: 1206)) - 62.0 / 402) < 0.001)

        let se = DeviceShape.simulator(capabilities: ["DeviceCornerRadius": 0.0, "displays": [display(750, 1334, 2, [0, 0, 0, 0])]], profile: [:], resources: dir)
        #expect(se.sensor == .none)
        #expect(se.cornerFraction(for: CGSize(width: 750, height: 1334)) == 0)

        let notch = DeviceShape.simulator(capabilities: ["DeviceCornerRadius": 47.0, "DeviceSupportsDynamicIsland": false], profile: ["sensorBarImage": "bar"], resources: dir)
        #expect(notch.sensor == .notch(dir.appending(path: "bar.pdf")))

        // A folding phone: each screen has its own corners, and the nearly square hinge side wins.
        let duo = DeviceShape.simulator(capabilities: ["displays": [display(1398, 2034, 3, [8, 59, 8, 59]), display(2007, 2853, 3, [55, 55, 55, 55])]], profile: [:], resources: dir)
        #expect(abs(duo.cornerFraction(for: CGSize(width: 1398, height: 2034)) - 24.0 / 1398) < 0.001)
        #expect(abs(duo.cornerFraction(for: CGSize(width: 2853, height: 2007)) - 165.0 / 2007) < 0.001)
    }

    /// Against Apple's own mask for every iPhone and iPad this Mac's Xcode knows: our corners hide nothing the
    /// device shows. Passes without checking anything where Xcode isn't installed.
    @Test func cornersHideNothingOnAnyInstalledDevice() async throws {
        let root = URL(fileURLWithPath: "/Library/Developer/CoreSimulator/Profiles/DeviceTypes")
        let types = ((try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("iPhone") || $0.lastPathComponent.hasPrefix("iPad") }
        func plist(_ url: URL) -> [String: Any]? {
            (try? Data(contentsOf: url)).flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] }
        }
        for type in types {
            let dir = type.appending(path: "Contents/Resources")
            guard let caps = plist(dir.appending(path: "capabilities.plist")), let profile = plist(dir.appending(path: "profile.plist")) else { continue }
            let listed = ((caps["capabilities"] as? [String: Any]) ?? caps)["displays"] as? [[String: Any]] ?? []
            for d in DeviceShape.simulator(capabilities: caps, profile: profile, resources: dir).displays {
                let raw = listed.first { ($0["width"] as? NSNumber)?.doubleValue == d.pixels.width && $0["displayType"] as? String == "integrated" }
                guard let mask = raw?["framebufferMaskIdentifier"] as? String ?? profile["framebufferMask"] as? String else { continue }
                let again = DeviceShape.trimmed(d.radius, scale: d.scale, pixels: d.pixels, mask: dir.appending(path: mask + ".pdf"))
                #expect(again == d.radius, "\(type.lastPathComponent) \(d.pixels)")
                #expect(d.radius > 0 || (raw?["cornerRadiusLL"] as? NSNumber)?.doubleValue ?? 0 == 0, "\(type.lastPathComponent) lost its corners")
            }
        }
    }

    @Test func readsAndroidCorners() throws {
        let text = "DisplayInfo{\"Built-in Screen\", real 1280 x 2856, RoundedCorners{[RoundedCorner{position=TopLeft, radius=157, center=Point(157, 157)}, RoundedCorner{position=TopRight, radius=150, center=Point(1, 1)}]}"
        let shape = try #require(DeviceShape.android(dumpsys: text))
        #expect(abs(shape.cornerFraction(for: CGSize(width: 1280, height: 2856)) - 150.0 / 1280) < 0.001)
        #expect(DeviceShape.android(dumpsys: "real 800 x 1280")?.cornerFraction(for: nil) == 0)
        #expect(DeviceShape.android(dumpsys: "nothing") == nil)
        #expect(DeviceShape().cornerFraction(for: nil) == DeviceShape.unknownCorner)
    }
}
