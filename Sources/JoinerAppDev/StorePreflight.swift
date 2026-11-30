import Foundation
import ImageIO

/// One image under `.joiner/store/<locale>/<device>/`.
public struct StoreImage: Sendable, Equatable, Codable {
    public var path: String
    public var locale: String
    /// Folder name under the locale (a sanitized simulator or emulator name).
    public var deviceFolder: String
    public var size: PixelSize?
    public var hasAlpha: Bool
    /// True when it came from a `framed/` folder (store_frame output).
    public var framed: Bool
    public var fileName: String { (path as NSString).lastPathComponent }
}

/// The screenshots that go into one App Store screenshot set, in upload order.
public struct StoreScreenshotSet: Sendable, Equatable, Codable {
    public var locale: String
    public var classID: String
    public var displayType: String
    public var files: [String]
}

public struct PreflightIssue: Sendable, Equatable, Codable {
    public enum Severity: String, Sendable, Codable { case error, warning, info }
    public var severity: Severity
    public var scope: String
    public var message: String
    public init(_ severity: Severity, _ scope: String, _ message: String) { self.severity = severity; self.scope = scope; self.message = message }
}

public struct PreflightReport: Sendable, Equatable, Codable {
    public var sets: [StoreScreenshotSet]
    /// Images that fit no App Store size (Android captures, wrong sizes). Google Play may use them.
    public var otherImages: [StoreImage]
    public var issues: [PreflightIssue]
    public var listingLocales: [String]
    public var errors: [PreflightIssue] { issues.filter { $0.severity == .error } }
    public var isReady: Bool { errors.isEmpty }

    public var text: String {
        var lines: [String] = []
        let byLocale = Dictionary(grouping: sets, by: \.locale)
        for loc in byLocale.keys.sorted() {
            let parts = (byLocale[loc] ?? []).sorted { $0.displayType < $1.displayType }.map { "\($0.displayType) \($0.files.count)" }
            lines.append("\(loc): " + parts.joined(separator: ", "))
        }
        if sets.isEmpty { lines.append("No App Store screenshots found.") }
        if !listingLocales.isEmpty { lines.append("Listing text: " + listingLocales.joined(separator: ", ")) }
        for sev in [PreflightIssue.Severity.error, .warning, .info] {
            for i in issues where i.severity == sev { lines.append("\(sev.rawValue) [\(i.scope)]: \(i.message)") }
        }
        lines.append(isReady ? "Ready to upload: yes" : "Ready to upload: no (\(errors.count) error\(errors.count == 1 ? "" : "s"))")
        return lines.joined(separator: "\n")
    }
}

public enum StorePreflight {
    static let imageExtensions: Set<String> = ["png", "jpg", "jpeg"]

    /// Pixel size and alpha from the image header via ImageIO (no full decode).
    public static func imageInfo(path: String) -> (size: PixelSize, hasAlpha: Bool)? {
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return (PixelSize(w, h), (props[kCGImagePropertyHasAlpha] as? Bool) ?? false)
    }

    /// `01-dark.png` style names are extra appearances from store_capture; only the first appearance is uploaded.
    static func isAppearanceVariant(_ name: String) -> Bool {
        let stem = (name as NSString).deletingPathExtension.lowercased()
        return Appearance.allCases.contains { stem.hasSuffix("-" + $0.rawValue) }
    }

    /// Every uploadable image: per device folder, the framed/ images when there are any, else the
    /// captured ones (first appearance only). Sorted by file name, which is shot order.
    public static func scan(storeDirectory base: String) -> [StoreImage] {
        let fm = FileManager.default
        func isDir(_ p: String) -> Bool { var d: ObjCBool = false; return fm.fileExists(atPath: p, isDirectory: &d) && d.boolValue }
        func images(in dir: String) -> [String] {
            ((try? fm.contentsOfDirectory(atPath: dir)) ?? [])
                .filter { !$0.hasPrefix(".") && imageExtensions.contains(($0 as NSString).pathExtension.lowercased()) }
                .sorted()
        }
        var out: [StoreImage] = []
        for locale in ((try? fm.contentsOfDirectory(atPath: base)) ?? []).sorted()
        where !locale.hasPrefix(".") && locale != "previews" && isDir(base + "/" + locale) {
            for device in ((try? fm.contentsOfDirectory(atPath: base + "/" + locale)) ?? []).sorted()
            where !device.hasPrefix(".") && isDir("\(base)/\(locale)/\(device)") {
                let folder = "\(base)/\(locale)/\(device)"
                let framed = images(in: folder + "/framed")
                let files = framed.isEmpty ? images(in: folder).filter { !isAppearanceVariant($0) }.map { folder + "/" + $0 }
                                           : framed.map { folder + "/framed/" + $0 }
                for f in files {
                    let info = imageInfo(path: f)
                    out.append(StoreImage(path: f, locale: locale, deviceFolder: device, size: info?.size,
                                          hasAlpha: info?.hasAlpha ?? false, framed: !framed.isEmpty))
                }
            }
        }
        return out
    }

