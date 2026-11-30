import Foundation

// Files under `<project>/.joiner/store`. The Mac app's Store screen reads the same files.
//
// plan.json      the store_capture plan (bundleId, devices, locales, appearances, screens)
// captions.json  {"en-US": ["caption for shot 1", ...]}
// listing.json   {"en-US": {"name": "", "subtitle": "", "keywords": "", "promotionalText": "", "description": "", "whatsNew": ""}}
// config.json    {"ascAppId": "", "playPackage": "", "primaryLocale": "en-US", ...}

/// Project-level store settings that are not listing text.
public struct StoreProjectConfig: Sendable, Equatable, Codable {
    public var ascAppId: String?
    public var playPackage: String?
    public var primaryLocale: String?
    public var scheme: String?
    public var teamID: String?
    public var betaGroups: [String]?
    public init(ascAppId: String? = nil, playPackage: String? = nil, primaryLocale: String? = nil, scheme: String? = nil,
                teamID: String? = nil, betaGroups: [String]? = nil) {
        self.ascAppId = ascAppId; self.playPackage = playPackage; self.primaryLocale = primaryLocale
        self.scheme = scheme; self.teamID = teamID; self.betaGroups = betaGroups
    }
}

/// Fields to change in one locale of listing.json; nil leaves a field as it is.
public struct ListingPatch: Sendable, Equatable {
    public var name: String?, subtitle: String?, keywords: String?, promotionalText: String?, description: String?, whatsNew: String?
    public init(name: String? = nil, subtitle: String? = nil, keywords: String? = nil, promotionalText: String? = nil,
                description: String? = nil, whatsNew: String? = nil) {
        self.name = name; self.subtitle = subtitle; self.keywords = keywords
        self.promotionalText = promotionalText; self.description = description; self.whatsNew = whatsNew
    }
    public var isEmpty: Bool { [name, subtitle, keywords, promotionalText, description, whatsNew].allSatisfy { $0 == nil } }
    public var changedFields: [String] {
        [("name", name), ("subtitle", subtitle), ("keywords", keywords), ("promotionalText", promotionalText),
         ("description", description), ("whatsNew", whatsNew)].filter { $0.1 != nil }.map(\.0)
    }
    public func applied(to l: LocaleListing) -> LocaleListing {
        var o = l
        if let name { o.name = name }; if let subtitle { o.subtitle = subtitle }; if let keywords { o.keywords = keywords }
        if let promotionalText { o.promotionalText = promotionalText }; if let description { o.description = description }
        if let whatsNew { o.whatsNew = whatsNew }
        return o
    }
}

public enum StoreProjectFiles {
    public static func directory(_ root: String) -> String { root + "/.joiner/store" }
    public static func planPath(_ root: String) -> String { directory(root) + "/plan.json" }
    public static func captionsPath(_ root: String) -> String { directory(root) + "/captions.json" }
    public static func listingPath(_ root: String) -> String { directory(root) + "/listing.json" }
    public static func configPath(_ root: String) -> String { directory(root) + "/config.json" }

    /// Writes through a temporary file so a reader never sees half a file.
    static func write(_ data: Data, to path: String) throws {
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try data.write(to: URL(fileURLWithPath: path), options: .atomic)
    }

    static func encode(_ object: Any) throws -> Data {
        var d = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        d.append(0x0A)
        return d
    }

    // MARK: Plan

    public static func readPlan(root: String) -> StoreCapturePlan? {
        guard let raw = try? String(contentsOfFile: planPath(root), encoding: .utf8) else { return nil }
        return try? StoreCapturePlan.parse(raw)
    }

    public static func writePlan(_ plan: StoreCapturePlan, root: String) throws {
        try write(Data(plan.json().utf8), to: planPath(root))
    }

    // MARK: Captions

    public static func readCaptions(root: String) -> [String: [String]] {
        guard let data = FileManager.default.contents(atPath: captionsPath(root)),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        var out: [String: [String]] = [:]
        for (k, v) in obj { if let list = v as? [String] { out[k] = list } }
        return out
    }

    /// Replaces one locale's captions (shot order) and keeps the others.
    public static func writeCaptions(_ captions: [String], locale: String, root: String) throws {
        var all = readCaptions(root: root)
        if captions.isEmpty { all.removeValue(forKey: locale) } else { all[locale] = captions }
        try write(try encode(all), to: captionsPath(root))
    }

    // MARK: Listing

    public static func readListing(root: String) -> [String: LocaleListing] {
        guard let data = FileManager.default.contents(atPath: listingPath(root)) else { return [:] }
        return parseListing(data)
    }

    public static func parseListing(_ data: Data) -> [String: LocaleListing] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        var out: [String: LocaleListing] = [:]
        for (locale, v) in obj {
            guard let f = v as? [String: Any] else { continue }
            func s(_ k: String) -> String { f[k] as? String ?? "" }
            out[locale] = LocaleListing(name: s("name"), subtitle: s("subtitle"), keywords: s("keywords"),
                                        promotionalText: s("promotionalText"), description: s("description"), whatsNew: s("whatsNew"))
        }
        return out
    }

    public static func listingJSON(_ listing: [String: LocaleListing]) throws -> Data {
        try encode(listing.mapValues { l in
            ["name": l.name, "subtitle": l.subtitle, "keywords": l.keywords, "promotionalText": l.promotionalText,
             "description": l.description, "whatsNew": l.whatsNew]
        })
    }

    /// Merges `patch` into one locale and returns the locale's new text.
    @discardableResult
    public static func writeListing(_ patch: ListingPatch, locale: String, root: String) throws -> LocaleListing {
        var all = readListing(root: root)
        let updated = patch.applied(to: all[locale] ?? LocaleListing())
        all[locale] = updated
        try write(try listingJSON(all), to: listingPath(root))
        return updated
    }

    public static func removeListing(locale: String, root: String) throws {
        var all = readListing(root: root)
        guard all.removeValue(forKey: locale) != nil else { return }
        try write(try listingJSON(all), to: listingPath(root))
    }

    // MARK: Config

    public static func readConfig(root: String) -> StoreProjectConfig {
        guard let data = FileManager.default.contents(atPath: configPath(root)),
              let c = try? JSONDecoder().decode(StoreProjectConfig.self, from: data) else { return StoreProjectConfig() }
        return c
    }

    public static func writeConfig(_ c: StoreProjectConfig, root: String) throws {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try write(try e.encode(c), to: configPath(root))
    }

    /// The primary locale: config, then the plan's first locale, then en-US.
    public static func primaryLocale(root: String) -> String {
        readConfig(root: root).primaryLocale ?? readPlan(root: root)?.locales.first ?? "en-US"
    }
}

extension StoreCapturePlan {
    /// The plan as JSON in the shape `parse` reads, pretty printed with sorted keys.
    public func json() -> String {
        let screens: [[String: Any]] = screens.map { s in
            var o: [String: Any] = ["name": s.name, "settle": s.settle]
            if let f = s.flow { o["flow"] = f }
            if let d = s.deepLink { o["deepLink"] = d }
            if !s.launchArguments.isEmpty { o["launchArguments"] = s.launchArguments }
            return o
        }
        let obj: [String: Any] = ["bundleId": bundleID, "devices": devices, "locales": locales,
                                  "appearances": appearances.map(\.rawValue), "screens": screens]
        guard let d = try? StoreProjectFiles.encode(obj) else { return "{}" }
        return String(decoding: d, as: UTF8.self)
    }
}
