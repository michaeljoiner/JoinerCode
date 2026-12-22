import AppKit
import SwiftUI
import JoinerProtocol

// The shape of a device's screen, so its frame fits the screen instead of the screen being cut to fit a
// frame. Simulators: Xcode's own device profile (corner radius of each display, Dynamic Island, notch
// artwork). Android: the rounded corners the device reports.

/// How a device's screen is cut. Lengths are in the device's points (iOS) or pixels (Android).
struct DeviceShape: Equatable, Sendable {
    enum Sensor: Equatable, Sendable {
        case none
        /// The Dynamic Island: a capsule this far from the top edge of the portrait screen.
        case island(top: CGFloat)
        /// A notch: Apple's artwork for it, drawn at its own size against the top edge.
        case notch(URL)
    }
    /// Corner radius of each built-in display, by its native pixel size.
    struct Display: Equatable, Sendable { var pixels: CGSize; var scale: CGFloat; var radius: CGFloat }
    var displays: [Display] = []
    var sensor: Sensor = .none

    static let islandSize = CGSize(width: 126, height: 37)

    /// The display with these pixels, either way up.
    func display(for pixels: CGSize) -> Display? {
        displays.first { $0.pixels == pixels || $0.pixels == CGSize(width: pixels.height, height: pixels.width) }
            ?? (displays.count == 1 ? displays.first : nil)
    }

    /// Corner radius as a share of the screen's short side. Unknown devices get a small one, which
    /// never hides anything.
    func cornerFraction(for pixels: CGSize?) -> CGFloat {
        guard let d = pixels.flatMap(display(for:)) ?? displays.first else { return Self.unknownCorner }
        let short = min(d.pixels.width, d.pixels.height)
        guard short > 0, d.scale > 0 else { return Self.unknownCorner }
        return min(0.5, max(0, d.radius * d.scale / short))
    }
    static let unknownCorner: CGFloat = 0.04

    // MARK: Simulators

    /// From a device type's `capabilities.plist` and `profile.plist`. `resources`: the folder they're in.
    static func simulator(capabilities raw: [String: Any], profile: [String: Any], resources: URL) -> DeviceShape {
        let caps = (raw["capabilities"] as? [String: Any]) ?? raw
        let main = (caps["DeviceCornerRadius"] as? NSNumber)?.doubleValue ?? 0
        var shape = DeviceShape()
        for d in caps["displays"] as? [[String: Any]] ?? [] where d["displayType"] as? String == "integrated" {
            func n(_ k: String) -> Double? { (d[k] as? NSNumber)?.doubleValue }
            guard let w = n("width"), let h = n("height"), w > 0, h > 0 else { continue }
            // The smallest corner: a folding phone's hinge side is nearly square, and one radius for all
            // four must not cut into it.
            let corners = ["UL", "UR", "LL", "LR"].compactMap { n("cornerRadius" + $0) }
            let scale = n("scale") ?? 1
            var radius = corners.min() ?? main
            // Apple's picture of what the screen shows. On a few devices it is squarer than the radius they list.
            if let mask = d["framebufferMaskIdentifier"] as? String ?? profile["framebufferMask"] as? String {
                radius = trimmed(radius, scale: scale, pixels: CGSize(width: w, height: h), mask: resources.appending(path: mask + ".pdf"))
            }
            shape.displays.append(Display(pixels: CGSize(width: w, height: h), scale: scale, radius: radius))
        }
        if (caps["DeviceSupportsDynamicIsland"] as? Bool) == true {
            // 11 points down on the phones with 55 point corners, 14 on the later, rounder ones.
            shape.sensor = .island(top: main > 58 ? 14 : 11)
        } else if let name = profile["sensorBarImage"] as? String {
            shape.sensor = .notch(resources.appending(path: name + ".pdf"))
        }
        return shape
    }

    /// The largest radius up to `radius` that hides nothing the device's mask shows, looking at the bottom
    /// left corner (masks are the same on both sides, and the top ones have the notch cut out).
    static func trimmed(_ radius: CGFloat, scale: CGFloat, pixels: CGSize, mask url: URL) -> CGFloat {
        let side = Int((radius * scale * 1.6).rounded(.up))
        guard side > 0, side < 1000, let page = CGPDFDocument(url as CFURL)?.page(at: 1) else { return radius }
        let box = page.getBoxRect(.mediaBox)
        guard box.width > 0, box.height > 0 else { return radius }
        func coverage(_ draw: (CGContext) -> Void) -> [UInt8]? {
            var bytes = [UInt8](repeating: 0, count: side * side)
            let ok = bytes.withUnsafeMutableBytes { p in
                guard let c = CGContext(data: p.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side,
                                        space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue) else { return false }
                draw(c)
                return true
            }
            return ok ? bytes : nil
        }
        guard let shown = coverage({ c in
            c.scaleBy(x: pixels.width / box.width, y: pixels.height / box.height)
            c.translateBy(x: -box.minX, y: -box.minY)
            c.drawPDFPage(page)
        }) else { return radius }
        var r = radius
        while r > 0 {
            let path = Path(roundedRect: CGRect(origin: .zero, size: pixels), cornerRadius: r * scale, style: .continuous).cgPath
            guard let ours = coverage({ $0.addPath(path); $0.fillPath() }) else { return radius }
            if !zip(shown, ours).contains(where: { $0 > 200 && $1 < 55 }) { return r }
            r -= 0.5
        }
        return 0
    }

