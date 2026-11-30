import Foundation
import ImageIO
import JoinerAppDev
import JoinerProtocol
import JoinerSystem
import UniformTypeIdentifiers

/// `DeviceGate` backed by the admission controller. One instance per calling session.
struct AdmissionDeviceGate: DeviceGate {
    let admission: AdmissionController
    let sessionID: SessionID?
    let timeout: Duration

    func acquire(platform: JoinerAppDev.DevicePlatform, id: String, name: String) async -> Bool {
        let p: JoinerProtocol.DevicePlatform = platform == .ios ? .ios : .android
        return await admission.acquireDevice(platform: p, id: id, name: name, sessionID: sessionID, timeout: timeout) != nil
    }

    func release(id: String) async {
        await admission.releaseDevice(id: id)
    }
}

enum ImageTools {
    struct Scaled {
        var data: Data
        var from: (w: Int, h: Int)
        var to: (w: Int, h: Int)
    }

    static func pixelSize(_ data: Data) -> (w: Int, h: Int)? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return (w, h)
    }

    /// Returns nil when the image already fits or cannot be decoded. With `jpegQuality` the result is
    /// a JPEG (a screenshot is a fifth of the PNG's size and reads the same to a model).
    static func downscalePNG(_ data: Data, maxLongSide: Int, jpegQuality: Double? = nil) -> Scaled? {
        guard let size = pixelSize(data), max(size.w, size.h) > maxLongSide,
              let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxLongSide,
        ]
        guard let thumb = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        let out = NSMutableData()
        let type = jpegQuality == nil ? UTType.png : UTType.jpeg
        guard let dest = CGImageDestinationCreateWithData(out as CFMutableData, type.identifier as CFString, 1, nil) else { return nil }
        let props: [CFString: Any] = jpegQuality.map { [kCGImageDestinationLossyCompressionQuality: $0] } ?? [:]
        CGImageDestinationAddImage(dest, thumb, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return Scaled(data: out as Data, from: size, to: (thumb.width, thumb.height))
    }
}
