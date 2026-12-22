import Foundation
import CoreGraphics
import CoreText
import ImageIO
import UniformTypeIdentifiers

// MARK: Capture plan

/// `-AppleLanguages (xx) -AppleLocale xx_YY`. A script subtag stays in the language (zh-Hans-CN gives `(zh-Hans)` and `zh_CN`).
public func localeLaunchArguments(_ locale: String) -> [String] {
    let parts = locale.replacingOccurrences(of: "_", with: "-").split(separator: "-").map(String.init)
    guard let lang = parts.first else { return [] }
    var language = lang
    var region: String?
    for p in parts.dropFirst() {
        if p.count == 4, p.allSatisfy(\.isLetter) { language += "-" + p }
        else { region = p }
    }
    return ["-AppleLanguages", "(\(language))", "-AppleLocale", region.map { "\(lang)_\($0)" } ?? lang]
}

public struct StoreScreen: Sendable, Equatable {
    public var name: String
    public var flow: String?
    public var deepLink: String?
    public var launchArguments: [String]
    public var settle: Double
    public init(name: String, flow: String? = nil, deepLink: String? = nil, launchArguments: [String] = [], settle: Double = 1.5) {
        self.name = name; self.flow = flow; self.deepLink = deepLink; self.launchArguments = launchArguments; self.settle = settle
    }
}

public struct StoreShot: Sendable, Equatable {
    public var device: String
    public var locale: String
    public var appearance: Appearance
    public var screen: StoreScreen
    /// `<locale>/<device>/NN.png`, relative to `<project>/.joiner/store`.
    public var relativePath: String
    public var launchArguments: [String]
}

public struct StoreCapturePlan: Sendable, Equatable {
    public var bundleID: String
    public var devices: [String]
    public var locales: [String]
    public var appearances: [Appearance]
    public var screens: [StoreScreen]

    public static func parse(_ json: String) throws -> StoreCapturePlan {
        guard let o = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] else {
            throw AppDevError.invalid("plan_json must be a JSON object")
        }
        guard let bundle = o["bundleId"] as? String, !bundle.isEmpty else { throw AppDevError.invalid("plan needs bundleId") }
        let devices = (o["devices"] as? [String]) ?? []
        guard !devices.isEmpty else { throw AppDevError.invalid("plan needs devices: simulator names such as \"iPhone 17 Pro\"") }
        let locales = ((o["locales"] as? [String]) ?? ["en-US"])
        // Locales become folder names under .joiner/store, so only locale codes are accepted.
        if let bad = locales.first(where: { !SafeInput.isValidLocale($0) }) {
            throw AppDevError.invalid("locale '\(bad.prefix(40))' is not a locale code such as en-US or pt-BR")
        }
        let ap = ((o["appearances"] as? [String]) ?? ["light"]).compactMap(Appearance.init(rawValue:))
        guard !ap.isEmpty else { throw AppDevError.invalid("appearances must contain light or dark") }
        guard let rawScreens = o["screens"] as? [[String: Any]], !rawScreens.isEmpty else { throw AppDevError.invalid("plan needs screens") }
        var screens: [StoreScreen] = []
        for s in rawScreens {
            guard let name = s["name"] as? String, !name.isEmpty else { throw AppDevError.invalid("every screen needs a name") }
            let flow = s["flow"] as? String, link = s["deepLink"] as? String
            screens.append(StoreScreen(name: name, flow: flow, deepLink: link, launchArguments: (s["launchArguments"] as? [String]) ?? [],
                                       settle: (s["settle"] as? Double) ?? 1.5))
        }
        return StoreCapturePlan(bundleID: bundle, devices: devices, locales: locales, appearances: ap, screens: screens)
    }

    public static func directoryName(forDevice d: String) -> String { GoldenDevice.sanitize(d) }

    /// Device, then locale, then appearance, then screen. The first appearance writes `NN.png`; others write `NN-dark.png` style names so files never collide.
    public func expand() -> [StoreShot] {
        var out: [StoreShot] = []
        for d in devices { for l in locales { for (ai, a) in appearances.enumerated() { for (i, s) in screens.enumerated() {
            let nn = String(format: "%02d", i + 1)
            let file = ai == 0 ? "\(nn).png" : "\(nn)-\(a.rawValue).png"
            out.append(StoreShot(device: d, locale: l, appearance: a, screen: s,
                                 relativePath: "\(l)/\(Self.directoryName(forDevice: d))/\(file)",
                                 launchArguments: localeLaunchArguments(l) + s.launchArguments))
        } } } }
        return out
    }

    /// Time 9:41, full battery, four cellular and three Wi-Fi bars.
    public static let statusBar = StatusBarOverride(time: "9:41", wifiBars: 3, cellularBars: 4, batteryState: "charged", batteryLevel: 100)
}

