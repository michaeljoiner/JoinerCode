import Foundation

public struct PixelSize: Sendable, Equatable, Hashable, Codable {
    public var width: Int, height: Int
    public init(_ w: Int, _ h: Int) { width = w; height = h }
    public var landscape: PixelSize { PixelSize(max(width, height), min(width, height)) }
    public var portrait: PixelSize { PixelSize(min(width, height), max(width, height)) }
    public var label: String { "\(width)x\(height)" }
}

/// One App Store screenshot class. Sizes are portrait; landscape swaps them.
/// Checked against developer.apple.com/help/app-store-connect/reference/screenshot-specifications on 2026-10-18.
public struct ScreenshotClass: Sendable, Equatable, Hashable, Codable, Identifiable {
    public enum Family: String, Sendable, Codable { case iphone, ipad }
    public var id: String
    public var label: String
    public var family: Family
    public var accepted: [PixelSize]
    /// The size a simulator of the preferred device type produces natively.
    public var preferred: PixelSize
    public var required: Bool
    public var note: String
    /// Candidate simulator device type names, best first.
    public var simulatorCandidates: [String]
    /// App Store Connect `screenshotDisplayType`. Checked against Apple's ScreenshotDisplayType enum on 2026-10-29:
    /// 6.9" iPhones still upload to APP_IPHONE_67 and 6.3" to APP_IPHONE_61; there is no separate type for a foldable iPhone yet.
    public var ascDisplayType: String
}

public enum ScreenshotSpec {
    public static let maxPerSet = 10

    /// Every `screenshotDisplayType` App Store Connect accepted on 2026-10-29 (App Store Connect API docs).
    public static let ascDisplayTypes: Set<String> = [
        "APP_IPHONE_67", "APP_IPHONE_65", "APP_IPHONE_61", "APP_IPHONE_58", "APP_IPHONE_55", "APP_IPHONE_47", "APP_IPHONE_40", "APP_IPHONE_35",
        "APP_IPAD_PRO_3GEN_129", "APP_IPAD_PRO_3GEN_11", "APP_IPAD_PRO_129", "APP_IPAD_105", "APP_IPAD_97",
        "APP_WATCH_ULTRA", "APP_WATCH_SERIES_10", "APP_WATCH_SERIES_7", "APP_WATCH_SERIES_4", "APP_WATCH_SERIES_3",
        "APP_DESKTOP", "APP_APPLE_TV", "APP_APPLE_VISION_PRO",
        "IMESSAGE_APP_IPHONE_67", "IMESSAGE_APP_IPHONE_65", "IMESSAGE_APP_IPHONE_61", "IMESSAGE_APP_IPHONE_58", "IMESSAGE_APP_IPHONE_55",
        "IMESSAGE_APP_IPHONE_47", "IMESSAGE_APP_IPHONE_40", "IMESSAGE_APP_IPAD_PRO_3GEN_129", "IMESSAGE_APP_IPAD_PRO_3GEN_11",
        "IMESSAGE_APP_IPAD_PRO_129", "IMESSAGE_APP_IPAD_105", "IMESSAGE_APP_IPAD_97",
    ]

