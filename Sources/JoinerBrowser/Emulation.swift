import Foundation

public struct DevicePreset: Sendable, Equatable {
    public var name: String
    public var width: Int
    public var height: Int
    public var scale: Double
    public var mobile: Bool
    public var userAgent: String?

    public static let all: [String: DevicePreset] = {
        let iosUA = "Mozilla/5.0 (iPhone; CPU iPhone OS 26_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Mobile/15E148 Safari/604.1"
        let ipadUA = "Mozilla/5.0 (iPad; CPU OS 26_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Mobile/15E148 Safari/604.1"
        let pixelUA = "Mozilla/5.0 (Linux; Android 16; Pixel 9) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0.0.0 Mobile Safari/537.36"
        return [
            "iphone 17": DevicePreset(name: "iPhone 17", width: 402, height: 874, scale: 3, mobile: true, userAgent: iosUA),
            "pixel 9": DevicePreset(name: "Pixel 9", width: 412, height: 915, scale: 2.625, mobile: true, userAgent: pixelUA),
            "ipad": DevicePreset(name: "iPad", width: 820, height: 1180, scale: 2, mobile: true, userAgent: ipadUA),
            "desktop 1440": DevicePreset(name: "Desktop 1440", width: 1440, height: 900, scale: 1, mobile: false, userAgent: nil),
        ]
    }()

    /// Accepts `iphone`, `iPhone 17`, `pixel`, `ipad`, `desktop`, plus the older viewport names phone, tablet.
    public static func named(_ s: String) -> DevicePreset? {
        let k = s.lowercased().trimmingCharacters(in: .whitespaces)
        if let p = all[k] { return p }
        switch k {
        case "iphone", "phone": return all["iphone 17"]
        case "pixel", "android": return all["pixel 9"]
        case "tablet": return all["ipad"]
        case "desktop", "desktop 1440x900": return all["desktop 1440"]
        default: return nil
        }
    }
}

public struct NetworkProfile: Sendable, Equatable {
    public var offline: Bool
    public var latency: Double
    public var down: Double   // bytes per second, -1 for unlimited
    public var up: Double

    public static func named(_ s: String) -> NetworkProfile? {
        switch s.lowercased() {
        case "offline": return NetworkProfile(offline: true, latency: 0, down: 0, up: 0)
        case "slow3g", "slow-3g": return NetworkProfile(offline: false, latency: 400, down: 50_000, up: 50_000)
        case "fast3g", "fast-3g", "3g": return NetworkProfile(offline: false, latency: 150, down: 200_000, up: 93_750)
        case "4g": return NetworkProfile(offline: false, latency: 40, down: 1_500_000, up: 750_000)
        case "none", "online", "off": return NetworkProfile(offline: false, latency: 0, down: -1, up: -1)
        default: return nil
        }
    }
}

/// What a context applies to every tab it opens.
public struct EmulationState: Sendable, Equatable {
    public var width: Int?
    public var height: Int?
    public var scale: Double = 1
    public var mobile = false
    public var userAgent: String?
    public var colorScheme: String?
    public var network: NetworkProfile?
    public var label: String?
}