// MARK: Device sizes

public struct StoreDevice: Sendable, Equatable {
    public var name: String
    public var cls: ScreenshotClass?
    public var family: ScreenshotClass.Family
    public var canvas: PixelSize

    /// A class id (`iphone-6.9`) gives that class's preferred size; a simulator name gives its native size.
    /// Sizes come from `ScreenshotSpec` (checked 2026-10-18 by its author); I did not re-verify them against Apple's live page.
    public static func resolve(_ name: String) throws -> StoreDevice {
        if let c = ScreenshotSpec.all.first(where: { $0.id == name.lowercased() }) {
            return StoreDevice(name: name, cls: c, family: c.family, canvas: c.preferred)
        }
        if let size = ScreenshotSpec.simulatorNativeSize[name] {
            let c = ScreenshotSpec.classes(accepting: size).first
            return StoreDevice(name: name, cls: c, family: c?.family ?? (name.hasPrefix("iPad") ? .ipad : .iphone), canvas: size)
        }
        let known = (ScreenshotSpec.all.map(\.id) + ScreenshotSpec.simulatorNativeSize.keys.sorted()).joined(separator: ", ")
        throw AppDevError.invalid("Unknown device \"\(name)\". Use a class id or simulator name: \(known)")
    }
}

// MARK: Layout

public struct FrameRect: Sendable, Equatable {
    public var x: Double, y: Double, width: Double, height: Double
    public var maxY: Double { y + height }
}

public struct FrameLayout: Sendable, Equatable {
    public var canvas: PixelSize
    public var caption: FrameRect
    /// Where the screenshot lands. It may run past the bottom edge on purpose (a cropped device look).
    public var screen: FrameRect
    public var cornerRadius: Double
    public var bezel: Double

    public static func compute(canvas: PixelSize, image: PixelSize, family: ScreenshotClass.Family) -> FrameLayout {
        let w = Double(canvas.width), h = Double(canvas.height)
        let margin = 0.06 * w
        let caption = FrameRect(x: margin, y: 0.045 * h, width: w - 2 * margin, height: 0.16 * h)
        let sw = (family == .ipad ? 0.74 : 0.80) * w
        let sh = Double(image.height) / Double(max(1, image.width)) * sw
        let screen = FrameRect(x: (w - sw) / 2, y: caption.maxY + 0.035 * h, width: sw, height: sh)
        return FrameLayout(canvas: canvas, caption: caption, screen: screen,
                           cornerRadius: (family == .ipad ? 0.035 : 0.13) * sw, bezel: 0.012 * sw)
    }
}

public enum CaptionFitter {
    public struct Fit: Sendable, Equatable {
        public var fontSize: Double
        public var overflow: Bool
        public var width: Double
        public var height: Double
    }

    /// Largest font size from `maxSize` down to `minSize` whose wrapped text fits the box.
    /// `measure(size, maxWidth)` returns the widest line and the total height at that size. `overflow` is true when even `minSize` does not fit.
    public static func fit(maxWidth: Double, maxHeight: Double, maxSize: Double, minSize: Double,
                           measure: (Double, Double) -> (width: Double, height: Double)) -> Fit {
        var size = maxSize
        while true {
            let m = measure(size, maxWidth)
            if m.width <= maxWidth + 0.5 && m.height <= maxHeight { return Fit(fontSize: size, overflow: false, width: m.width, height: m.height) }
            let next = (size * 0.94 * 4).rounded(.down) / 4
            if next < minSize || next >= size {
                let last = measure(minSize, maxWidth)
                return Fit(fontSize: minSize, overflow: !(last.width <= maxWidth + 0.5 && last.height <= maxHeight), width: last.width, height: last.height)
            }
            size = next
        }
    }
}

// MARK: Renderer

public struct FrameResult: Sendable, Equatable {
    public var outputPath: String
    public var size: PixelSize
    public var fontSize: Double
    public var captionOverflow: Bool
    public var notes: [String]
}

public enum StoreFrame {
    public static func parseHex(_ s: String) -> (r: Double, g: Double, b: Double)? {
        var h = s.trimmingCharacters(in: .whitespaces)
        if h.hasPrefix("#") { h.removeFirst() }
        if h.count == 3 { h = h.map { "\($0)\($0)" }.joined() }
        guard h.count == 6, let v = UInt32(h, radix: 16) else { return nil }
        return (Double((v >> 16) & 255) / 255, Double((v >> 8) & 255) / 255, Double(v & 255) / 255)
    }

    static func luminance(_ c: (r: Double, g: Double, b: Double)) -> Double { 0.2126 * c.r + 0.7152 * c.g + 0.0722 * c.b }

