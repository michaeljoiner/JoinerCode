import Foundation
import JoinerAppDev
import JoinerProtocol

extension JoinerToolRouter {
    static let ascNotConfigured = "App Store Connect is not set up. Add your API key (key ID, issuer ID and the .p8 file) in Settings › App Store Connect, then retry."

    func ascClient() throws -> AppStoreConnect {
        guard let creds = try credentials.load() else { throw ToolError(Self.ascNotConfigured) }
        return AppStoreConnect(credentials: creds, http: http)
    }

    func ascApps() async throws -> ToolOutput {
        let apps = try await ascClient().listApps()
        let rows: [[String: Any]] = apps.map {
            var r: [String: Any] = ["id": $0.id, "name": $0.name, "bundleId": $0.bundleID]
            if let l = $0.primaryLocale { r["primaryLocale"] = l }
            return r
        }
        if apps.isEmpty { return .structured("No apps in this App Store Connect account.", ["apps": rows]) }
        return .structured("id | name | bundleId | primaryLocale\n" + apps.map { "\($0.id) | \($0.name) | \($0.bundleID) | \($0.primaryLocale ?? "?")" }.joined(separator: "\n"),
                           ["apps": rows])
    }

    func ascBuilds(_ a: ToolArgs) async throws -> ToolOutput {
        let appID = try a.string("appId")
        let limit = max(1, try a.int("limit", default: 10))
        let builds = try await ascClient().builds(appID: appID, limit: limit)
        let rows: [[String: Any]] = builds.prefix(limit).map {
            var r: [String: Any] = ["id": $0.id, "version": $0.version, "processingState": $0.processingState, "expired": $0.expired]
            if let u = $0.uploadedDate { r["uploadedDate"] = u }
            return r
        }
        if builds.isEmpty { return .structured("No builds found for app \(appID).", ["builds": rows]) }
        let lines = builds.prefix(limit).map {
            "\($0.id) | build \($0.version) | \($0.processingState) | uploaded \($0.uploadedDate ?? "?")" + ($0.expired ? " | expired" : "")
        }
        return .structured("id | build | state | uploaded\n" + lines.joined(separator: "\n"), ["builds": rows])
    }

    func ascTestflightAdd(_ a: ToolArgs) async throws -> ToolOutput {
        let appID = try a.string("appId"), buildID = try a.string("buildId"), group = try a.string("group")
        let asc = try ascClient()
        let builds = try await asc.builds(appID: appID, limit: 50)
        if let b = builds.first(where: { $0.id == buildID }), !b.isProcessed {
            return .fail("Build \(b.version) is still \(b.processingState). Wait until it is VALID, then retry.")
        }
        let groups = try await asc.betaGroups(appID: appID)
        guard let g = groups.first(where: { $0.name.lowercased() == group.lowercased() }) else {
            return .fail("No beta group named '\(group)'. Groups: " + groups.map(\.name).joined(separator: ", "))
        }
        try await asc.addBuild(buildID, toGroup: g.id)
        return .text("Added build \(buildID) to TestFlight group '\(g.name)'.")
    }

    struct ListingContext {
        var app: ASCApp
        var version: ASCVersion
        var locale: String
        var vloc: ASCVersionLocalization?
        var infoID: String?
        var infoLoc: ASCInfoLocalization?
        var availableLocales: [String]
    }

    func loadListing(_ asc: AppStoreConnect, appID: String, locale: String?) async throws -> ListingContext {
        let app = try await asc.app(id: appID)
        let versions = try await asc.versions(appID: appID)
        let editable: Set<String> = ["PREPARE_FOR_SUBMISSION", "DEVELOPER_REJECTED", "REJECTED", "METADATA_REJECTED", "INVALID_BINARY", "WAITING_FOR_REVIEW"]
        guard let version = versions.first(where: { editable.contains($0.state) }) ?? versions.first else {
            throw ToolError("App \(appID) has no App Store versions.")
        }
        let vlocs = try await asc.versionLocalizations(versionID: version.id)
        let want = locale ?? app.primaryLocale ?? vlocs.first?.locale ?? "en-US"
        let infoID = try await asc.appInfos(appID: appID).first?.id
        let infoLocs = try await infoID.asyncMap { try await asc.infoLocalizations(appInfoID: $0) } ?? []
        return ListingContext(app: app, version: version, locale: want,
                              vloc: vlocs.first { $0.locale == want }, infoID: infoID,
                              infoLoc: infoLocs.first { $0.locale == want }, availableLocales: vlocs.map(\.locale))
    }

