import ApplicationServices
import CoreGraphics
import Foundation
import ImageIO
import ScreenCaptureKit
import Synchronization
import UniformTypeIdentifiers

/// One top-level window as CGWindowList reports it.
public struct CUWindow: Sendable, Hashable {
    public var id: CGWindowID
    public var pid: pid_t
    public var title: String?
    /// Global frame in points, top-left origin.
    public var frame: CGRect
    public var onScreen: Bool
}

/// Windows and screenshots of a single window, without bringing anything forward.
enum CUCapture {
    /// The app's normal windows (layer 0), including those on other Spaces and behind others. Titles need
    /// Screen Recording; without it they are nil.
    static func windows(pid: pid_t) -> [CUWindow] {
        guard let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [] }
        return list.compactMap { info in
            guard (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
                  (info[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let id = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let b = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: b), rect.width > 40, rect.height > 40 else { return nil }
            let title = (info[kCGWindowName as String] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let on = (info[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? false
            return CUWindow(id: id, pid: pid, title: title, frame: rect, onScreen: on)
        }
    }

    /// The CGWindow behind an AX window: same frame (rounded), else the same title.
    static func match(axFrame: CGRect?, axTitle: String?, in windows: [CUWindow]) -> CUWindow? {
        if let f = axFrame?.integral, let w = windows.first(where: { $0.frame.integral == f }) { return w }
        if let t = axTitle, let w = windows.first(where: { $0.title == t }) { return w }
        return nil
    }

    /// A JPEG of one window at the map's size. Works for windows behind others and, where macOS allows, on
    /// another Space (`desktopIndependentWindow` captures the window's own contents, not the screen).
    static func capture(windowID: CGWindowID, map: CUImageMap) async throws -> Data {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let w = content.windows.first(where: { $0.windowID == windowID }) else {
            throw CUError("The window is gone or can't be captured (minimized windows can't be). List windows again with cu_apps.")
        }
        let filter = SCContentFilter(desktopIndependentWindow: w)
        let cfg = SCStreamConfiguration()
        cfg.width = map.imageWidth
        cfg.height = map.imageHeight
        cfg.showsCursor = false
        cfg.ignoreShadowsSingleWindow = true
        cfg.scalesToFit = true
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
        guard let jpeg = jpeg(image, quality: 0.8) else { throw CUError("Could not encode the screenshot.") }
        return jpeg
    }

    static func jpeg(_ image: CGImage, quality: Double) -> Data? {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? out as Data : nil
    }
}

/// The grants joinerd needs, read without prompting.
public enum CUPermissions {
    public static var accessibility: Bool { AXIsProcessTrusted() }

    /// Like `accessibility`, but the first miss of this joinerd run asks macOS, which adds this exact
    /// joinerd to Privacy & Security > Accessibility and shows its own prompt. Without asking, joinerd
    /// never appears there by itself, and a row added by hand for an older build doesn't count for this one.
    public static var accessibilityAsking: Bool {
        if AXIsProcessTrusted() { return true }
        guard asked.withLock({ first in defer { first = true }; return !first }) else { return false }
        return AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }
    private static let asked = Mutex(false)
    public static var screenRecording: Bool { CGPreflightScreenCaptureAccess() }

    static let howTo = "joinerd has asked macOS, so a joinerd row is now in System Settings > Privacy & Security > Accessibility. Ask the owner to turn that row on (and remove any older joinerd rows, which belong to earlier builds). It applies right away, no restart needed. Screen Recording may need joinerd restarted. JoinerCode Settings > Harnesses > Agent capabilities > Computer use (JoinerCode) opens both lists."

    public static var missingAccessibility: String {
        "Computer use needs Accessibility permission for joinerd, and it is off. " + howTo
    }

    public static var missingScreenRecording: String {
        "Screenshots need Screen Recording permission for joinerd, and it is off. cu_snapshot still works without it. " + howTo
    }
}