    private static let fontName = "HelveticaNeue-Bold"

    private static func attributed(_ text: String, size: Double, color: CGColor) -> CFAttributedString {
        let font = CTFontCreateWithName(fontName as CFString, CGFloat(size), nil)
        var align = CTTextAlignment.center
        var lineBreak = CTLineBreakMode.byWordWrapping
        var lead = CGFloat(size * 0.08)
        let style: CTParagraphStyle = withUnsafePointer(to: &align) { ap in
            withUnsafePointer(to: &lineBreak) { bp in
                withUnsafePointer(to: &lead) { lp in
                    let settings = [
                        CTParagraphStyleSetting(spec: .alignment, valueSize: MemoryLayout<CTTextAlignment>.size, value: ap),
                        CTParagraphStyleSetting(spec: .lineBreakMode, valueSize: MemoryLayout<CTLineBreakMode>.size, value: bp),
                        CTParagraphStyleSetting(spec: .lineSpacingAdjustment, valueSize: MemoryLayout<CGFloat>.size, value: lp),
                    ]
                    return CTParagraphStyleCreate(settings, settings.count)
                }
            }
        }
        let attrs: [CFString: Any] = [kCTFontAttributeName: font, kCTForegroundColorAttributeName: color, kCTParagraphStyleAttributeName: style]
        return CFAttributedStringCreate(nil, text as CFString, attrs as CFDictionary)
    }

    /// Widest wrapped line and total height of `text` at `size`, using CoreText.
    static func measure(_ text: String, size: Double, maxWidth: Double) -> (width: Double, height: Double) {
        let s = attributed(text, size: size, color: CGColor(gray: 0, alpha: 1))
        let setter = CTFramesetterCreateWithAttributedString(s)
        let path = CGPath(rect: CGRect(x: 0, y: 0, width: maxWidth, height: 100_000), transform: nil)
        let frame = CTFramesetterCreateFrame(setter, CFRange(location: 0, length: 0), path, nil)
        let lines = CTFrameGetLines(frame) as! [CTLine]
        var widest = 0.0
        for l in lines { widest = max(widest, CTLineGetTypographicBounds(l, nil, nil, nil) - CTLineGetTrailingWhitespaceWidth(l)) }
        let fitted = CTFramesetterSuggestFrameSizeWithConstraints(setter, CFRange(location: 0, length: 0), nil,
                                                                  CGSize(width: maxWidth, height: 100_000), nil)
        return (widest, Double(fitted.height))
    }

    public static func render(screenshot: Data, caption: String, backgroundHex: String, device: StoreDevice, output: String) throws -> FrameResult {
        guard let bg = parseHex(backgroundHex) else { throw AppDevError.invalid("background_hex must look like #1A73E8") }
        guard let src = CGImageSourceCreateWithData(screenshot as CFData, nil), let image = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            throw AppDevError.invalid("input is not a readable image")
        }
        let canvas = device.canvas
        let layout = FrameLayout.compute(canvas: canvas, image: PixelSize(image.width, image.height), family: device.family)
        guard let ctx = CGContext(data: nil, width: canvas.width, height: canvas.height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw AppDevError.invalid("could not create a \(canvas.label) bitmap")
        }
        let H = Double(canvas.height)
        func cg(_ r: FrameRect) -> CGRect { CGRect(x: r.x, y: H - r.y - r.height, width: r.width, height: r.height) }

        ctx.setFillColor(CGColor(srgbRed: bg.r, green: bg.g, blue: bg.b, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: canvas.width, height: canvas.height))

        // Caption, shrunk to fit its box.
        var notes: [String] = []
        var fontSize = 0.0
        var overflow = false
        let text = caption.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty {
            let w = Double(canvas.width)
            let fit = CaptionFitter.fit(maxWidth: layout.caption.width, maxHeight: layout.caption.height, maxSize: 0.075 * w, minSize: 0.032 * w) {
                measure(text, size: $0, maxWidth: $1)
            }
            fontSize = fit.fontSize; overflow = fit.overflow
            let dark = luminance(bg) > 0.6
            let color = dark ? CGColor(srgbRed: 0.07, green: 0.07, blue: 0.09, alpha: 1) : CGColor(gray: 1, alpha: 1)
            let setter = CTFramesetterCreateWithAttributedString(attributed(text, size: fit.fontSize, color: color))
            let boxH = max(fit.height, 1)
            // Center vertically in the caption zone; when it overflows, start at the top of the zone.
            let top = overflow ? layout.caption.y : layout.caption.y + (layout.caption.height - boxH) / 2
            let rect = CGRect(x: layout.caption.x, y: H - top - boxH, width: layout.caption.width, height: boxH)
            let frame = CTFramesetterCreateFrame(setter, CFRange(location: 0, length: 0), CGPath(rect: rect, transform: nil), nil)
            CTFrameDraw(frame, ctx)
            if overflow {
                notes.append("Caption does not fit at the smallest size (\(Int(fit.fontSize)) px) in a \(Int(layout.caption.width))x\(Int(layout.caption.height)) box. Shorten it to roughly \(max(8, text.count * 2 / 3)) characters or fewer.")
            } else if fit.fontSize < 0.075 * w {
                notes.append("Caption shrunk to \(Int(fit.fontSize)) px to fit.")
            }
        }