    /// Folder names from iOS simulators or class ids. Other folders (Pixel, tablets) are left to Google Play.
    static func isAppleFolder(_ name: String) -> Bool {
        let l = name.lowercased()
        return l.contains("iphone") || l.contains("ipad")
    }

    /// Checks screenshots and listing text before an upload.
    /// - `iPad`: true when the app runs on iPad (an iPad 13" set is then required for every locale).
    public static func run(images: [StoreImage], listing: [String: LocaleListing], primaryLocale: String,
                           iPad: Bool? = nil, linter: ListingLinter = ListingLinter(), appPath: String? = nil) -> PreflightReport {
        var issues: [PreflightIssue] = []
        var sets: [String: StoreScreenshotSet] = [:]
        var setOrder: [String] = []
        var other: [StoreImage] = []
        var foldersPerSet: [String: Set<String>] = [:]

        for img in images {
            let scope = "\(img.locale)/\(img.deviceFolder)/\(img.fileName)"
            guard let size = img.size else { issues.append(PreflightIssue(.error, scope, "Not a readable PNG or JPEG.")); continue }
            guard let cls = ScreenshotSpec.classes(accepting: size).first else { other.append(img); continue }
            if img.hasAlpha { issues.append(PreflightIssue(.error, scope, "Has an alpha channel. App Store Connect rejects transparency; flatten it (store_frame output has none).")) }
            let key = img.locale + "|" + cls.ascDisplayType
            if sets[key] == nil {
                sets[key] = StoreScreenshotSet(locale: img.locale, classID: cls.id, displayType: cls.ascDisplayType, files: [])
                setOrder.append(key)
            }
            sets[key]?.files.append(img.path)
            foldersPerSet[key, default: []].insert(img.deviceFolder)
        }
        for img in other where img.size != nil && isAppleFolder(img.deviceFolder) {
            issues.append(PreflightIssue(.error, "\(img.locale)/\(img.deviceFolder)/\(img.fileName)",
                                         "\(img.size?.label ?? "?") fits no App Store screenshot size. Capture on a supported simulator or frame it with store_frame."))
        }

        let ordered = setOrder.compactMap { sets[$0] }
        for key in setOrder {
            guard let s = sets[key] else { continue }
            let scope = "\(s.locale) \(s.displayType)"
            if s.files.count > ScreenshotSpec.maxPerSet {
                issues.append(PreflightIssue(.error, scope, "\(s.files.count) screenshots; App Store Connect takes at most \(ScreenshotSpec.maxPerSet) per set. Remove \(s.files.count - ScreenshotSpec.maxPerSet)."))
            }
            if let folders = foldersPerSet[key], folders.count > 1 {
                issues.append(PreflightIssue(.warning, scope, "Folders \(folders.sorted().joined(separator: " and ")) both fill this set; their shots are combined. Keep one device per size."))
            }
        }

        if ordered.isEmpty && listing.isEmpty {
            issues.append(PreflightIssue(.error, "store", "Nothing to upload: no screenshots and no listing text under .joiner/store."))
        }

        // Required sizes per locale.
        let locales = Set(ordered.map(\.locale))
        let wantsIPad = iPad ?? ordered.contains { item in ScreenshotSpec.all.first(where: { $0.id == item.classID })?.family == .ipad }
        for loc in locales.sorted() {
            let classes = Set(ordered.filter { $0.locale == loc }.map(\.classID))
            let families = Set(classes.compactMap { id in ScreenshotSpec.all.first { $0.id == id }?.family })
            if !families.contains(.iphone) {
                issues.append(PreflightIssue(.error, loc, "No iPhone screenshots. Add a 6.9\" or 6.3\" iPhone set."))
            } else {
                for c in ScreenshotSpec.all where c.required && c.family == .iphone && !classes.contains(c.id) {
                    let larger = classes.contains("iphone-6.9")
                    issues.append(PreflightIssue(larger ? .info : .warning, loc,
                                                 "No \(c.label) set." + (larger ? " App Store Connect scales the 6.9\" set down for it." : " \(c.note)")))
                }
            }
            if wantsIPad && !classes.contains("ipad-13") {
                issues.append(PreflightIssue(.error, loc, "No iPad 13\" set. It is required when the app runs on iPad."))
            }
        }

        // Listing text.
        if !listing.isEmpty {
            let report = linter.lint(ListingDraft(primaryLocale: listing[primaryLocale] == nil ? (listing.keys.sorted().first ?? primaryLocale) : primaryLocale,
                                                  locales: listing))
            for i in report.issues where i.severity != .info {
                issues.append(PreflightIssue(i.severity == .error ? .error : .warning, "\(i.locale) \(i.field)", i.message + (i.fix.map { " Fix: \($0)" } ?? "")))
            }
            for loc in locales.sorted() where listing[loc] == nil {
                issues.append(PreflightIssue(.warning, loc, "Screenshots but no listing text for \(loc). Add it to listing.json or the upload skips text for it."))
            }
            for loc in listing.keys.sorted() where !locales.contains(loc) && !ordered.isEmpty {
                issues.append(PreflightIssue(.info, loc, "Listing text but no screenshots for \(loc). The App Store shows the primary locale's screenshots."))
            }
        } else {
            issues.append(PreflightIssue(.warning, "listing", "No listing.json. Only screenshots will be uploaded."))
        }
        if let appPath { issues += privacyManifestIssues(appPath: appPath) }
        return PreflightReport(sets: ordered, otherImages: other, issues: issues, listingLocales: listing.keys.sorted())
    }