    private static let typeFolders = [
        "/Library/Developer/CoreSimulator/Profiles/DeviceTypes",
        NSHomeDirectory() + "/Library/Developer/CoreSimulator/Profiles/DeviceTypes",
    ]

    /// The shape of simulator `udid`, read from disk: its device type, else one with the device's name.
    static func loadSimulator(udid: String, name: String) -> DeviceShape? {
        func plist(_ url: URL) -> [String: Any]? {
            (try? Data(contentsOf: url)).flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] }
        }
        let device = URL(fileURLWithPath: NSHomeDirectory() + "/Library/Developer/CoreSimulator/Devices/\(udid)/device.plist")
        let type = plist(device)?["deviceType"] as? String
        for folder in typeFolders {
            let bundles = (try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: folder), includingPropertiesForKeys: nil)) ?? []
            let found = bundles.first { b in
                guard b.pathExtension == "simdevicetype" else { return false }
                guard let type else { return b.deletingPathExtension().lastPathComponent == name }
                return plist(b.appending(path: "Contents/Info.plist"))?["CFBundleIdentifier"] as? String == type
            }
            guard let resources = found?.appending(path: "Contents/Resources"),
                  let caps = plist(resources.appending(path: "capabilities.plist")) else { continue }
            return simulator(capabilities: caps, profile: plist(resources.appending(path: "profile.plist")) ?? [:], resources: resources)
        }
        return nil
    }

    // MARK: Android

    /// From `dumpsys display`: the smallest of the corner radii, and the size of the screen they're on.
    static func android(dumpsys text: String) -> DeviceShape? {
        func numbers(_ pattern: String) -> [[Double]] {
            guard let re = try? NSRegularExpression(pattern: pattern) else { return [] }
            return re.matches(in: text, range: NSRange(text.startIndex..., in: text)).map { m in
                (1..<m.numberOfRanges).compactMap { Range(m.range(at: $0), in: text).flatMap { Double(text[$0]) } }
            }
        }
        let radii = numbers(#"RoundedCorner\{position=\w+, radius=(\d+)"#).compactMap(\.first)
        guard let size = numbers(#"real (\d+) x (\d+)"#).first(where: { $0.count == 2 }) else { return nil }
        return DeviceShape(displays: [Display(pixels: CGSize(width: size[0], height: size[1]), scale: 1, radius: radii.min() ?? 0)])
    }

    // MARK: Cache

    @MainActor private static var cache: [String: DeviceShape] = [:]

    @MainActor static func cached(_ id: String) -> DeviceShape? { cache[id] }

    /// The device's shape, read once per device. Nil when it can't be told.
    @MainActor static func load(_ lease: DeviceLease) async -> DeviceShape? {
        if let c = cache[lease.id] { return c }
        let id = lease.id, name = lease.name
        let shape: DeviceShape?
        if lease.platform == .ios {
            shape = await Task.detached(priority: .utility) { loadSimulator(udid: id, name: name) }.value
        } else if let adb = CaptureProcess.adbPath(), let out = await CaptureProcess.run(adb, ["-s", id, "shell", "dumpsys", "display"]) {
            shape = android(dumpsys: String(decoding: out, as: UTF8.self))
        } else {
            shape = nil
        }
        if let shape { cache[id] = shape }
        return shape
    }
}

/// The Dynamic Island or notch over a simulator's picture, which comes without one. Drawn for the portrait
/// screen and turned with it, so it sits where the real one would in landscape too.
struct DeviceSensor: View {
    let sensor: DeviceShape.Sensor
    /// Short side of the screen as drawn, and how many device points it stands for.
    let width: CGFloat
    let height: CGFloat
    let points: CGFloat
    /// Clockwise quarter turns the screen is shown at.
    let turns: Int

    var body: some View {
        let k = points > 0 ? width / points : 0
        Group {
            switch sensor {
            case .none: EmptyView()
            case .island(let top):
                Capsule().fill(Color.black)
                    .frame(width: DeviceShape.islandSize.width * k, height: DeviceShape.islandSize.height * k)
                    .padding(.top, top * k)
            case .notch(let url):
                if let art = NSImage(contentsOf: url) {
                    Image(nsImage: art).resizable().frame(width: art.size.width * k, height: art.size.height * k)
                }
            }
        }
        .frame(width: width, height: height, alignment: .top)
        .rotationEffect(.degrees(90 * Double(turns)))
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