        // Screenshot with a rounded device mask and a thin bezel.
        let screenRect = cg(layout.screen)
        let bezel = layout.bezel
        ctx.saveGState()
        ctx.setFillColor(CGColor(gray: 0.04, alpha: 1))
        ctx.addPath(CGPath(roundedRect: screenRect.insetBy(dx: -bezel, dy: -bezel), cornerWidth: layout.cornerRadius + bezel,
                           cornerHeight: layout.cornerRadius + bezel, transform: nil))
        ctx.fillPath()
        ctx.addPath(CGPath(roundedRect: screenRect, cornerWidth: layout.cornerRadius, cornerHeight: layout.cornerRadius, transform: nil))
        ctx.clip()
        ctx.interpolationQuality = .high
        ctx.draw(image, in: screenRect)
        ctx.restoreGState()
        if layout.screen.maxY < H * 0.9 { notes.append("The screenshot ends well above the bottom edge; use a taller screenshot for a fuller layout.") }

        guard let out = ctx.makeImage() else { throw AppDevError.invalid("rendering failed") }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, UTType.png.identifier as CFString, 1, nil) else {
            throw AppDevError.invalid("could not create a PNG encoder")
        }
        CGImageDestinationAddImage(dest, out, nil)
        guard CGImageDestinationFinalize(dest) else { throw AppDevError.invalid("could not encode the PNG") }
        try FileManager.default.createDirectory(atPath: (output as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try (data as Data).write(to: URL(fileURLWithPath: output))
        return FrameResult(outputPath: output, size: canvas, fontSize: fontSize, captionOverflow: overflow, notes: notes)
    }
}

// MARK: App Preview video

public enum AppPreviewSpec {
    public static let minSeconds = 15.0, maxSeconds = 30.0

    /// Portrait App Preview sizes by screenshot class id. NOT verified against Apple's current App Preview specification:
    /// treat them as best knowledge and check App Store Connect before upload.
    public static let sizes: [String: PixelSize] = [
        "iphone-6.9": PixelSize(886, 1920), "iphone-6.3": PixelSize(886, 1920), "iphone-6.5": PixelSize(886, 1920),
        "ipad-13": PixelSize(1200, 1600), "ipad-11": PixelSize(1200, 1600),
    ]
    public static let unverifiedNote = "Preview sizes are unverified against Apple's current App Preview spec; confirm in App Store Connect before uploading."

    public static func size(for device: StoreDevice, landscape: Bool) -> PixelSize? {
        guard let id = device.cls?.id, let s = sizes[id] else { return nil }
        return landscape ? s.landscape : s
    }

    /// Throws when the trimmed clip is outside 15 to 30 seconds.
    public static func duration(start: Double, end: Double) throws -> Double {
        guard start >= 0, end > start else { throw AppDevError.invalid("end_s must be greater than start_s, and start_s must not be negative") }
        let d = end - start
        guard d >= minSeconds, d <= maxSeconds else {
            throw AppDevError.invalid(String(format: "App Previews must run 15 to 30 seconds; this clip is %.1f s. Adjust start_s and end_s.", d))
        }
        return d
    }

    /// Scale to fit, pad to the exact size, 30 fps, H.264 high profile, plus a silent stereo AAC track (App Store Connect wants audio).
    public static func ffmpegArguments(input: String, output: String, start: Double, duration: Double, size: PixelSize) -> [String] {
        let w = size.width, h = size.height
        let vf = "scale=\(w):\(h):force_original_aspect_ratio=decrease,pad=\(w):\(h):(ow-iw)/2:(oh-ih)/2:color=black,setsar=1,fps=30"
        return ["-y", "-ss", String(format: "%.3f", start), "-t", String(format: "%.3f", duration), "-i", input,
                "-f", "lavfi", "-i", "anullsrc=channel_layout=stereo:sample_rate=44100",
                "-map", "0:v:0", "-map", "1:a:0", "-vf", vf,
                "-c:v", "libx264", "-profile:v", "high", "-pix_fmt", "yuv420p", "-r", "30",
                "-c:a", "aac", "-b:a", "128k", "-t", String(format: "%.3f", duration), "-movflags", "+faststart", output]
    }
}
