import AppKit
import ImageIO
import JoinerProtocol
import JoinerCore

/// Decoded thumbnails for the Reader (fixes audit R8). Bytes arrive as base64 over the wire; the
/// decode runs off the main actor with `CGImageSourceCreateThumbnailAtIndex` at display size, the cost
/// of an entry is its decoded `width * height * 4`, and the whole cache stays under
/// `ReaderCacheBudget.images`. A failed fetch is remembered briefly so a remounted row doesn't ask again.
@MainActor
final class ReaderImageCache {
    static let shared = ReaderImageCache()

    /// Longest side decoded, in pixels: 480 pt at 2x.
    nonisolated static let maxPixel = 960
    private static let retryAfter: TimeInterval = 30

    private let cache = NSCache<NSString, NSImage>()
    private var inflight: [String: Task<NSImage?, Never>] = [:]
    private var failed: [String: Date] = [:]

    init(budget: Int = ReaderCacheBudget.images) {
        cache.totalCostLimit = budget
        cache.countLimit = 400
    }

    func cached(_ key: String) -> NSImage? { cache.object(forKey: key as NSString) }

    /// The image for `key`, fetching with `fetch` (base64 bytes) when it isn't held.
    func image(key: String, fetch: @escaping @MainActor () async -> String?) async -> NSImage? {
        if let hit = cache.object(forKey: key as NSString) { return hit }
        if let t = failed[key], Date().timeIntervalSince(t) < Self.retryAfter { return nil }
        if let running = inflight[key] { return await running.value }
        let task = Task { @MainActor [weak self] () -> NSImage? in
            guard let base64 = await fetch() else { self?.failed[key] = Date(); return nil }
            let decoded = await Task.detached(priority: .userInitiated) { Self.decode(base64: base64) }.value
            guard let self else { return nil }
            guard let decoded else { failed[key] = Date(); return nil }
            insert(decoded, key: key)
            return decoded
        }
        inflight[key] = task
        let result = await task.value
        inflight[key] = nil
        return result
    }

    /// Adds a decoded image (also used by tests).
    func insert(_ image: NSImage, key: String) {
        let cost = Self.cost(of: image)
        cache.setObject(image, forKey: key as NSString, cost: cost)
    }

    /// Loads and caches a thumbnail of a local image file off-main, inside the shared image budget.
    func localImage(path: String) async -> NSImage? {
        let key = "file:" + path
        if let hit = cache.object(forKey: key as NSString) { return hit }
        if let t = failed[key], Date().timeIntervalSince(t) < Self.retryAfter { return nil }
        if let running = inflight[key] { return await running.value }
        let task = Task { @MainActor [weak self] () -> NSImage? in
            let decoded = await Task.detached(priority: .userInitiated) {
                Self.thumbnail(filePath: path, maxPixel: Self.maxPixel)
            }.value
            guard let self else { return nil }
            guard let decoded else { failed[key] = Date(); return nil }
            insert(decoded, key: key)
            return decoded
        }
        inflight[key] = task
        let result = await task.value
        inflight[key] = nil
        return result
    }

    /// Resolves a Markdown image source (`file://`, `~/`, absolute, or relative to `baseDirectory`)
    /// to an existing local image file path. Returns nil for remote URLs or missing files.
    nonisolated static func resolveLocalPath(_ source: String, baseDirectory: String?) -> String? {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let candidate: String
        if trimmed.lowercased().hasPrefix("file://"), let url = URL(string: trimmed), url.isFileURL {
            candidate = url.path
        } else if trimmed.contains("://") {
            return nil
        } else if trimmed.hasPrefix("~/") {
            candidate = (trimmed as NSString).expandingTildeInPath
        } else if trimmed.hasPrefix("/") {
            candidate = trimmed
        } else if let baseDirectory, !baseDirectory.isEmpty {
            candidate = URL(fileURLWithPath: baseDirectory).appending(path: trimmed).standardizedFileURL.path
        } else {
            return nil
        }
        guard ReadableAttachments.isImage(candidate), FileManager.default.fileExists(atPath: candidate) else { return nil }
        return candidate
    }

    /// Decoded size in bytes: pixel width x height x 4.
    nonisolated static func cost(of image: NSImage) -> Int {
        guard let rep = image.representations.first else { return 4 }
        let w = rep.pixelsWide > 0 ? rep.pixelsWide : Int(image.size.width)
        let h = rep.pixelsHigh > 0 ? rep.pixelsHigh : Int(image.size.height)
        return max(4, w * h * 4)
    }

    nonisolated static func decode(base64: String, maxPixel: Int = 960) -> NSImage? {
        guard let data = Data(base64Encoded: base64, options: .ignoreUnknownCharacters) else { return nil }
        return thumbnail(data: data, maxPixel: maxPixel)
    }

    nonisolated static func thumbnail(filePath: String, maxPixel: Int) -> NSImage? {
        let url = URL(fileURLWithPath: filePath) as CFURL
        guard let source = CGImageSourceCreateWithURL(url, nil) else { return nil }
        return thumbnail(source: source, maxPixel: maxPixel)
    }

    nonisolated static func thumbnail(data: Data, maxPixel: Int) -> NSImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return thumbnail(source: source, maxPixel: maxPixel)
    }

    private nonisolated static func thumbnail(source: CGImageSource, maxPixel: Int) -> NSImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        // Points at 2x: the pixels stay what was decoded.
        return NSImage(cgImage: cg, size: NSSize(width: CGFloat(cg.width) / 2, height: CGFloat(cg.height) / 2))
    }
}