    func ascListingGet(_ a: ToolArgs) async throws -> ToolOutput {
        let appID = try a.string("appId")
        let ctx = try await loadListing(try ascClient(), appID: appID, locale: try a.optString("locale"))
        guard let v = ctx.vloc else {
            return .fail("No listing for locale \(ctx.locale). Available: " + ctx.availableLocales.joined(separator: ", "))
        }
        func field(_ title: String, _ value: String?, _ limit: Int, bytes: Bool = false) -> String {
            let s = value ?? ""
            let n = bytes ? s.utf8.count : s.count
            return "\(title) (\(n)/\(limit)):" + (s.contains("\n") ? "\n" : " ") + (s.isEmpty ? "(empty)" : s)
        }
        let lines = [
            "\(ctx.app.name) (\(appID)), locale \(ctx.locale), version \(ctx.version.versionString) [\(ctx.version.state)]",
            field("Name", ctx.infoLoc?.name, ListingLinter.nameLimit),
            field("Subtitle", ctx.infoLoc?.subtitle, ListingLinter.subtitleLimit),
            field("Keywords", v.keywords, ListingLinter.keywordBytes, bytes: true),
            field("Promotional text", v.promotionalText, ListingLinter.promoLimit),
            field("Description", v.description, ListingLinter.descriptionLimit),
            field("What's new", v.whatsNew, ListingLinter.whatsNewLimit),
        ]
        return .text(lines.joined(separator: "\n"))
    }

    func ascListingUpdate(_ a: ToolArgs) async throws -> ToolOutput {
        guard try a.requiredBool("confirm") else {
            return .fail("asc_listing_update changes the live App Store Connect record. Review the text, then call again with confirm true.")
        }
        let appID = try a.string("appId"), locale = try a.string("locale")
        let vu = VersionLocalizationUpdate(description: try a.optString("description"), keywords: try a.optString("keywords"),
                                           promotionalText: try a.optString("promotionalText"), whatsNew: try a.optString("whatsNew"))
        let iu = InfoLocalizationUpdate(name: try a.optString("name"), subtitle: try a.optString("subtitle"))
        let versionNames = [("description", vu.description), ("keywords", vu.keywords), ("promotionalText", vu.promotionalText),
                            ("whatsNew", vu.whatsNew)].filter { $0.1 != nil }.map(\.0)
        let infoNames = [("name", iu.name), ("subtitle", iu.subtitle)].filter { $0.1 != nil }.map(\.0)
        let hasVersionFields = !versionNames.isEmpty, hasInfoFields = !infoNames.isEmpty
        guard hasVersionFields || hasInfoFields else {
            throw ToolError("Nothing to update: pass at least one of name, subtitle, keywords, promotionalText, description, whatsNew.")
        }
        let asc = try ascClient()
        let ctx = try await loadListing(asc, appID: appID, locale: locale)
        var changed: [String] = []
        if hasVersionFields {
            if let v = ctx.vloc { try await asc.updateVersionLocalization(id: v.id, vu) }
            else { try await asc.createVersionLocalization(versionID: ctx.version.id, locale: locale, vu) }
            changed += versionNames
        }
        if hasInfoFields {
            if let i = ctx.infoLoc { try await asc.updateInfoLocalization(id: i.id, iu) }
            else if let infoID = ctx.infoID { try await asc.createInfoLocalization(appInfoID: infoID, locale: locale, iu) }
            else { throw ToolError("This app has no appInfo record to attach name or subtitle to.") }
            changed += infoNames
        }
        return .text("Updated \(changed.joined(separator: ", ")) for \(locale) on version \(ctx.version.versionString) [\(ctx.version.state)].")
    }

    func ascReviews(_ a: ToolArgs) async throws -> ToolOutput {
        let appID = try a.string("appId")
        let limit = max(1, try a.int("limit", default: 20))
        let maxRating = try a.optInt("maxRating")
        let territory = try a.optString("territory")?.uppercased()
        var reviews = try await ascClient().reviews(appID: appID)
        if let maxRating { reviews = reviews.filter { $0.rating <= maxRating } }
        if let territory { reviews = reviews.filter { $0.territory?.uppercased() == territory } }
        if reviews.isEmpty { return .text("No matching reviews.") }
        let lines = reviews.prefix(limit).map { r -> String in
            let body = (r.body ?? "").replacingOccurrences(of: "\n", with: " ")
            return "\(r.rating)* | \(r.createdDate?.prefix(10) ?? "?") | \(r.territory ?? "?") | \(r.title ?? "") | \(body.prefix(500))"
        }
        return .text("rating | date | territory | title | body\n" + lines.joined(separator: "\n"))
    }