    public static let iPhone69 = ScreenshotClass(
        id: "iphone-6.9", label: "iPhone 6.9\" (Dynamic Island, large)", family: .iphone,
        accepted: [PixelSize(1320, 2868), PixelSize(1290, 2796), PixelSize(1260, 2736)], preferred: PixelSize(1320, 2868),
        required: false, note: "Optional; falls back to Face ID (large) sizes. Best fidelity on current flagship.",
        simulatorCandidates: ["iPhone 18 Pro Max", "iPhone 17 Pro Max", "iPhone 16 Pro Max", "iPhone Air"], ascDisplayType: "APP_IPHONE_67")
    public static let iPhone63 = ScreenshotClass(
        id: "iphone-6.3", label: "iPhone 6.3\" (Dynamic Island, medium)", family: .iphone,
        accepted: [PixelSize(1206, 2622), PixelSize(1179, 2556)], preferred: PixelSize(1206, 2622),
        required: true, note: "Required iPhone class on Apple's current spec page (1179x2556 or 1206x2622).",
        simulatorCandidates: ["iPhone 18 Pro", "iPhone 17 Pro", "iPhone 17", "iPhone 16 Pro", "iPhone 16"], ascDisplayType: "APP_IPHONE_61")
    public static let iPhone65 = ScreenshotClass(
        id: "iphone-6.5", label: "iPhone 6.5\" (Face ID, large)", family: .iphone,
        accepted: [PixelSize(1284, 2778), PixelSize(1242, 2688)], preferred: PixelSize(1242, 2688),
        required: false, note: "Fallback when no Dynamic Island (large) set is supplied.",
        simulatorCandidates: ["iPhone 11 Pro Max", "iPhone Xs Max"], ascDisplayType: "APP_IPHONE_65")
    public static let iPad13 = ScreenshotClass(
        id: "ipad-13", label: "iPad 13\"", family: .ipad,
        accepted: [PixelSize(2064, 2752), PixelSize(2048, 2732)], preferred: PixelSize(2064, 2752),
        required: true, note: "Required if the app runs on iPad.",
        simulatorCandidates: ["iPad Pro 13-inch (M5)", "iPad Pro 13-inch (M4)", "iPad Air 13-inch (M4)"], ascDisplayType: "APP_IPAD_PRO_3GEN_129")
    public static let iPad11 = ScreenshotClass(
        id: "ipad-11", label: "iPad 11\"", family: .ipad,
        accepted: [PixelSize(1488, 2266), PixelSize(1668, 2420), PixelSize(1668, 2388), PixelSize(1640, 2360)], preferred: PixelSize(1668, 2420),
        required: false, note: "Optional; falls back to the 13\" set.",
        simulatorCandidates: ["iPad Pro 11-inch (M5)", "iPad Pro 11-inch (M4)", "iPad Air 11-inch (M4)"], ascDisplayType: "APP_IPAD_PRO_3GEN_11")

    public static let all: [ScreenshotClass] = [iPhone69, iPhone63, iPhone65, iPad13, iPad11]
    public static let formats = ["png", "jpg", "jpeg"]
    public static let note = "No alpha channel. 1 to 10 screenshots per set. If the UI is consistent, supplying only the largest required size is enough; App Store Connect scales it."

    /// Native pixel size by exact simulator device type name (portrait).
    public static let simulatorNativeSize: [String: PixelSize] = [
        "iPhone 18 Pro Max": PixelSize(1320, 2868), "iPhone 17 Pro Max": PixelSize(1320, 2868), "iPhone 16 Pro Max": PixelSize(1320, 2868),
        "iPhone 18 Pro": PixelSize(1206, 2622), "iPhone 17 Pro": PixelSize(1206, 2622), "iPhone 17": PixelSize(1206, 2622),
        "iPhone 16 Pro": PixelSize(1206, 2622), "iPhone Air": PixelSize(1260, 2736),
        "iPhone 16": PixelSize(1179, 2556), "iPhone 16 Plus": PixelSize(1290, 2796), "iPhone 15 Pro Max": PixelSize(1290, 2796),
        "iPhone 15 Pro": PixelSize(1179, 2556), "iPhone 15": PixelSize(1179, 2556), "iPhone 15 Plus": PixelSize(1290, 2796),
        "iPhone 11 Pro Max": PixelSize(1242, 2688), "iPhone Xs Max": PixelSize(1242, 2688),
        "iPad Pro 13-inch (M5)": PixelSize(2064, 2752), "iPad Pro 13-inch (M4)": PixelSize(2064, 2752),
        "iPad Air 13-inch (M4)": PixelSize(2048, 2732), "iPad Pro 11-inch (M5)": PixelSize(1668, 2420),
        "iPad Pro 11-inch (M4)": PixelSize(1668, 2420), "iPad Air 11-inch (M4)": PixelSize(1640, 2360),
    ]

