import Foundation

/// Pulls what is live on the App Store into `<project>/.joiner/store`, so the Store screen starts from
/// the real listing: name, subtitle, keywords and the rest per locale into listing.json, and every
/// screenshot set into `<locale>/<class id>/NN.png` (the folders store_preflight and store_upload read).
public enum StoreImport {
    public struct Result: Sendable, Equatable {
        public var appName: String
        public var appID: String
        public var version: String
        public var locales: [String]
        public var screenshots: Int
        /// Screenshots Apple hasn't finished processing, or whose download failed.
        public var skipped: Int
        /// The same screenshots by name (`en-US/iphone-6.9/b.png (not processed yet)`), and sets left untouched.
        public var skippedFiles: [String] = []
    }

    /// The live version when there is one (what people see on the App Store), else the newest.
    static func pickVersion(_ versions: [ASCVersion]) -> ASCVersion? {
        let live: Set<String> = ["READY_FOR_SALE", "READY_FOR_DISTRIBUTION"]
        return versions.first { live.contains($0.state) } ?? versions.first
    }

    /// Folder for a display type: the screenshot class id when JoinerCode knows the class
    /// (`iphone-6.9`, `ipad-13`), else the display type itself in lower case.
    static func folder(for displayType: String) -> String {
        ScreenshotSpec.all.first { $0.ascDisplayType == displayType }?.id ?? displayType.lowercased()
    }

    public static func run(asc: AppStoreConnect, appID: String, root: String) async throws -> Result {
        let app = try await asc.app(id: appID)
        guard let version = pickVersion(try await asc.versions(appID: appID)) else {
            throw AppDevError.invalid("\(app.name) has no App Store versions yet, so there is nothing to import.")
        }
        let vlocs = try await asc.versionLocalizations(versionID: version.id)
        let infoID = try await asc.appInfos(appID: appID).first?.id
        var infoLocs: [ASCInfoLocalization] = []
        if let infoID { infoLocs = try await asc.infoLocalizations(appInfoID: infoID) }

        var listing = StoreProjectFiles.readListing(root: root)
        var saved = 0, skipped = 0
        var skippedFiles: [String] = []
        let base = StoreProjectFiles.directory(root)
        // Downloads land here first; a folder is only touched once every download for it has succeeded.
        let staging = FileManager.default.temporaryDirectory.appending(path: "joiner-import-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        for v in vlocs {
            // The locale comes from the server and becomes a folder name.
            guard SafeInput.isValidLocale(v.locale) else { skippedFiles.append("\(v.locale) (not a usable locale code)"); continue }
            let info = infoLocs.first { $0.locale == v.locale }
            listing[v.locale] = LocaleListing(name: info?.name ?? "", subtitle: info?.subtitle ?? "", keywords: v.keywords ?? "",
                                              promotionalText: v.promotionalText ?? "", description: v.description ?? "",
                                              whatsNew: v.whatsNew ?? "")
            for set in try await asc.screenshotSets(localizationID: v.id) {
                let shots = try await asc.screenshots(setID: set.id)
                guard !shots.isEmpty else { continue }
                let folderName = folder(for: set.displayType)
                let dir = "\(base)/\(v.locale)/\(folderName)"
                let label = "\(v.locale)/\(folderName)"
                let setStage = staging.appending(path: UUID().uuidString)
                try FileManager.default.createDirectory(at: setStage, withIntermediateDirectories: true)
                let asc = asc
                let outcomes = try await boundedMap(Array(shots.enumerated()), limit: 4) { _, pair -> ShotOutcome in
                    let (i, s) = pair
                    guard let url = s.imageURL else { return .notReady("\(label)/\(s.fileName) (not processed yet)") }
                    do {
                        let data = try await asc.download(url)
                        let name = String(format: "%02d.png", i + 1)
                        try data.write(to: setStage.appending(path: name))
                        return .saved(name)
                    } catch { return .failed("\(label)/\(s.fileName) (download failed: \(error))") }
                }
                var names: [String] = [], failedHere = false
                for o in outcomes {
                    switch o {
                    case let .saved(n): names.append(n)
                    case let .notReady(m): skippedFiles.append(m); skipped += 1
                    case let .failed(m): skippedFiles.append(m); skipped += 1; failedHere = true
                    }
                }
                if failedHere {
                    // Keep what the folder had; a half-downloaded replacement is worse than the old set.
                    skippedFiles.append("\(label): left as it was because a download failed")
                    continue
                }
                // Replace the folder's PNGs so a re-import mirrors the App Store's order exactly.
                try clearPNGs(in: dir)
                try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
                for n in names {
                    try FileManager.default.moveItem(at: setStage.appending(path: n), to: URL(fileURLWithPath: dir + "/" + n))
                    saved += 1
                }
            }
        }
        try StoreProjectFiles.write(try StoreProjectFiles.listingJSON(listing), to: StoreProjectFiles.listingPath(root))
        var config = StoreProjectFiles.readConfig(root: root)
        config.ascAppId = appID
        if config.primaryLocale == nil { config.primaryLocale = app.primaryLocale }
        try StoreProjectFiles.writeConfig(config, root: root)
        return Result(appName: app.name, appID: appID, version: version.versionString,
                      locales: vlocs.map(\.locale).filter(SafeInput.isValidLocale).sorted(), screenshots: saved,
                      skipped: skipped, skippedFiles: skippedFiles)
    }

