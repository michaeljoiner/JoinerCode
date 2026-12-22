import JoinerProtocol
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

/// The grants joinerd needs. Plain reads never prompt; the `request` calls ask macOS, which adds a row
/// for joinerd to the matching Privacy & Security list and shows its own prompt.
///
/// joinerd runs in its own helper app (`Contents/Helpers/JoinerCode Agents.app`, shown as "JoinerCode Agents"), so
/// each list has one row for it that keeps working across rebuilds. Older builds ran joinerd as a bare
/// binary: macOS filed Accessibility under its path, and Screen Recording under JoinerCode, each tied to
/// one exact build. Such rows stay "on" in System Settings but no longer count (Settings > Agent
/// capabilities > Repair clears them).
public enum CUPermissions {
    public static let rowName = "JoinerCode Agents"

    public static var accessibility: Bool { AXIsProcessTrusted() }
    public static var screenRecording: Bool { CGPreflightScreenCaptureAccess() }
    /// Posting input events. macOS derives it from Accessibility; false with Accessibility on means the
    /// grant hasn't reached this process yet.
    public static var postEvents: Bool { CGPreflightPostEventAccess() }

    /// Like `accessibility`, but the first miss of this joinerd run asks macOS, so a row for the joinerd
    /// that is running now shows up in the list. Later misses only report, so agents can't make macOS
    /// prompt over and over.
    public static var accessibilityAsking: Bool {
        if AXIsProcessTrusted() { return true }
        guard asked.withLock({ first in defer { first = true }; return !first }) else { return false }
        return requestAccessibility()
    }
    private static let asked = Mutex(false)

    /// Asks macOS for Accessibility now (Settings' button and Repair: the owner asked, so every time).
    @discardableResult
    public static func requestAccessibility() -> Bool {
        AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    /// Asks macOS for Screen Recording now. A grant given in System Settings applies once joinerd
    /// restarts; until then this and `screenRecording` stay false.
    @discardableResult
    public static func requestScreenRecording() -> Bool { CGRequestScreenCaptureAccess() }

    /// The one-line state Settings shows (`cu_status`).
    /// With Full Disk Access it also names old path rows left by earlier builds (`CULeftoverGrants`).
    public static var summary: String {
        let base = "\(DaemonAccess.Panes.controlShort) \(accessibility ? "on" : "off"), \(DaemonAccess.Panes.screenShort) \(screenRecording ? "on" : "off")"
        return CULeftoverGrants.note(CULeftoverGrants.find()).map { base + ". " + $0 } ?? base
    }

    static var howTo: String {
        "In System Settings > Privacy & Security, turn on \(rowName) under \(DaemonAccess.Panes.control) (to act) and under \(DaemonAccess.Panes.screen) (for screenshots). A row that looks on but doesn't work belongs to an older build: JoinerCode Settings > Harnesses > Agent capabilities > Computer use > Repair clears those and asks macOS again. \(DaemonAccess.Panes.controlShort) applies right away; \(DaemonAccess.Panes.screenShort) after the background service restarts."
    }

    public static var missingAccessibility: String {
        "Computer use needs \(DaemonAccess.Panes.control) permission for \(rowName) (joinerd), and it is off. Ask the owner to fix it; don't retry until they say it's done. " + howTo
    }

    public static var missingScreenRecording: String {
        "Screenshots need \(DaemonAccess.Panes.screen) permission for \(rowName) (joinerd), and it is off. cu_snapshot still works without it. " + howTo
    }
}
