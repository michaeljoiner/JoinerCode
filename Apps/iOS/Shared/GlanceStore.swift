import Foundation
import JoinerProtocol
#if canImport(WidgetKit)
import WidgetKit
#endif

/// The widgets' data: one small JSON file in the App Group. The app writes it when something a widget
/// shows changes; the notification extension patches it when a push arrives while the app isn't
/// running. Widgets only read it, and only reload when asked (no timelines on a clock).
enum GlanceStore {
    /// The App Group shared by the app and its extensions. Each target's Info.plist carries it as
    /// JCAppGroup, set from JC_BUNDLE_PREFIX in Config/Signing.xcconfig.
    static let appGroup = Bundle.main.object(forInfoDictionaryKey: "JCAppGroup") as? String ?? "group.com.example.joinercode"

    static var url: URL {
        let base = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appending(path: "glance.json")
    }

    static func load() -> GlanceSnapshot {
        guard let data = try? Data(contentsOf: url), let s = try? JSONDecoder().decode(GlanceSnapshot.self, from: data) else { return .unpaired }
        return s
    }

    static func save(_ snapshot: GlanceSnapshot) {
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        // Agent titles and lines stay on this phone. The atomic write replaced the file, so set it again.
        var file = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? file.setResourceValues(values)
    }

    /// Reads, changes and writes the snapshot, then asks the widgets to reload. Only for a paired phone.
    static func patch(_ change: (inout GlanceSnapshot) -> Void) {
        var s = load()
        guard s.paired else { return }
        change(&s)
        save(s)
        reloadWidgets()
    }

    static func clear() {
        try? FileManager.default.removeItem(at: url)
        reloadWidgets()
    }

    static func reloadWidgets() {
        #if canImport(WidgetKit)
        WidgetCenter.shared.reloadAllTimelines()
        #endif
    }
}