    /// Which classes accept an image of this size (either orientation).
    public static func classes(accepting size: PixelSize) -> [ScreenshotClass] {
        all.filter { c in c.accepted.contains { $0 == size.portrait } }
    }

    /// Picks the first candidate simulator type that exists locally.
    public static func resolve(_ cls: ScreenshotClass, in list: SimctlList) -> SimDeviceType? {
        for name in cls.simulatorCandidates { if let t = list.deviceTypes.first(where: { $0.name == name }) { return t } }
        return nil
    }

    /// Dimensions from a PNG header (no ImageIO), plus whether the color type carries alpha.
    public static func pngInfo(_ d: Data) -> (size: PixelSize, hasAlpha: Bool)? {
        let b = [UInt8](d.prefix(26))
        guard b.count >= 26, Array(b[0..<8]) == [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] else { return nil }
        func u32(_ o: Int) -> Int { Int(b[o]) << 24 | Int(b[o + 1]) << 16 | Int(b[o + 2]) << 8 | Int(b[o + 3]) }
        let colorType = b[25]
        return (PixelSize(u32(16), u32(20)), colorType == 4 || colorType == 6)
    }

    public struct Validation: Sendable, Equatable {
        public var matchingClasses: [String]
        public var problems: [String]
        public var ok: Bool { problems.isEmpty && !matchingClasses.isEmpty }
    }

    public static func validate(png: Data) -> Validation {
        guard let info = pngInfo(png) else { return Validation(matchingClasses: [], problems: ["Not a PNG"]) }
        var problems: [String] = []
        let m = classes(accepting: info.size)
        if m.isEmpty { problems.append("\(info.size.label) matches no App Store screenshot size") }
        if info.hasAlpha { problems.append("PNG has an alpha channel; App Store Connect rejects transparency. Flatten it.") }
        return Validation(matchingClasses: m.map(\.id), problems: problems)
    }
}

// MARK: Google Play

public struct PlayAssetRule: Sendable, Equatable {
    public var name: String
    public var minCount: Int, maxCount: Int
    public var minSide: Int, maxSide: Int
    public var maxAspect: Double
    public var formats: [String]
    public var note: String
}

public enum PlayScreenshotSpec {
    public static let phone = PlayAssetRule(name: "Phone", minCount: 2, maxCount: 8, minSide: 320, maxSide: 3840, maxAspect: 2.0,
                                            formats: ["png (24-bit, no alpha)", "jpeg"], note: "16:9 or 9:16 recommended; 1080 px minimum short side to be eligible for promotion.")
    public static let tablet7 = PlayAssetRule(name: "7-inch tablet", minCount: 0, maxCount: 8, minSide: 320, maxSide: 3840, maxAspect: 2.0,
                                              formats: ["png (24-bit, no alpha)", "jpeg"], note: "Optional; needed for tablet featuring.")
    public static let tablet10 = PlayAssetRule(name: "10-inch tablet", minCount: 0, maxCount: 8, minSide: 1080, maxSide: 7680, maxAspect: 2.0,
                                               formats: ["png (24-bit, no alpha)", "jpeg"], note: "Optional; needed for tablet featuring.")
    public static let featureGraphic = PixelSize(1024, 500)
    public static let icon = PixelSize(512, 512)

    public static func validate(_ size: PixelSize, against r: PlayAssetRule) -> [String] {
        var p: [String] = []
        let lo = min(size.width, size.height), hi = max(size.width, size.height)
        if lo < r.minSide { p.append("short side \(lo)px is below \(r.minSide)px") }
        if hi > r.maxSide { p.append("long side \(hi)px is above \(r.maxSide)px") }
        if Double(hi) / Double(max(lo, 1)) > r.maxAspect { p.append("aspect ratio exceeds \(Int(r.maxAspect)):1") }
        return p
    }
}

// MARK: Capture plan

