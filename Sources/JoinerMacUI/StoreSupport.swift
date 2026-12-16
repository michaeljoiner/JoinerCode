import SwiftUI
import AppKit
import ImageIO

/// One captured screenshot under `<project>/.joiner/store/<locale>/<device>/NN.png`.
/// `path` is nil for demo placeholders.
struct StoreShot: Identifiable, Hashable {
    var id: String
    var locale: String
    var device: String
    var name: String
    var path: String?
    var caption: String?
    var tint: String = "#1d2a44"
}

/// What `.joiner/store/plan.json` says (the `plan_json` argument of store_capture), parsed loosely.
struct StorePlanInfo: Equatable {
    var raw: String
    var bundleID: String
    var devices: [String]
    var locales: [String]
    var appearances: [String]
    var screens: [String]

    var shotCount: Int { devices.count * locales.count * max(appearances.count, 1) * screens.count }
    var summary: String {
        "\(screens.count) screens × \(devices.count) device\(devices.count == 1 ? "" : "s") × \(locales.count) language\(locales.count == 1 ? "" : "s")"
            + (appearances.count > 1 ? " × light and dark" : "")
    }

    static func parse(_ raw: String) -> StorePlanInfo? {
        guard let obj = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any] else { return nil }
        let screens = (obj["screens"] as? [[String: Any]])?.compactMap { $0["name"] as? String } ?? []
        return StorePlanInfo(raw: raw, bundleID: obj["bundleId"] as? String ?? "",
                             devices: obj["devices"] as? [String] ?? [], locales: obj["locales"] as? [String] ?? [],
                             appearances: obj["appearances"] as? [String] ?? [], screens: screens)
    }
}

/// Reads the store folder. Plain file IO, call it off the main thread for big trees.
enum StoreFiles {
    static func dir(_ root: String) -> String { root + "/.joiner/store" }

    static func readPlan(root: String) -> StorePlanInfo? {
        guard let raw = try? String(contentsOfFile: dir(root) + "/plan.json", encoding: .utf8) else { return nil }
        return StorePlanInfo.parse(raw)
    }

    /// `captions.json`: `{"en-US": ["caption for shot 1", ...]}`. Optional.
    static func readCaptions(root: String) -> [String: [String]] {
        guard let data = FileManager.default.contents(atPath: dir(root) + "/captions.json"),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: [String]] else { return [:] }
        return obj
    }

    /// `listing.json`: `{"en-US": {"name": "", "subtitle": "", "keywords": "", "description": "", "promotionalText": ""}}`.
    static func readListing(root: String) -> [String: [String: String]] {
        guard let data = FileManager.default.contents(atPath: dir(root) + "/listing.json"),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: [String: String]] else { return [:] }
        return obj
    }

    // MARK: Writers (same files the store_*_write tools use)

    private static func writeJSON(_ obj: Any, to path: String) throws {
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        var data = try JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        data.append(0x0A)
        try data.write(to: URL(fileURLWithPath: path), options: .atomic)
    }

    static let listingFields = ["name", "subtitle", "keywords", "promotionalText", "description", "whatsNew"]

    /// Replaces one locale of listing.json and keeps the others.
    static func writeListing(root: String, locale: String, fields: [String: String]) throws {
        var all = readListing(root: root)
        var entry: [String: String] = [:]
        for k in listingFields { entry[k] = fields[k] ?? "" }
        all[locale] = entry
        try writeJSON(all, to: dir(root) + "/listing.json")
    }

    /// Replaces one locale's captions (an empty list removes it).
    static func writeCaptions(root: String, locale: String, captions: [String]) throws {
        var all = readCaptions(root: root)
        if captions.isEmpty { all.removeValue(forKey: locale) } else { all[locale] = captions }
        try writeJSON(all, to: dir(root) + "/captions.json")
    }

    /// `config.json`: ascAppId, playPackage, scheme, teamID, betaGroups, primaryLocale. Unknown keys are kept.
    static func readConfig(root: String) -> [String: Any] {
        guard let data = FileManager.default.contents(atPath: dir(root) + "/config.json"),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return obj
    }

    static func updateConfig(root: String, _ changes: [String: Any?]) throws {
        var c = readConfig(root: root)
        for (k, v) in changes { if let v { c[k] = v } else { c.removeValue(forKey: k) } }
        try writeJSON(c, to: dir(root) + "/config.json")
    }

    static func scan(root: String) -> [StoreShot] {
        let fm = FileManager.default
        let base = dir(root)
        let captions = readCaptions(root: root)
        var out: [StoreShot] = []
        for locale in ((try? fm.contentsOfDirectory(atPath: base)) ?? []).sorted() {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: base + "/" + locale, isDirectory: &isDir), isDir.boolValue, locale != "previews" else { continue }
            for device in ((try? fm.contentsOfDirectory(atPath: base + "/" + locale)) ?? []).sorted() {
                let folder = "\(base)/\(locale)/\(device)"
                let files = ((try? fm.contentsOfDirectory(atPath: folder)) ?? []).filter { $0.lowercased().hasSuffix(".png") }.sorted()
                for (i, f) in files.enumerated() {
                    out.append(StoreShot(id: "\(folder)/\(f)", locale: locale, device: device, name: f, path: "\(folder)/\(f)",
                                         caption: captions[locale].flatMap { $0.indices.contains(i) ? $0[i] : nil }))
                }
            }
        }
        return out
    }

    static func previews(root: String) -> [(name: String, bytes: Int64)] {
        let folder = dir(root) + "/previews"
        return ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).filter { $0.lowercased().hasSuffix(".mp4") }.sorted().map {
            let attrs = try? FileManager.default.attributesOfItem(atPath: folder + "/" + $0)
            return ($0, (attrs?[.size] as? Int64) ?? 0)
        }
    }

    /// `.maestro/*.yaml` and `.yml`, relative paths, sorted.
    static func flows(root: String) -> [String] {
        let base = root + "/.maestro"
        guard let e = FileManager.default.enumerator(atPath: base) else { return [] }
        var out: [String] = []
        for case let f as String in e where f.hasSuffix(".yaml") || f.hasSuffix(".yml") { out.append(".maestro/" + f) }
        return out.sorted()
    }

    /// Shots longer than this are likely to overflow a framed caption (store_frame advises under 40).
    static let captionLimit = 40
}

