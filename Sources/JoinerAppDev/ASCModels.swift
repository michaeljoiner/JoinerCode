import Foundation

public enum JSONValue: Sendable, Equatable, Codable, Hashable {
    case null, bool(Bool), int(Int), double(Double), string(String)
    case array([JSONValue]), object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let i = try? c.decode(Int.self) { self = .int(i) }
        else if let d = try? c.decode(Double.self) { self = .double(d) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([JSONValue].self) { self = .array(a) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case let .bool(v): try c.encode(v)
        case let .int(v): try c.encode(v)
        case let .double(v): try c.encode(v)
        case let .string(v): try c.encode(v)
        case let .array(v): try c.encode(v)
        case let .object(v): try c.encode(v)
        }
    }
    public var string: String? { if case let .string(s) = self { s } else { nil } }
    public var int: Int? { switch self { case let .int(i): i; case let .double(d): Int(exactly: d); default: nil } }
    public var bool: Bool? { if case let .bool(b) = self { b } else { nil } }
    public var array: [JSONValue]? { if case let .array(a) = self { a } else { nil } }
    public var object: [String: JSONValue]? { if case let .object(o) = self { o } else { nil } }
    public subscript(key: String) -> JSONValue? { object?[key] }
}

/// A JSON:API resource object.
public struct ASCResource: Sendable, Equatable, Codable {
    public var id: String
    public var type: String
    public var attributes: [String: JSONValue]
    public var relationships: [String: JSONValue]

    enum CodingKeys: String, CodingKey { case id, type, attributes, relationships }
    public init(id: String, type: String, attributes: [String: JSONValue] = [:], relationships: [String: JSONValue] = [:]) {
        self.id = id; self.type = type; self.attributes = attributes; self.relationships = relationships
    }
    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        type = try c.decode(String.self, forKey: .type)
        attributes = try c.decodeIfPresent([String: JSONValue].self, forKey: .attributes) ?? [:]
        relationships = try c.decodeIfPresent([String: JSONValue].self, forKey: .relationships) ?? [:]
    }
    public func str(_ k: String) -> String? { attributes[k]?.string }
}

struct ASCDocument: Decodable {
    var data: [ASCResource]
    var included: [ASCResource]?
    var next: String?

    enum CodingKeys: String, CodingKey { case data, included, links }
    struct Links: Decodable { var next: String? }
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        // A missing or null `data` is an empty document; one that is present but doesn't decode is an
        // error, so a schema change shows up instead of looking like "no apps".
        let dataIsNil = try c.decodeNil(forKey: .data)
        if !c.contains(.data) || dataIsNil { data = [] }
        else if let many = try? c.decode([ASCResource].self, forKey: .data) { data = many }
        else { data = [try c.decode(ASCResource.self, forKey: .data)] }
        included = try c.decodeIfPresent([ASCResource].self, forKey: .included)
        next = try c.decodeIfPresent(Links.self, forKey: .links)?.next
    }
}

// MARK: Typed views

public struct ASCApp: Sendable, Equatable, Identifiable {
    public var id: String; public var name: String; public var bundleID: String
    public var sku: String?; public var primaryLocale: String?
    init(_ r: ASCResource) { id = r.id; name = r.str("name") ?? ""; bundleID = r.str("bundleId") ?? ""; sku = r.str("sku"); primaryLocale = r.str("primaryLocale") }
}

public struct ASCBuild: Sendable, Equatable, Identifiable {
    public var id: String; public var version: String; public var uploadedDate: String?
    public var processingState: String; public var expired: Bool; public var minOsVersion: String?
    public var isProcessed: Bool { processingState == "VALID" }
    init(_ r: ASCResource) {
        id = r.id; version = r.str("version") ?? ""; uploadedDate = r.str("uploadedDate")
        processingState = r.str("processingState") ?? "UNKNOWN"; expired = r.attributes["expired"]?.bool ?? false
        minOsVersion = r.str("minOsVersion")
    }
}

public struct ASCBetaGroup: Sendable, Equatable, Identifiable {
    public var id: String; public var name: String; public var isInternal: Bool; public var publicLinkEnabled: Bool; public var publicLink: String?
    init(_ r: ASCResource) {
        id = r.id; name = r.str("name") ?? ""; isInternal = r.attributes["isInternalGroup"]?.bool ?? false
        publicLinkEnabled = r.attributes["publicLinkEnabled"]?.bool ?? false; publicLink = r.str("publicLink")
    }
}

public struct ASCVersion: Sendable, Equatable, Identifiable {
    public var id: String; public var versionString: String; public var platform: String
    public var state: String; public var releaseType: String?
    init(_ r: ASCResource) {
        id = r.id; versionString = r.str("versionString") ?? ""; platform = r.str("platform") ?? ""
        state = r.str("appStoreState") ?? r.str("appVersionState") ?? "UNKNOWN"; releaseType = r.str("releaseType")
    }
}

