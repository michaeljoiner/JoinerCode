import AppKit
import ImageIO
import JoinerProtocol
import JoinerCore

/// A decoded picture handed from a background decode to the main actor.
private struct DecodedImage: @unchecked Sendable {
    let image: CGImage
}

/// Thumbnails, viewer pictures and files for the Images panel. Pictures are decoded off the main actor
/// with ImageIO, downsampled to the grid's size or the viewer's, and kept in caches that count decoded
/// bytes and empty under memory pressure. A transcript picture (a screenshot a tool returned) is
/// fetched from the daemon once and written to a temporary file, so the viewer, dragging, copying and
/// "Send to agent" all work from a file like the rest.
@MainActor
final class AgentImageCache {
    static let shared = AgentImageCache()

    /// Longest side of a grid thumbnail, in pixels (tiles are at most about 200 points wide).
    nonisolated static let thumbPixels = 480
    /// Longest side of a picture in the viewer, in pixels: sharp on a large Retina window, and a
    /// screenshot smaller than this keeps its own size.
    nonisolated static let displayPixels = 3072

    private let thumbs = NSCache<NSString, NSImage>()
    /// The viewer's pictures: the one on screen and its neighbors, a few at a time.
    private let displays = NSCache<NSString, NSImage>()
    private var decodeLoads: [String: Task<DecodedImage?, Never>] = [:]
    private var fileLoads: [String: Task<URL?, Never>] = [:]
    private var files: [String: URL] = [:]
    private var pressure: DispatchSourceMemoryPressure?

    /// Where transcript pictures are written: the app's temporary folder, cleared by macOS.
    let folder: URL

    init(folder: URL = FileManager.default.temporaryDirectory.appendingPathComponent("JoinerCode-Images", isDirectory: true)) {
        self.folder = folder
        thumbs.totalCostLimit = 48 << 20
        displays.totalCostLimit = 128 << 20
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        let caches = [thumbs, displays]
        source.setEventHandler { caches.forEach { $0.removeAllObjects() } }
        source.resume()
        pressure = source
    }

    static func key(_ image: AgentImage, session: SessionID) -> String { session + "|" + image.id }

    func cachedThumbnail(_ image: AgentImage, session: SessionID) -> NSImage? {
        thumbs.object(forKey: Self.key(image, session: session) as NSString)
    }

    /// Puts a thumbnail in as if it had loaded (snapshots, which have no daemon).
    func seed(_ image: AgentImage, session: SessionID, thumbnail: NSImage) {
        thumbs.setObject(thumbnail, forKey: Self.key(image, session: session) as NSString)
    }

    func cachedDisplay(_ image: AgentImage, session: SessionID) -> NSImage? {
        displays.object(forKey: Self.key(image, session: session) as NSString)
    }

    /// The grid's thumbnail, decoded once off the main actor.
    func thumbnail(_ image: AgentImage, session: SessionID, store: ClientStore?) async -> NSImage? {
        await decoded(image, session: session, store: store, maxPixels: Self.thumbPixels, into: thumbs)
    }

    /// The viewer's picture, decoded once off the main actor at up to `displayPixels`.
    func display(_ image: AgentImage, session: SessionID, store: ClientStore?) async -> NSImage? {
        await decoded(image, session: session, store: store, maxPixels: Self.displayPixels, into: displays)
    }

    /// The picture from `cache`, or decoded from its file at `maxPixels` and put there. Concurrent
    /// asks for the same picture and size share one decode.
    private func decoded(_ image: AgentImage, session: SessionID, store: ClientStore?, maxPixels: Int,
                         into cache: NSCache<NSString, NSImage>) async -> NSImage? {
        let key = Self.key(image, session: session)
        if let hit = cache.object(forKey: key as NSString) { return hit }
        let loadKey = key + "|\(maxPixels)"
        let task: Task<DecodedImage?, Never>
        if let running = decodeLoads[loadKey] {
            task = running
        } else {
            guard let url = await file(image, session: session, store: store) else { return nil }
            if let running = decodeLoads[loadKey] {
                task = running
            } else {
                task = Task.detached(priority: .utility) { Self.decode(url, maxPixels: maxPixels) }
                decodeLoads[loadKey] = task
            }
        }
        let decoded = await task.value
        decodeLoads[loadKey] = nil
        guard let decoded else { return nil }
        if let hit = cache.object(forKey: key as NSString) { return hit }
        let cg = decoded.image
        let ns = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        cache.setObject(ns, forKey: key as NSString, cost: cg.bytesPerRow * cg.height)
        return ns
    }

    /// The picture as a file: its own path, or the transcript copy written to `folder` once.
    func file(_ image: AgentImage, session: SessionID, store: ClientStore?) async -> URL? {
        if let p = image.path, FileManager.default.fileExists(atPath: p) { return URL(fileURLWithPath: p) }
        let transcript: ReadableImage?
        switch image.content {
        case .transcript(let i): transcript = i
        case .file: transcript = image.copy
        }
        guard let transcript, let store else { return nil }
        let key = Self.key(image, session: session)
        if let url = files[key] { return url }
        let task: Task<URL?, Never>
        if let running = fileLoads[key] {
            task = running
        } else {
            let target = folder.appendingPathComponent(Self.safeName(session), isDirectory: true)
                .appendingPathComponent(Self.safeName(transcript.id) + "." + Self.fileExtension(transcript.mediaType))
            task = Task {
                guard let data = try? await store.request(.readableImage(sessionID: session, subagentID: nil, imageID: transcript.id),
                                                          as: ReadableImageData.self, timeout: .seconds(20)) else { return nil }
                return await Task.detached(priority: .utility) { Self.write(base64: data.data, to: target) }.value
            }
            fileLoads[key] = task
        }
        let url = await task.value
        fileLoads[key] = nil
        if let url { files[key] = url }
        return url
    }

    // MARK: Off the main actor

    private nonisolated static func decode(_ url: URL, maxPixels: Int) -> DecodedImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary).map(DecodedImage.init)
    }

    nonisolated static func write(base64: String, to url: URL) -> URL? {
        guard let bytes = Data(base64Encoded: base64, options: .ignoreUnknownCharacters), !bytes.isEmpty else { return nil }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    nonisolated static func safeName(_ s: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        let cleaned = String(s.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" })
        return cleaned.isEmpty ? "image" : String(cleaned.prefix(120))
    }

    nonisolated static func fileExtension(_ mediaType: String) -> String {
        switch mediaType.lowercased() {
        case "image/jpeg", "image/jpg": "jpg"
        case "image/gif": "gif"
        case "image/webp": "webp"
        case "image/heic": "heic"
        case "image/tiff": "tiff"
        default: "png"
        }
    }
}