final class SendableImage: @unchecked Sendable {
    let image: NSImage
    init(_ image: NSImage) { self.image = image }
}

/// Thumbnails decoded off the main thread with ImageIO (never the full bitmap) and cached.
final class ThumbnailCache: @unchecked Sendable {
    static let shared = ThumbnailCache()
    private let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 200
        return c
    }()

    func cached(_ path: String) -> NSImage? { cache.object(forKey: path as NSString) }

    func load(_ path: String, maxPixel: Int = 360) async -> NSImage? {
        if let hit = cached(path) { return hit }
        let img = await Self.decode(path, maxPixel: maxPixel)
        if let img { cache.setObject(img, forKey: path as NSString) }
        return img
    }

    /// Decodes a bounded thumbnail off the main thread without consulting or writing the shared cache.
    static func decode(_ path: String, maxPixel: Int = 360) async -> NSImage? {
        await Task.detached(priority: .utility) { () -> SendableImage? in
            let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                         kCGImageSourceCreateThumbnailWithTransform: true,
                                         kCGImageSourceThumbnailMaxPixelSize: maxPixel]
            guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
                  let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
            return SendableImage(NSImage(cgImage: cg, size: NSSize(width: cg.width / 2, height: cg.height / 2)))
        }.value?.image
    }
}

/// A screenshot thumbnail, or a tinted placeholder (demo and while decoding).
struct ShotThumb: View {
    let shot: StoreShot
    var width: CGFloat = 108
    var height: CGFloat = 200
    @State private var image: NSImage?

    var body: some View {
        ZStack {
            if let image {
                Image(nsImage: image).resizable().scaledToFill()
            } else if shot.path == nil {
                DemoShot(shot: shot)
            } else {
                Rectangle().fill(QI.text.opacity(0.05))
            }
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: JC.Radius.card, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: JC.Radius.card, style: .continuous).strokeBorder(JC.Fill.hairline, lineWidth: 1))
        .task(id: shot.path) {
            guard let p = shot.path else { return }
            image = ThumbnailCache.shared.cached(p)
            if image == nil { image = await ThumbnailCache.shared.load(p) }
        }
        .accessibilityLabel(shot.caption ?? shot.name)
    }
}

/// Demo-mode stand-in for a framed screenshot: caption over a phone.
struct DemoShot: View {
    let shot: StoreShot
    var body: some View {
        VStack(spacing: 8) {
            Text(shot.caption ?? "").font(JC.ui(JC.Size.footnote, weight: .bold)).multilineTextAlignment(.center).lineLimit(3)
                .foregroundStyle(.white).padding(.horizontal, 8)
            Text(shot.name).font(JC.ui(JC.Size.heading, weight: .bold)).foregroundStyle(JC.orange)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(hex: "#0b0b0d"))
                .clipShape(UnevenRoundedRectangle(topLeadingRadius: 12, topTrailingRadius: 12))
                .overlay(UnevenRoundedRectangle(topLeadingRadius: 12, topTrailingRadius: 12).strokeBorder(QI.separator, lineWidth: 3))
                .padding(.horizontal, 12)
        }
        .padding(.top, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(hex: shot.tint))
    }
}