    private enum ShotOutcome: Sendable { case saved(String), notReady(String), failed(String) }

    private static func clearPNGs(in dir: String) throws {
        let fm = FileManager.default
        for f in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] where f.lowercased().hasSuffix(".png") {
            try fm.removeItem(atPath: dir + "/" + f)
        }
    }

    // MARK: Finding the app

    /// Bundle ids the project declares: `PRODUCT_BUNDLE_IDENTIFIER` in project.yml or an Xcode project,
    /// at the root or one folder down. Test, extension and templated ids are left out; shortest first,
    /// which is the app itself when extensions share its prefix.
    public static func bundleIDs(root: String) -> [String] {
        let fm = FileManager.default
        var folders = [root]
        for sub in (try? fm.contentsOfDirectory(atPath: root)) ?? [] where !sub.hasPrefix(".") {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: root + "/" + sub, isDirectory: &isDir), isDir.boolValue { folders.append(root + "/" + sub) }
        }
        var files: [String] = []
        for f in folders {
            if fm.fileExists(atPath: f + "/project.yml") { files.append(f + "/project.yml") }
            for p in (try? fm.contentsOfDirectory(atPath: f)) ?? [] where p.hasSuffix(".xcodeproj") {
                files.append("\(f)/\(p)/project.pbxproj")
            }
        }
        let pattern = try? NSRegularExpression(pattern: #"PRODUCT_BUNDLE_IDENTIFIER\s*[:=]\s*"?([A-Za-z0-9.\-]+)"?"#)
        var ids = Set<String>()
        for f in files {
            guard let text = try? String(contentsOfFile: f, encoding: .utf8), let pattern else { continue }
            for m in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard let r = Range(m.range(at: 1), in: text) else { continue }
                let id = String(text[r])
                let lower = id.lowercased()
                if lower.contains("test") || lower.hasSuffix(".widget") || lower.contains("extension") { continue }
                ids.insert(id)
            }
        }
        return ids.sorted { $0.count != $1.count ? $0.count < $1.count : $0 < $1 }
    }

    /// The App Store Connect app for a project: config.json's app id, else the capture plan's bundle id,
    /// else a bundle id from the project files, matched against the account's apps.
    public static func resolveApp(asc: AppStoreConnect, root: String) async throws -> ASCApp {
        if let id = StoreProjectFiles.readConfig(root: root).ascAppId, !id.isEmpty { return try await asc.app(id: id) }
        let apps = try await asc.listApps()
        let wanted = [StoreProjectFiles.readPlan(root: root)?.bundleID].compactMap { $0 } + bundleIDs(root: root)
        for b in wanted { if let app = apps.first(where: { $0.bundleID == b }) { return app } }
        let list = apps.map { "\($0.name) (\($0.bundleID), id \($0.id))" }.joined(separator: "; ")
        throw AppDevError.invalid("Couldn't tell which App Store app this project is"
            + (wanted.isEmpty ? "" : " (looked for " + wanted.joined(separator: ", ") + ")")
            + ". Pass appId. Apps in this account: " + (list.isEmpty ? "none" : list))
    }
}
