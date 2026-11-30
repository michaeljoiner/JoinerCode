import Foundation

// What a project's app needs from a simulator that a slim one turns off, read from its entitlements,
// Info.plists, StoreKit configurations and project files. Needs use simslim's doctor feature ids
// (push, storekit, universal-links, ...), which `SimSlimCatalog.categories(for:)` maps to categories.

public struct SimNeed: Sendable, Hashable, Codable {
    public var id: String
    /// Project-relative files that show it.
    public var evidence: [String]
    public init(id: String, evidence: [String]) { self.id = id; self.evidence = evidence }
}

public enum SimNeeds {
    /// The needs JoinerCode knows how to find or that the settings offer, in display order.
    public static let known: [(id: String, title: String)] = [
        ("push", "Push notifications"), ("storekit", "StoreKit and in-app purchase"), ("icloud", "iCloud"),
        ("universal-links", "Universal links"), ("health", "HealthKit"), ("homekit", "HomeKit"),
        ("widgets", "Widgets and Live Activities"), ("siri", "Siri"), ("spotlight", "Spotlight"),
        ("wallet", "Wallet and Apple Pay"), ("game-center", "Game Center"), ("app-clips", "App Clips"),
        ("screen-time", "Screen Time"),
    ]

    public static func title(_ id: String) -> String { known.first { $0.id == id }?.title ?? id }

    /// Entitlement keys and the need each one means.
    static let entitlementNeeds: [(key: String, need: String)] = [
        ("aps-environment", "push"),
        ("com.apple.developer.aps-environment", "push"),
        ("com.apple.developer.associated-domains", "universal-links"),
        ("com.apple.developer.healthkit", "health"),
        ("com.apple.developer.homekit", "homekit"),
        ("com.apple.developer.icloud-container-identifiers", "icloud"),
        ("com.apple.developer.ubiquity-container-identifiers", "icloud"),
        ("com.apple.developer.ubiquity-kvstore-identifier", "icloud"),
        ("com.apple.developer.icloud-services", "icloud"),
        ("com.apple.developer.siri", "siri"),
        ("com.apple.developer.in-app-payments", "wallet"),
        ("com.apple.developer.pass-type-identifiers", "wallet"),
        ("com.apple.developer.game-center", "game-center"),
        ("com.apple.developer.parent-application-identifiers", "app-clips"),
        ("com.apple.developer.on-demand-install-capable", "app-clips"),
        ("com.apple.developer.family-controls", "screen-time"),
    ]

    /// Info.plist keys and the need each one means.
    static let infoNeeds: [(key: String, need: String)] = [
        ("NSSupportsLiveActivities", "widgets"),
        ("CoreSpotlightContinuation", "spotlight"),
        ("NSSiriUsageDescription", "siri"),
        ("NSHealthShareUsageDescription", "health"),
        ("NSHealthUpdateUsageDescription", "health"),
        ("NSHomeKitUsageDescription", "homekit"),
    ]

    /// Text in project.pbxproj or project.yml and the need it means (capabilities and extension types).
    static let projectTextNeeds: [(text: String, need: String)] = [
        ("com.apple.InAppPurchase", "storekit"),
        ("storeKitConfiguration", "storekit"),
        ("com.apple.widgetkit-extension", "widgets"),
        ("WidgetKit.framework", "widgets"),
        ("ActivityKit.framework", "widgets"),
        ("aps-environment", "push"),
        ("com.apple.developer.associated-domains", "universal-links"),
        ("com.apple.developer.healthkit", "health"),
        ("com.apple.developer.homekit", "homekit"),
        ("com.apple.developer.icloud-container-identifiers", "icloud"),
        ("com.apple.developer.siri", "siri"),
        ("app-extension.widgetkit", "widgets"),
    ]

    static let skipDirectories: Set<String> = [
        "node_modules", "build", "Build", "DerivedData", "Pods", "Carthage", ".build", ".git", ".joiner", ".swiftpm",
        "android", "dist", "vendor", "Vendor", "fastlane",
    ]
    static let skipSuffixes = [".xcassets", ".xcworkspace", ".lproj", ".app", ".appex", ".framework", ".xcframework", ".bundle",
                               ".xctest", ".docc", ".playground", ".xcresult", ".dSYM"]

