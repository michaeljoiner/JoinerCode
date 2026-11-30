import Foundation

public struct PreviewScreenshot: Sendable, Equatable, Codable {
    /// Local file path or remote URL; the UI decides how to load it.
    public var source: String
    public var size: PixelSize?
    public var classID: String?
}

/// Everything a UI needs to render an App Store product page. Pure data.
public struct ListingPreview: Sendable, Equatable, Codable {
    public var locale: String
    public var iconSource: String?
    public var name: String
    public var subtitle: String
    public var developerName: String?
    public var category: String?
    public var ageRating: String?
    /// Placeholder until the app has ratings. Both nil renders "No Ratings".
    public var ratingAverage: Double?
    public var ratingCount: Int?
    public var screenshots: [PreviewScreenshot]
    public var promotionalText: String
    public var description: String
    /// First lines of the description, as shown before the "more" fold.
    public var descriptionFolded: String
    public var descriptionIsTruncated: Bool
    public var whatsNew: String
    public var versionString: String?
    public var marketingUrl: String?
    public var supportUrl: String?
    public var privacyPolicyUrl: String?
    public var source: Source
    public var lint: [LintIssue]

    public enum Source: String, Sendable, Codable { case appStoreConnect, localDraft }

    /// Description shown before "more": about 3 lines of ~`charsPerLine` characters on iPhone.
    public static func fold(_ text: String, lines: Int = 3, charsPerLine: Int = 46) -> (text: String, truncated: Bool) {
        var used = 0
        var out: [String] = []
        for para in text.components(separatedBy: "\n") {
            var line = ""
            for word in para.split(separator: " ", omittingEmptySubsequences: true) {
                let w = String(word)
                if line.isEmpty { line = w }
                else if line.count + 1 + w.count <= charsPerLine { line += " " + w }
                else {
                    out.append(line); used += 1; line = w
                    if used == lines { return (finish(out), true) }
                }
            }
            out.append(line); used += 1
            if used == lines { return (finish(out), out.joined(separator: "\n") != text.components(separatedBy: "\n").prefix(out.count).joined(separator: "\n") || text.components(separatedBy: "\n").count > out.count) }
        }
        return (finish(out), false)
    }
    private static func finish(_ lines: [String]) -> String { lines.joined(separator: "\n") }

    public static func make(locale: String, listing: LocaleListing, iconSource: String? = nil, screenshots: [PreviewScreenshot] = [],
                            developerName: String? = nil, category: String? = nil, ageRating: String? = nil,
                            versionString: String? = nil, marketingUrl: String? = nil, supportUrl: String? = nil,
                            privacyPolicyUrl: String? = nil, source: Source = .localDraft, linter: ListingLinter? = ListingLinter(),
                            charsPerLine: Int = 46) -> ListingPreview {
        let f = fold(listing.description, charsPerLine: charsPerLine)
        let issues = linter.map { $0.lint(ListingDraft(primaryLocale: locale, locales: [locale: listing])).issues } ?? []
        return ListingPreview(locale: locale, iconSource: iconSource, name: listing.name, subtitle: listing.subtitle,
                              developerName: developerName, category: category, ageRating: ageRating,
                              ratingAverage: nil, ratingCount: nil, screenshots: screenshots,
                              promotionalText: listing.promotionalText, description: listing.description,
                              descriptionFolded: f.text, descriptionIsTruncated: f.truncated, whatsNew: listing.whatsNew,
                              versionString: versionString, marketingUrl: marketingUrl, supportUrl: supportUrl,
                              privacyPolicyUrl: privacyPolicyUrl, source: source, lint: issues)
    }

    /// Builds from live App Store Connect data.
    public static func make(versionLocalization v: ASCVersionLocalization, info: ASCInfoLocalization?, version: ASCVersion? = nil,
                            iconSource: String? = nil, screenshots: [PreviewScreenshot] = [], developerName: String? = nil) -> ListingPreview {
        let l = LocaleListing(name: info?.name ?? "", subtitle: info?.subtitle ?? "", keywords: v.keywords ?? "",
                              promotionalText: v.promotionalText ?? "", description: v.description ?? "", whatsNew: v.whatsNew ?? "")
        return make(locale: v.locale, listing: l, iconSource: iconSource, screenshots: screenshots, developerName: developerName,
                    versionString: version?.versionString, marketingUrl: v.marketingUrl, supportUrl: v.supportUrl,
                    privacyPolicyUrl: info?.privacyPolicyUrl, source: .appStoreConnect)
    }
}
