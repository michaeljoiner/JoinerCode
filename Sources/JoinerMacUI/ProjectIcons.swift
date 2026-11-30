import AppKit
import ImageIO
import Observation

/// The app icon a project already has, used as its sidebar tile: an Xcode `AppIcon.appiconset`,
/// Android launcher icon, Expo/Tauri/Next icon or a web touch icon. Found once per root path, off
/// the main thread, with a shallow search that skips build output and dependencies.
@MainActor
@Observable
final class ProjectIcons {
    static let shared = ProjectIcons()

    private var images: [String: NSImage] = [:]
    @ObservationIgnored private var looked: Set<String> = []

    func image(for root: String) -> NSImage? {
        if !looked.contains(root) {
            looked.insert(root)
            Task.detached(priority: .utility) {
                guard let url = ProjectIconFinder.find(root: root),
                      let png = ProjectIconFinder.thumbnail(url, side: 96) else { return }
                await MainActor.run { ProjectIcons.shared.images[root] = NSImage(data: png) }
            }
        }
        return images[root]
    }
}

enum ProjectIconFinder {
    private static let skip: Set<String> = ["node_modules", ".git", "build", "Build", "DerivedData", "Pods", ".build",
                                            "dist", ".next", "out", "target", ".gradle", "Carthage", "vendor", ".vendor",
                                            "Vendor", "intermediates", "generated", ".expo", "coverage", "tmp"]
    private static let maxDepth = 5
    private static let maxEntries = 6000

    static func find(root: String) -> URL? {
        let base = URL(fileURLWithPath: root)
        var best: (score: Int, url: URL)?
        func offer(_ url: URL, _ score: Int) {
            if score > (best?.score ?? .min) { best = (score, url) }
        }

        // Fixed spots first (cheap).
        let fixed: [(String, Int)] = [
            ("src-tauri/icons/icon.png", 70), ("src-tauri/icons/128x128@2x.png", 69),
            ("assets/icon.png", 60), ("assets/images/icon.png", 60), ("app/icon.png", 55), ("src/app/icon.png", 55),
            ("public/apple-touch-icon.png", 50), ("static/apple-touch-icon.png", 50), ("public/icon.png", 48),
            ("public/logo512.png", 45), ("public/favicon.png", 30), ("icon.png", 40),
        ]
        for (rel, score) in fixed where FileManager.default.fileExists(atPath: base.appending(path: rel).path) {
            offer(base.appending(path: rel), score)
        }

        // Then a bounded walk for Xcode and Android icons, which win over the fixed spots.
        var queue: [(URL, Int)] = [(base, 0)]
        var seen = 0
        while !queue.isEmpty, seen < maxEntries {
            let (dir, depth) = queue.removeFirst()
            guard let items = try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else { continue }
            for item in items {
                seen += 1
                let name = item.lastPathComponent
                guard (try? item.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { continue }
                if name == "AppIcon.appiconset" || (name.hasSuffix(".appiconset") && name.lowercased().contains("appicon")) {
                    // Prefer the main app's icon over widgets, tests and samples.
                    let path = item.path.lowercased()
                    let penalty = ["test", "sample", "example", "widget", "watch", "extension", "preview"].contains { path.contains($0) } ? 20 : 0
                    if let png = largestImage(in: item) { offer(png, 100 - penalty - depth) }
                } else if name.hasPrefix("mipmap-") && name.contains("xxxhdpi") {
                    for file in ["ic_launcher.png", "ic_launcher.webp", "ic_launcher_round.png"] {
                        let u = item.appending(path: file)
                        if FileManager.default.fileExists(atPath: u.path) { offer(u, 90 - depth); break }
                    }
                } else if depth < maxDepth, !skip.contains(name), !name.hasSuffix(".xcodeproj"), !name.hasSuffix(".app") {
                    queue.append((item, depth + 1))
                }
            }
        }
        return best?.url
    }

    /// The biggest PNG in an icon set (by pixel width, falling back to file size).
    private static func largestImage(in set: URL) -> URL? {
        guard let files = try? FileManager.default.contentsOfDirectory(at: set, includingPropertiesForKeys: [.fileSizeKey]) else { return nil }
        return files.filter { $0.pathExtension.lowercased() == "png" }
            .max { size($0) < size($1) }
    }

    private static func size(_ url: URL) -> Int {
        if let rep = NSImageRep(contentsOf: url) { return rep.pixelsWide }
        return (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
    }

    /// A small PNG copy, so a 1024 px source doesn't sit in memory per project.
    static func thumbnail(_ url: URL, side: Int) -> Data? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceThumbnailMaxPixelSize: side,
                  kCGImageSourceCreateThumbnailWithTransform: true,
              ] as CFDictionary) else { return nil }
        return NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])
    }
}