    func listingLint(_ a: ToolArgs) async throws -> ToolOutput {
        let candidate = ["name", "subtitle", "keywords", "description", "promotionalText"]
        var locale = try a.optString("locale") ?? "en-US"
        var listing = LocaleListing()
        if candidate.contains(where: { a.has($0) }) {
            listing = LocaleListing(name: try a.optString("name") ?? "", subtitle: try a.optString("subtitle") ?? "",
                                    keywords: try a.optString("keywords") ?? "", promotionalText: try a.optString("promotionalText") ?? "",
                                    description: try a.optString("description") ?? "")
        } else {
            let appID = try a.string("appId")
            let ctx = try await loadListing(try ascClient(), appID: appID, locale: try a.optString("locale"))
            guard let v = ctx.vloc else {
                return .fail("No listing for locale \(ctx.locale). Available: " + ctx.availableLocales.joined(separator: ", "))
            }
            locale = ctx.locale
            listing = LocaleListing(name: ctx.infoLoc?.name ?? "", subtitle: ctx.infoLoc?.subtitle ?? "", keywords: v.keywords ?? "",
                                    promotionalText: v.promotionalText ?? "", description: v.description ?? "", whatsNew: v.whatsNew ?? "")
        }
        let report = ListingLinter().lint(ListingDraft(primaryLocale: locale, locales: [locale: listing]))
        var lines: [String] = []
        if let b = report.budgets[locale] {
            lines.append("Keywords: \(b.bytesUsed)/\(b.limit) bytes used" + (b.wastedTerms.isEmpty ? "" : "; wasted terms: \(b.wastedTerms.joined(separator: ", ")) (\(b.wastedBytes) bytes)"))
        }
        if report.issues.isEmpty { lines.append("No issues.") }
        for i in report.issues.sorted(by: { $0.severity > $1.severity }) {
            lines.append("\(i.severity.rawValue) [\(i.field)/\(i.rule)]: \(i.message)" + (i.fix.map { " Fix: \($0)" } ?? ""))
        }
        lines.append(report.isPublishable ? "Publishable: yes" : "Publishable: no (\(report.errors.count) errors)")
        return .text(lines.joined(separator: "\n"))
    }

    func screenshotPlan(_ a: ToolArgs) throws -> ToolOutput {
        let platform = try a.string("platform")
        let dir = try a.optString("directory")
        var files: [(name: String, size: PixelSize?, validation: ScreenshotSpec.Validation?)] = []
        if let dir {
            let names = ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).sorted()
                .filter { ["png", "jpg", "jpeg"].contains(($0 as NSString).pathExtension.lowercased()) }
            for n in names {
                let url = URL(fileURLWithPath: dir).appendingPathComponent(n)
                let data = (try? Data(contentsOf: url, options: .mappedIfSafe)) ?? Data()
                if let info = ScreenshotSpec.pngInfo(data) { files.append((n, info.size, ScreenshotSpec.validate(png: data))) }
                else if let s = ImageTools.pixelSize(data) { files.append((n, PixelSize(s.w, s.h), nil)) }
                else { files.append((n, nil, nil)) }
            }
        }
        var lines: [String] = []
        switch platform {
        case "ios":
            lines.append("App Store screenshot classes (max \(ScreenshotSpec.maxPerSet) per set). " + ScreenshotSpec.note)
            for c in ScreenshotSpec.all {
                let matching = files.filter { f in f.size.map { c.accepted.contains($0.portrait) } ?? false }
                var l = "\(c.id) | \(c.label) | \(c.required ? "required" : "optional") | prefer \(c.preferred.label) | accepts \(c.accepted.map(\.label).joined(separator: ", ")) | ASC \(c.ascDisplayType) | sim: \(c.simulatorCandidates.prefix(2).joined(separator: ", "))"
                if dir != nil { l += " | files: \(matching.count)" + (matching.isEmpty ? "" : " (" + matching.prefix(10).map(\.name).joined(separator: ", ") + ")") }
                lines.append(l)
            }
            if dir != nil {
                for f in files {
                    guard let v = f.validation else { lines.append("\(f.name): \(f.size?.label ?? "unreadable"), cannot validate (not a PNG)"); continue }
                    lines.append("\(f.name): \(f.size?.label ?? "?")" + (v.ok ? " ok for " + v.matchingClasses.joined(separator: ", ") : " problems: " + v.problems.joined(separator: "; ")))
                }
                if files.isEmpty { lines.append("No png or jpg files in \(dir ?? "").") }
            }
            lines.append("Suggested shots: onboarding or home, the main task, a detail view, settings or personalization, a result or success state. Capture with sim_status_bar, then sim_screenshot with fullSize true and savePath.")
        case "android":
            lines.append("Google Play assets:")
            for r in [PlayScreenshotSpec.phone, PlayScreenshotSpec.tablet7, PlayScreenshotSpec.tablet10] {
                lines.append("\(r.name): \(r.minCount)-\(r.maxCount) images, sides \(r.minSide)-\(r.maxSide) px, max aspect \(r.maxAspect):1, formats \(r.formats.joined(separator: "/")). \(r.note)")
            }
            lines.append("Feature graphic: \(PlayScreenshotSpec.featureGraphic.label). Icon: \(PlayScreenshotSpec.icon.label).")
            for f in files {
                guard let s = f.size else { lines.append("\(f.name): unreadable"); continue }
                let problems = PlayScreenshotSpec.validate(s, against: PlayScreenshotSpec.phone)
                lines.append("\(f.name): \(s.label)" + (problems.isEmpty ? " ok for phone" : " phone problems: " + problems.joined(separator: "; ")))
            }
        default:
            throw ToolError("Argument 'platform' must be ios or android.")
        }
        return .text(lines.joined(separator: "\n"))
    }
}

extension Optional {
    func asyncMap<T>(_ f: (Wrapped) async throws -> T) async rethrows -> T? {
        guard let self else { return nil }
        return try await f(self)
    }
}