    /// Scans `root` (four levels deep, at most `maxEntries` directory entries) and returns what it found.
    public static func derive(root: String, maxEntries: Int = 6000) -> [SimNeed] {
        var found: [String: [String]] = [:]
        func add(_ need: String, _ file: String) {
            let rel = file.hasPrefix(root + "/") ? String(file.dropFirst(root.count + 1)) : file
            if !(found[need] ?? []).contains(rel) { found[need, default: []].append(rel) }
        }
        for file in candidateFiles(root: root, maxEntries: maxEntries) {
            let name = (file as NSString).lastPathComponent
            if name.hasSuffix(".storekit") { add("storekit", file); continue }
            guard let data = FileManager.default.contents(atPath: file), data.count < 4_000_000 else { continue }
            if name.hasSuffix(".entitlements") || name.hasSuffix(".plist") {
                let plist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] ?? [:]
                for need in needs(entitlements: plist) where name.hasSuffix(".entitlements") { add(need, file) }
                if name.hasSuffix(".plist") { for need in needs(info: plist) { add(need, file) } }
            } else {
                let text = String(decoding: data, as: UTF8.self)
                for need in needs(projectText: text) { add(need, file) }
            }
        }
        return found.keys.sorted { order($0) < order($1) }.map { SimNeed(id: $0, evidence: found[$0] ?? []) }
    }

    static func order(_ id: String) -> Int { known.firstIndex { $0.id == id } ?? known.count }

    public static func needs(entitlements e: [String: Any]) -> [String] {
        var out: [String] = []
        for (key, need) in entitlementNeeds where present(e[key]) && !out.contains(need) { out.append(need) }
        return out
    }

    public static func needs(info: [String: Any]) -> [String] {
        var out: [String] = []
        for (key, need) in infoNeeds where present(info[key]) && !out.contains(need) { out.append(need) }
        if let ext = info["NSExtension"] as? [String: Any], let point = ext["NSExtensionPointIdentifier"] as? String,
           point == "com.apple.widgetkit-extension", !out.contains("widgets") {
            out.append("widgets")
        }
        return out
    }

    public static func needs(projectText text: String) -> [String] {
        var out: [String] = []
        for (needle, need) in projectTextNeeds where text.contains(needle) && !out.contains(need) { out.append(need) }
        return out
    }

    /// A key that is there and not switched off (false, empty string or empty list).
    static func present(_ v: Any?) -> Bool {
        switch v {
        case nil: return false
        case let b as Bool: return b
        case let s as String: return !s.isEmpty
        case let a as [Any]: return !a.isEmpty
        case let d as [String: Any]: return !d.isEmpty
        default: return true
        }
    }

    /// Entitlements, Info.plists, StoreKit configurations and Xcode project files under `root`.
    static func candidateFiles(root: String, maxEntries: Int) -> [String] {
        var out: [String] = []
        var seen = 0
        var queue: [(path: String, depth: Int)] = [(root, 0)]
        let fm = FileManager.default
        while !queue.isEmpty, seen < maxEntries {
            let (dir, depth) = queue.removeFirst()
            guard let items = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for item in items.sorted() {
                seen += 1
                if seen > maxEntries { break }
                let path = dir + "/" + item
                if item.hasSuffix(".entitlements") || item.hasSuffix(".storekit") || item == "Info.plist" || item.hasSuffix("-Info.plist")
                    || item == "project.yml" || item == "project.yaml" {
                    out.append(path)
                    continue
                }
                if item.hasSuffix(".xcodeproj") {
                    out.append(path + "/project.pbxproj")
                    continue
                }
                guard depth < 4, !item.hasPrefix("."), !skipDirectories.contains(item),
                      !skipSuffixes.contains(where: { item.hasSuffix($0) }) else { continue }
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue { queue.append((path, depth + 1)) }
            }
        }
        return out
    }
}

// MARK: Project setting

/// `<project>/.joiner/simulator.json`: the project's simulator mode and its edits to the derived needs.
public struct SimProjectSettings: Sendable, Codable, Hashable {
    public var mode: SimModeChoice
    /// Needs added by hand on top of the derived ones.
    public var add: [String]
    /// Derived needs switched off by hand.
    public var remove: [String]

    public init(mode: SimModeChoice = .auto, add: [String] = [], remove: [String] = []) {
        self.mode = mode; self.add = add; self.remove = remove
    }

    enum CodingKeys: String, CodingKey { case mode, add, remove }
    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        mode = (try? c.decodeIfPresent(SimModeChoice.self, forKey: .mode)) ?? .auto
        add = (try? c.decodeIfPresent([String].self, forKey: .add)) ?? []
        remove = (try? c.decodeIfPresent([String].self, forKey: .remove)) ?? []
    }

    public var isDefault: Bool { mode == .auto && add.isEmpty && remove.isEmpty }

    /// Derived needs with the edits applied, in display order.
    public func needs(derived: [String]) -> [String] {
        let all = Set(derived).subtracting(remove).union(add)
        return all.sorted { SimNeeds.order($0) < SimNeeds.order($1) || (SimNeeds.order($0) == SimNeeds.order($1) && $0 < $1) }
    }

    /// Turns one need on or off against what was derived.
    public mutating func set(_ need: String, on: Bool, derived: [String]) {
        add.removeAll { $0 == need }
        remove.removeAll { $0 == need }
        if on && !derived.contains(need) { add.append(need) }
        if !on && derived.contains(need) { remove.append(need) }
    }

    public static func path(root: String) -> String { root + "/.joiner/simulator.json" }

    /// The settings for `root`. A git worktree without its own file reads its main checkout's.
    public static func read(root: String) -> SimProjectSettings {
        for r in [root] + [mainCheckout(of: root)].compactMap({ $0 }) {
            if let data = FileManager.default.contents(atPath: path(root: r)),
               let s = try? JSONDecoder().decode(SimProjectSettings.self, from: data) { return s }
        }
        return SimProjectSettings()
    }

    public func write(root: String) throws {
        let p = Self.path(root: root)
        if isDefault {
            try? FileManager.default.removeItem(atPath: p)
            return
        }
        try FileManager.default.createDirectory(atPath: (p as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        var data = try enc.encode(self)
        data.append(0x0A)
        try data.write(to: URL(fileURLWithPath: p), options: .atomic)
    }

    /// For a linked git worktree (`.git` is a file naming `<main>/.git/worktrees/<name>`), the main checkout.
    public static func mainCheckout(of root: String) -> String? {
        guard let text = try? String(contentsOfFile: root + "/.git", encoding: .utf8),
              let line = text.split(separator: "\n").first(where: { $0.hasPrefix("gitdir:") }) else { return nil }
        let gitdir = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
        guard let r = gitdir.range(of: "/.git/worktrees/") else { return nil }
        return String(gitdir[..<r.lowerBound])
    }
}
