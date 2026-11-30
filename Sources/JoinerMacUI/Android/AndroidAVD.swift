import Foundation
import CoreGraphics

/// Fold states the emulator console takes (`adb emu posture <n>`), as its own usage text lists them.
enum AndroidPosture: Int, Sendable, CaseIterable, Hashable {
    case closed = 1, halfOpen = 2, open = 3, flipped = 4, tent = 5

    var title: String {
        switch self {
        case .closed: "Closed"
        case .halfOpen: "Half open"
        case .open: "Open"
        case .flipped: "Flipped"
        case .tent: "Tent"
        }
    }

    /// adb arguments after `-s <serial>`.
    var consoleArguments: [String] { ["emu", "posture", String(rawValue)] }
}

/// An Android Virtual Device as its .ini and config.ini describe it.
struct AndroidAVD: Sendable, Equatable, Identifiable {
    var name: String
    var displayName: String
    /// The .avd folder.
    var path: String?
    /// Declares a hinge sensor: a foldable.
    var foldable: Bool
    /// Postures it supports, in the order config.ini lists them.
    var postures: [AndroidPosture]
    /// The posture it boots in, from the default hinge angle.
    var bootPosture: AndroidPosture?
    var screen: CGSize?
    /// The part of the screen (in hw.lcd pixels, origin top left) the emulator shows while folded, and
    /// the postures that fold to it. See `foldRegion(config:)`.
    var foldedRegion: CGRect?
    var foldedPostures: Set<AndroidPosture> = []
    var id: String { name }

    init(name: String, displayName: String? = nil, path: String? = nil, foldable: Bool = false,
         postures: [AndroidPosture] = [], bootPosture: AndroidPosture? = nil, screen: CGSize? = nil) {
        self.name = name; self.displayName = displayName ?? name; self.path = path; self.foldable = foldable
        self.postures = postures; self.bootPosture = bootPosture; self.screen = screen
    }

    /// From the AVD's config.ini keys. Only the three fold states the panel offers are kept from the
    /// posture list (flipped and tent are for laptops and rolls).
    init(name: String, path: String?, config c: [String: String]) {
        let foldable = c["hw.sensor.hinge"].map(AndroidAVDCatalog.isYes) ?? false
        var postures = AndroidAVDCatalog.postureList(c["hw.sensor.posture_list"] ?? "")
            .filter { [.closed, .halfOpen, .open].contains($0) }
        if foldable && postures.isEmpty { postures = [.closed, .halfOpen, .open] }
        var boot: AndroidPosture?
        if foldable, let angle = c["hw.sensor.hinge.defaults"].flatMap({ Double($0.split(separator: ",").first?.trimmingCharacters(in: .whitespaces) ?? "") }) {
            boot = AndroidAVDCatalog.posture(forAngle: angle, definitions: c["hw.sensor.hinge_angles_posture_definitions"] ?? "",
                                             postures: AndroidAVDCatalog.postureList(c["hw.sensor.posture_list"] ?? ""))
        }
        let w = c["hw.lcd.width"].flatMap(Double.init), h = c["hw.lcd.height"].flatMap(Double.init)
        let fold = foldable ? AndroidAVDCatalog.foldRegion(config: c) : nil
        self.init(name: name, displayName: c["avd.ini.displayname"].flatMap { $0.isEmpty ? nil : $0 } ?? name.replacingOccurrences(of: "_", with: " "),
                  path: path, foldable: foldable, postures: foldable ? postures : [], bootPosture: boot,
                  screen: w.flatMap { w in h.map { CGSize(width: w, height: $0) } })
        foldedRegion = fold?.region
        foldedPostures = fold?.postures ?? []
    }
}