    /// Scans `<root>/.joiner/store` and runs the checks against listing.json.
    /// With `appPath` (the built .app), the privacy manifests are checked too.
    public static func run(root: String, iPad: Bool? = nil, appPath: String? = nil) -> PreflightReport {
        run(images: scan(storeDirectory: StoreProjectFiles.directory(root)), listing: StoreProjectFiles.readListing(root: root),
            primaryLocale: StoreProjectFiles.primaryLocale(root: root), iPad: iPad, appPath: appPath)
    }

    // MARK: Privacy manifests

    /// Required-reason API categories, with byte patterns that show up in a binary that calls them.
    /// A hit means "check", not "violation": the patterns also occur in unrelated strings.
    static let requiredReasonMarkers: [(category: String, label: String, markers: [String])] = [
        ("NSPrivacyAccessedAPICategoryUserDefaults", "UserDefaults", ["NSUserDefaults"]),
        ("NSPrivacyAccessedAPICategoryFileTimestamp", "file timestamps", ["NSFileCreationDate", "NSFileModificationDate", "getattrlist", "fstat"]),
        ("NSPrivacyAccessedAPICategorySystemBootTime", "system boot time", ["systemUptime", "mach_absolute_time"]),
        ("NSPrivacyAccessedAPICategoryDiskSpace", "disk space", ["NSFileSystemFreeSize", "volumeAvailableCapacity", "statfs"]),
    ]

    /// Checks the built app for `PrivacyInfo.xcprivacy`, in the app itself and in every embedded framework
    /// (App Store Connect warns about both after upload), and flags required-reason API use in the main
    /// binary that the app's manifest doesn't declare.
    public static func privacyManifestIssues(appPath: String) -> [PreflightIssue] {
        let fm = FileManager.default
        let appName = (appPath as NSString).lastPathComponent
        guard fm.fileExists(atPath: appPath) else { return [PreflightIssue(.warning, "privacy", "\(appPath) does not exist, so privacy manifests were not checked.")] }
        var issues: [PreflightIssue] = []
        let appManifest = appPath + "/PrivacyInfo.xcprivacy"
        let hasAppManifest = fm.fileExists(atPath: appManifest)
        if !hasAppManifest {
            issues.append(PreflightIssue(.warning, "privacy \(appName)", "No PrivacyInfo.xcprivacy in the app. Add one (even an empty declaration) so required-reason API use and tracking are stated."))
        }
        let frameworksDir = appPath + "/Frameworks"
        for f in ((try? fm.contentsOfDirectory(atPath: frameworksDir)) ?? []).sorted() where f.hasSuffix(".framework") {
            let dir = frameworksDir + "/" + f
            // iOS frameworks are flat; a versioned bundle keeps resources under Resources/.
            if !fm.fileExists(atPath: dir + "/PrivacyInfo.xcprivacy"), !fm.fileExists(atPath: dir + "/Resources/PrivacyInfo.xcprivacy") {
                issues.append(PreflightIssue(.warning, "privacy \(f)", "No PrivacyInfo.xcprivacy in the embedded framework. Third-party SDKs on Apple's list must ship one; update the SDK or ask its vendor."))
            }
        }
        // Declared categories from the app's manifest.
        var declared = Set<String>()
        if hasAppManifest, let d = NSDictionary(contentsOfFile: appManifest) {
            for t in (d["NSPrivacyAccessedAPITypes"] as? [[String: Any]]) ?? [] {
                if let c = t["NSPrivacyAccessedAPIType"] as? String { declared.insert(c) }
            }
        } else if hasAppManifest {
            issues.append(PreflightIssue(.error, "privacy \(appName)", "PrivacyInfo.xcprivacy is not a readable property list."))
        }
        if let exe = (NSDictionary(contentsOfFile: appPath + "/Info.plist")?["CFBundleExecutable"] as? String),
           let binary = try? Data(contentsOf: URL(fileURLWithPath: appPath + "/" + exe), options: .mappedIfSafe) {
            for r in requiredReasonMarkers where !declared.contains(r.category) {
                if r.markers.contains(where: { binary.range(of: Data($0.utf8)) != nil }) {
                    issues.append(PreflightIssue(.warning, "privacy \(appName)",
                                                 "The app binary seems to use \(r.label) APIs but PrivacyInfo.xcprivacy doesn't declare \(r.category). If it does call them, add the category with an approved reason."))
                }
            }
        }
        return issues
    }
}