public struct ASCVersionLocalization: Sendable, Equatable, Identifiable, Codable {
    public var id: String
    public var locale: String
    public var description: String?
    public var keywords: String?
    public var promotionalText: String?
    public var whatsNew: String?
    public var marketingUrl: String?
    public var supportUrl: String?
    init(_ r: ASCResource) {
        id = r.id; locale = r.str("locale") ?? ""; description = r.str("description"); keywords = r.str("keywords")
        promotionalText = r.str("promotionalText"); whatsNew = r.str("whatsNew")
        marketingUrl = r.str("marketingUrl"); supportUrl = r.str("supportUrl")
    }
}

/// Fields to write; nil leaves a field untouched.
public struct VersionLocalizationUpdate: Sendable, Equatable {
    public var description: String?, keywords: String?, promotionalText: String?, whatsNew: String?
    public var marketingUrl: String?, supportUrl: String?
    public init(description: String? = nil, keywords: String? = nil, promotionalText: String? = nil,
                whatsNew: String? = nil, marketingUrl: String? = nil, supportUrl: String? = nil) {
        self.description = description; self.keywords = keywords; self.promotionalText = promotionalText
        self.whatsNew = whatsNew; self.marketingUrl = marketingUrl; self.supportUrl = supportUrl
    }
    var attributes: [String: String] {
        var a: [String: String] = [:]
        if let description { a["description"] = description }
        if let keywords { a["keywords"] = keywords }
        if let promotionalText { a["promotionalText"] = promotionalText }
        if let whatsNew { a["whatsNew"] = whatsNew }
        if let marketingUrl { a["marketingUrl"] = marketingUrl }
        if let supportUrl { a["supportUrl"] = supportUrl }
        return a
    }
}

public struct ASCInfoLocalization: Sendable, Equatable, Identifiable {
    public var id: String; public var locale: String
    public var name: String?; public var subtitle: String?; public var privacyPolicyUrl: String?
    init(_ r: ASCResource) { id = r.id; locale = r.str("locale") ?? ""; name = r.str("name"); subtitle = r.str("subtitle"); privacyPolicyUrl = r.str("privacyPolicyUrl") }
}

public struct InfoLocalizationUpdate: Sendable, Equatable {
    public var name: String?, subtitle: String?, privacyPolicyUrl: String?
    public init(name: String? = nil, subtitle: String? = nil, privacyPolicyUrl: String? = nil) {
        self.name = name; self.subtitle = subtitle; self.privacyPolicyUrl = privacyPolicyUrl
    }
    var attributes: [String: String] {
        var a: [String: String] = [:]
        if let name { a["name"] = name }; if let subtitle { a["subtitle"] = subtitle }
        if let privacyPolicyUrl { a["privacyPolicyUrl"] = privacyPolicyUrl }
        return a
    }
}

public struct ASCScreenshotSet: Sendable, Equatable, Identifiable {
    public var id: String; public var displayType: String
    init(_ r: ASCResource) { id = r.id; displayType = r.str("screenshotDisplayType") ?? "" }
}

public struct ASCScreenshot: Sendable, Equatable, Identifiable {
    public var id: String; public var fileName: String; public var state: String?
    /// Where the full-size image can be downloaded, once Apple has processed it.
    public var imageURL: URL?
    init(_ r: ASCResource) {
        id = r.id; fileName = r.str("fileName") ?? ""; state = r.attributes["assetDeliveryState"]?["state"]?.string
        let asset = r.attributes["imageAsset"]
        imageURL = Self.imageURL(template: asset?["templateUrl"]?.string, width: asset?["width"]?.int, height: asset?["height"]?.int)
    }

    /// Apple's image template ("…/{w}x{h}bb.{f}") filled in at the original size, as PNG.
    static func imageURL(template: String?, width: Int?, height: Int?) -> URL? {
        guard let template, let width, let height, width > 0, height > 0 else { return nil }
        return URL(string: template.replacingOccurrences(of: "{w}", with: "\(width)")
            .replacingOccurrences(of: "{h}", with: "\(height)").replacingOccurrences(of: "{f}", with: "png"))
    }
}

public struct ASCReview: Sendable, Equatable, Identifiable {
    public var id: String; public var rating: Int; public var title: String?; public var body: String?
    public var reviewer: String?; public var territory: String?; public var createdDate: String?
    init(_ r: ASCResource) {
        id = r.id; rating = r.attributes["rating"]?.int ?? 0; title = r.str("title"); body = r.str("body")
        reviewer = r.str("reviewerNickname"); territory = r.str("territory"); createdDate = r.str("createdDate")
    }
}