/// Reads AVDs from disk the way the SDK tools lay them out: `<avd home>/<name>.ini` points (`path=`) at
/// `<name>.avd/config.ini`.
enum AndroidAVDCatalog {
    static func parseIni(_ text: String) -> [String: String] {
        var out: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            let l = line.trimmingCharacters(in: .whitespaces)
            guard !l.isEmpty, !l.hasPrefix("#"), let eq = l.firstIndex(of: "=") else { continue }
            out[l[..<eq].trimmingCharacters(in: .whitespaces)] = l[l.index(after: eq)...].trimmingCharacters(in: .whitespaces)
        }
        return out
    }

    static func isYes(_ s: String) -> Bool { ["yes", "true", "1"].contains(s.lowercased()) }

    /// "1, 2, 3" to postures, unknown numbers dropped.
    static func postureList(_ s: String) -> [AndroidPosture] {
        s.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)).flatMap(AndroidPosture.init) }
    }

    /// The posture whose angle range ("0-30, 30-150, 150-180", one per posture in `postures` order) holds
    /// `angle`. Without definitions: under 30 degrees closed, over 150 open, else half open.
    static func posture(forAngle angle: Double, definitions: String, postures: [AndroidPosture]) -> AndroidPosture? {
        let ranges = definitions.split(separator: ",").map { r -> (Double, Double)? in
            let ends = r.split(separator: "-").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            return ends.count == 2 ? (ends[0], ends[1]) : nil
        }
        if !ranges.isEmpty, ranges.count == postures.count {
            // Ends are shared between neighbours; the last range that holds the angle wins, so 30 is half open.
            if let i = ranges.indices.last(where: { ranges[$0].map { angle >= $0.0 && angle <= $0.1 } ?? false }) { return postures[i] }
        }
        return angle < 30 ? .closed : angle > 150 ? .open : .halfOpen
    }

    /// The folded sub-region of a foldable, as the emulator reads its config (hardware-properties.ini in
    /// the emulator's lib folder documents the keys):
    /// - `hw.displayRegion.0.1.xOffset|yOffset|width|height`: "a reduced area of hw.lcd that is used when
    ///   a foldable device is in its folded configuration", in lcd pixels from the top left; unset is an
    ///   offset of -1 and a size of 0. (0.2 and 0.3 are further regions for rollables; unused here.)
    /// - `hw.sensor.hinge.fold_to_displayRegion.0.1_at_posture`: the posture that folds to region 0.1
    ///   ("set folded status at a certain posture"), default 1 (closed).
    /// The guest keeps its full display when folded (the 7.6in Foldable AVD stays 1768x2208); the
    /// emulator's own window shows only this region. A headless emulator has no window, so the panel crops.
    static func foldRegion(config c: [String: String]) -> (region: CGRect, postures: Set<AndroidPosture>)? {
        func n(_ k: String) -> Double? { c["hw.displayRegion.0.1.\(k)"].flatMap { Double($0.trimmingCharacters(in: .whitespaces)) } }
        guard let x = n("xOffset"), let y = n("yOffset"), let w = n("width"), let h = n("height"),
              x >= 0, y >= 0, w > 0, h > 0 else { return nil }
        let at = c["hw.sensor.hinge.fold_to_displayRegion.0.1_at_posture"].map(postureList) ?? [.closed]
        return (CGRect(x: x, y: y, width: w, height: h), Set(at.isEmpty ? [.closed] : at))
    }

    /// The folder AVDs live in: ANDROID_AVD_HOME, else ANDROID_USER_HOME/avd, else ~/.android/avd.
    static func avdHome(environment env: [String: String] = ProcessInfo.processInfo.environment, home: String = NSHomeDirectory()) -> String {
        if let h = env["ANDROID_AVD_HOME"], !h.isEmpty { return h }
        if let u = env["ANDROID_USER_HOME"], !u.isEmpty { return u + "/avd" }
        return home + "/.android/avd"
    }

    /// The AVD named `name`, read from disk. Nil when it has no .ini.
    static func load(_ name: String, home: String = avdHome()) -> AndroidAVD? {
        guard let ini = try? String(contentsOfFile: home + "/\(name).ini", encoding: .utf8) else { return nil }
        let path = parseIni(ini)["path"] ?? home + "/\(name).avd"
        let config = (try? String(contentsOfFile: path + "/config.ini", encoding: .utf8)).map(parseIni) ?? [:]
        return AndroidAVD(name: name, path: path, config: config)
    }

    /// Every AVD with an .ini in the folder, by name.
    static func all(home: String = avdHome()) -> [AndroidAVD] {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: home)) ?? []
        return files.filter { $0.hasSuffix(".ini") }.map { String($0.dropLast(4)) }.sorted()
            .compactMap { load($0, home: home) }
    }

    /// Names from `emulator -list-avds`, without the INFO and WARNING lines it can print.
    static func parseListAVDs(_ text: String) -> [String] {
        text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("INFO") && !$0.hasPrefix("WARNING") && !$0.hasPrefix("ERROR") && !$0.contains(" ") }
    }
}
