import Foundation
import AudioToolbox

/// Notification sounds the owner can pick: iOS's own alert tones, read from the system sound
/// folder on the device, plus Default and None. The chosen tone is copied into the App Group's
/// Library/Sounds under a fixed name per kind, where the notification service extension (and iOS)
/// can play it. Choices live in the App Group defaults so the extension can read them.
enum NotificationSounds {
    enum Kind: String, CaseIterable, Identifiable {
        /// Permissions and questions.
        case needsYou
        /// Done and errors.
        case finished
        var id: String { rawValue }
        var title: String { self == .needsYou ? "Needs you" : "Finished" }
        /// File name inside Library/Sounds of the App Group container.
        var fileName: String { self == .needsYou ? "jc-needs-you.caf" : "jc-finished.caf" }
        var defaultsKey: String { "sound." + rawValue }
    }

    struct Tone: Identifiable, Hashable {
        /// "default", "none", or a path under the system sound folder.
        let id: String
        let name: String
        var url: URL? { id.hasPrefix("/") ? URL(fileURLWithPath: id) : nil }
    }

    static let appGroup = GlanceStore.appGroup
    static var defaults: UserDefaults { UserDefaults(suiteName: appGroup) ?? .standard }
    static let systemFolder = URL(fileURLWithPath: "/System/Library/Audio/UISounds")

    static let defaultTone = Tone(id: "default", name: "Default")
    static let noTone = Tone(id: "none", name: "None")

    /// Names for the classic tones whose file names don't say what they are.
    private static let knownNames: [String: String] = [
        "sms-received1": "Tri-tone", "sms-received2": "Chime", "sms-received3": "Glass", "sms-received4": "Horn",
        "sms-received5": "Bell", "sms-received6": "Electronic", "new-mail": "New Mail", "mail-sent": "Mail Sent",
        "Tink": "Tink", "Tock": "Tock", "payment_success": "Payment",
    ]

    /// Alert tones found on this device, sorted by name. Empty if iOS doesn't let us read the folder.
    static func systemTones() -> [Tone] {
        let fm = FileManager.default
        guard let walker = fm.enumerator(at: systemFolder, includingPropertiesForKeys: [.isRegularFileKey]) else { return [] }
        var tones: [Tone] = []
        var seen = Set<String>()
        for case let url as URL in walker {
            guard ["caf", "m4r", "aiff", "wav"].contains(url.pathExtension.lowercased()) else { continue }
            let path = url.path
            // Skip keyboard clicks, lock sounds and other short UI ticks.
            if path.contains("/keyboard") || path.contains("lock") || path.contains("photoShutter")
                || path.contains("key_press") || path.contains("Swish") || path.contains("begin_record") || path.contains("end_record") {
                continue
            }
            let name = displayName(url)
            guard seen.insert(name).inserted else { continue }
            tones.append(Tone(id: path, name: name))
        }
        return tones.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func displayName(_ url: URL) -> String {
        let base = url.deletingPathExtension().lastPathComponent
        if let known = knownNames[base] { return known }
        return base.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ")
            .split(separator: " ").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }

    static func current(_ kind: Kind) -> Tone {
        let id = defaults.string(forKey: kind.defaultsKey) ?? "default"
        switch id {
        case "default": return defaultTone
        case "none": return noTone
        default: return Tone(id: id, name: displayName(URL(fileURLWithPath: id)))
        }
    }

    /// Saves the choice and copies the tone where notifications can play it.
    static func choose(_ tone: Tone, for kind: Kind) throws {
        let target = soundsFolder().appending(path: kind.fileName)
        try? FileManager.default.removeItem(at: target)
        if let source = tone.url {
            try FileManager.default.createDirectory(at: soundsFolder(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: source, to: target)
        }
        defaults.set(tone.id, forKey: kind.defaultsKey)
    }

    static func soundsFolder() -> URL {
        let base = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)
            ?? FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0].deletingLastPathComponent()
        return base.appending(path: "Library/Sounds")
    }

    /// Plays a tone once for preview.
    static func preview(_ tone: Tone) {
        if tone.id == "default" { AudioServicesPlayAlertSound(1007); return }
        guard let url = tone.url else { return }
        var id: SystemSoundID = 0
        guard AudioServicesCreateSystemSoundID(url as CFURL, &id) == noErr else { return }
        AudioServicesPlayAlertSoundWithCompletion(id) { AudioServicesDisposeSystemSoundID(id) }
    }
}