public struct CaptureScreen: Sendable, Equatable, Codable {
    public var name: String
    /// Deep link opened after launch. Takes precedence over launch arguments for navigation.
    public var deepLink: String?
    public var launchArguments: [String]
    public var launchEnvironment: [String: String]
    /// Seconds to let animations settle before the shot.
    public var settle: Double
    public init(name: String, deepLink: String? = nil, launchArguments: [String] = [], launchEnvironment: [String: String] = [:], settle: Double = 1.5) {
        self.name = name; self.deepLink = deepLink; self.launchArguments = launchArguments
        self.launchEnvironment = launchEnvironment; self.settle = settle
    }
}

public enum CaptureStep: Sendable, Equatable, Codable {
    case boot(deviceTypeName: String)
    case statusBarOverride
    case setAppearance(Appearance)
    case setContentSize(ContentSize)
    case launch(bundleID: String, arguments: [String], environment: [String: String])
    case openURL(String)
    case wait(seconds: Double)
    case screenshot(fileName: String)
}

public struct CaptureShot: Sendable, Equatable, Codable, Identifiable {
    public var id: String { fileName }
    public var fileName: String
    public var classID: String
    public var deviceTypeName: String?
    public var expectedSize: PixelSize
    public var screen: String
    public var appearance: Appearance
    public var contentSize: ContentSize
    public var locale: String
    public var steps: [CaptureStep]
}

public struct CapturePlan: Sendable, Equatable, Codable {
    public var shots: [CaptureShot]
    public var warnings: [String]
}

extension ScreenshotSpec {
    /// Expands screens x devices x appearances x locales x sizes into ordered, self-contained shots.
    /// Locale launch args use `-AppleLanguages (xx) -AppleLocale xx_YY`, which the app reads at launch.
    public static func capturePlan(bundleID: String, screens: [CaptureScreen], devices: [ScreenshotClass],
                                   appearances: [Appearance] = [.light], locales: [String] = ["en-US"],
                                   contentSizes: [ContentSize] = [.large], available: SimctlList? = nil) -> CapturePlan {
        var shots: [CaptureShot] = []
        var warnings: [String] = []
        for cls in devices {
            var typeName: String? = cls.simulatorCandidates.first
            if let available {
                if let t = resolve(cls, in: available) { typeName = t.name }
                else { warnings.append("No local simulator for \(cls.label). Create one of: \(cls.simulatorCandidates.joined(separator: ", ")). Skipped."); continue }
            }
            let expected = typeName.flatMap { simulatorNativeSize[$0] } ?? cls.preferred
            if !cls.accepted.contains(expected) { warnings.append("\(typeName ?? cls.id) captures \(expected.label), which \(cls.label) does not accept.") }
            for locale in locales {
                guard SafeInput.isValidLocale(locale) else { warnings.append("Locale '\(locale.prefix(40))' is not a locale code such as en-US. Skipped."); continue }
                for appearance in appearances { for size in contentSizes { for screen in screens {
                let file = [screen.name, cls.id, locale, appearance.rawValue, size == .large ? nil : size.rawValue].compactMap { $0 }.joined(separator: "_") + ".png"
                let args = localeLaunchArguments(locale) + screen.launchArguments
                var steps: [CaptureStep] = [
                    .boot(deviceTypeName: typeName ?? cls.simulatorCandidates.first ?? ""),
                    .statusBarOverride, .setAppearance(appearance), .setContentSize(size),
                    .launch(bundleID: bundleID, arguments: args, environment: screen.launchEnvironment),
                ]
                if let link = screen.deepLink { steps.append(.openURL(link)) }
                steps += [.wait(seconds: screen.settle), .screenshot(fileName: file)]
                shots.append(CaptureShot(fileName: file, classID: cls.id, deviceTypeName: typeName, expectedSize: expected,
                                         screen: screen.name, appearance: appearance, contentSize: size, locale: locale, steps: steps))
            } } }
            }
        }
        return CapturePlan(shots: shots, warnings: warnings)
    }
}
