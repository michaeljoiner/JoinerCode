import Foundation
import JoinerAppDev
import JoinerProcess
import JoinerProtocol
import JoinerSystem

/// Store files, pre-flight, uploads and the TestFlight pipeline.
extension JoinerToolRouter {
    func dispatchStore(name: String, args a: ToolArgs, session: SessionID?) async throws -> ToolOutput? {
        switch name {
        case "store_captions_write": return try storeCaptionsWrite(a, session)
        case "store_listing_write": return try storeListingWrite(a, session)
        case "store_import": return try await storeImport(a, session)
        case "store_preflight": return try storePreflight(a, session)
        case "store_upload": return try await storeUpload(a, session)
        case "store_credentials": return try await storeCredentials(a, session)
        case "testflight_ship": return try await testflightShip(a, session)
        case "testflight_wait": return try await testflightWait(a, session)
        default: return nil
        }
    }

    /// Project root for the TestFlight tools, where `project` is the .xcodeproj path (not the folder).
    func storeRoot(_ a: ToolArgs, _ session: SessionID?) throws -> String {
        if let r = try a.optString("root"), !r.isEmpty { return (r as NSString).expandingTildeInPath }
        if let p = try a.optString("project"), p.hasSuffix(".xcodeproj") || p.hasSuffix(".xcworkspace") {
            return projectRoot(session) ?? ((p as NSString).expandingTildeInPath as NSString).deletingLastPathComponent
        }
        return try appDevRoot(a, session)
    }

    // MARK: Store files

    func storeImport(_ a: ToolArgs, _ session: SessionID?) async throws -> ToolOutput {
        let root = try appDevRoot(a, session)
        let asc = try ascClient()
        let appID: String
        if let id = try a.optString("appId"), !id.isEmpty { appID = id }
        else { appID = try await StoreImport.resolveApp(asc: asc, root: root).id }
        let r = try await StoreImport.run(asc: asc, appID: appID, root: root)
        var s = "Imported \(r.appName) \(r.version) from the App Store: \(r.screenshots) screenshot\(r.screenshots == 1 ? "" : "s")"
            + " and the listing for \(r.locales.joined(separator: ", ")), into \(StoreProjectFiles.directory(root))."
        if r.skipped > 0 { s += " Skipped \(r.skipped) that Apple hasn't finished processing or that failed to download." }
        if !r.skippedFiles.isEmpty {
            s += "\nNot imported:\n" + r.skippedFiles.prefix(30).map { "- " + $0 }.joined(separator: "\n")
            if r.skippedFiles.count > 30 { s += "\n- ... \(r.skippedFiles.count - 30) more" }
        }
        return .text(s)
    }

    func storeCaptionsWrite(_ a: ToolArgs, _ session: SessionID?) throws -> ToolOutput {
        let root = try appDevRoot(a, session)
        let locale = try a.optString("locale") ?? StoreProjectFiles.primaryLocale(root: root)
        let captions = try a.stringArray("captions").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        try StoreProjectFiles.writeCaptions(captions, locale: locale, root: root)
        if captions.isEmpty { return .text("Removed the captions for \(locale) from \(StoreProjectFiles.captionsPath(root)).") }
        let long = captions.enumerated().filter { $0.element.count > 40 }.map { "#\($0.offset + 1)" }
        return .text("Saved \(captions.count) captions for \(locale) to \(StoreProjectFiles.captionsPath(root))."
                     + (long.isEmpty ? "" : " Captions \(long.joined(separator: ", ")) are over 40 characters and may shrink in store_frame."))
    }

    func storeListingWrite(_ a: ToolArgs, _ session: SessionID?) throws -> ToolOutput {
        let root = try appDevRoot(a, session)
        let locale = try a.optString("locale") ?? StoreProjectFiles.primaryLocale(root: root)
        let patch = ListingPatch(name: try a.optString("name"), subtitle: try a.optString("subtitle"), keywords: try a.optString("keywords"),
                                 promotionalText: try a.optString("promotionalText"), description: try a.optString("description"),
                                 whatsNew: try a.optString("whatsNew"))
        guard !patch.isEmpty else {
            throw ToolError("Nothing to save: pass at least one of name, subtitle, keywords, promotionalText, description, whatsNew.")
        }
        let saved = try StoreProjectFiles.writeListing(patch, locale: locale, root: root)
        let report = ListingLinter().lint(ListingDraft(primaryLocale: locale, locales: [locale: saved]))
        var lines = ["Saved \(patch.changedFields.joined(separator: ", ")) for \(locale) to \(StoreProjectFiles.listingPath(root)). The live listing is unchanged."]
        for i in report.issues.sorted(by: { $0.severity > $1.severity }).prefix(8) where i.severity != .info {
            lines.append("\(i.severity.rawValue) [\(i.field)/\(i.rule)]: \(i.message)")
        }
        return .text(lines.joined(separator: "\n"))
    }

    func storePreflight(_ a: ToolArgs, _ session: SessionID?) throws -> ToolOutput {
        let root = try appDevRoot(a, session)
        let report = StorePreflight.run(root: root, iPad: try a.optBool("ipad"), appPath: try builtAppPath(a))
        return .result(report.isReady, report.text)
    }

    /// The built .app to check privacy manifests in (`appPath`, as xcode_build reports it), when given.
    func builtAppPath(_ a: ToolArgs) throws -> String? {
        guard let p = try a.optString("appPath"), !p.isEmpty else { return nil }
        let path = (p as NSString).expandingTildeInPath
        guard FileManager.default.fileExists(atPath: path) else { throw ToolError("No app at \(path). Pass the App path xcode_build reported.") }
        return path
    }

    // MARK: Upload

    func playPublisher() throws -> GooglePlayPublisher {
        guard let account = try playCredentials.load() else {
            throw ToolError("Google Play is not set up. Add the service account JSON key in Settings › App Store Connect (Google Play section), then retry.")
        }
        return GooglePlayPublisher(account: account, http: http)
    }

    func storeUpload(_ a: ToolArgs, _ session: SessionID?) async throws -> ToolOutput {
        guard try a.requiredBool("confirm") else {
            return .fail("store_upload changes the store listing. Run store_preflight and listing_preview, get the user's approval, then call again with confirm true.")
        }
        let root = try appDevRoot(a, session)
        let platform = try a.optString("platform") ?? "ios"
        var config = StoreProjectFiles.readConfig(root: root)
        let only = try a.stringArray("locales")
        let metadata = try a.bool("metadata", default: true), shots = try a.bool("screenshots", default: true)

        let report = StorePreflight.run(root: root, iPad: try a.optBool("ipad"), appPath: try builtAppPath(a))
        var listing = StoreProjectFiles.readListing(root: root)
        if !only.isEmpty { listing = listing.filter { only.contains($0.key) } }

        switch platform {
        case "ios":
            guard let creds = try credentials.load() else { throw ToolError(Self.ascNotConfigured) }
            guard report.isReady else { return .fail("Pre-flight found errors; nothing was uploaded.\n" + report.text) }
            guard let appID = try a.optString("appId") ?? config.ascAppId, !appID.isEmpty else {
                throw ToolError("Pass appId (from asc_apps). It is remembered in .joiner/store/config.json afterwards.")
            }
            if config.ascAppId != appID { config.ascAppId = appID; try? StoreProjectFiles.writeConfig(config, root: root) }
            let asc = AppStoreConnect(credentials: creds, http: http)
            let sets = report.sets.filter { only.isEmpty || only.contains($0.locale) }
            let uploader = StoreUploader(asc: asc)
            let result = try await uploader.upload(sets: shots ? sets : [], listing: metadata ? listing : [:],
                                                   options: .init(appID: appID, metadata: metadata, screenshots: shots, locales: only.isEmpty ? nil : only))
            return .result(result.ok, result.text)
        case "android":
            let publisher = try playPublisher()
            guard let package = try a.optString("package") ?? config.playPackage, !package.isEmpty else {
                throw ToolError("Pass package (the Android application id). It is remembered in .joiner/store/config.json afterwards.")
            }
            if config.playPackage != package { config.playPackage = package; try? StoreProjectFiles.writeConfig(config, root: root) }
            var slots = PlayStoreUpload.imageSlots(StorePreflight.scan(storeDirectory: StoreProjectFiles.directory(root)))
            if !only.isEmpty { slots = slots.filter { only.contains($0.key) } }
            if !shots { slots = [:] }
            let problems = PlayStoreUpload.problems(slots)
            guard problems.isEmpty else { return .fail("Pre-flight found errors; nothing was uploaded.\n- " + problems.joined(separator: "\n- ")) }
            guard !slots.isEmpty || (metadata && !listing.isEmpty) else { return .fail("Nothing to upload: no Android screenshots or listing text under .joiner/store.") }
            let lines = try await PlayStoreUpload.run(publisher: publisher, package: package, listing: metadata ? listing : [:], slots: slots)
            return .text("Google Play listing updated for \(package):\n" + lines.map { "- " + $0 }.joined(separator: "\n"))
        default:
            throw ToolError("Argument 'platform' must be ios or android.")
        }
    }

    // MARK: TestFlight

    func testflightShip(_ a: ToolArgs, _ session: SessionID?) async throws -> ToolOutput {
        guard try a.requiredBool("confirm") else {
            return .fail("testflight_ship archives the app and uploads a build to App Store Connect. Call again with confirm true when the user wants that.")
        }
        guard let creds = try credentials.load() else { throw ToolError(Self.ascNotConfigured) }
        let root = try storeRoot(a, session)
        var config = StoreProjectFiles.readConfig(root: root)
        guard let appID = try a.optString("appId") ?? config.ascAppId, !appID.isEmpty else { throw ToolError("Pass appId (from asc_apps).") }
        let groups = try a.has("groups") ? a.stringArray("groups") : (config.betaGroups ?? [])
        let givenScheme = try a.optString("scheme")
        let scheme = givenScheme ?? config.scheme
        if config.ascAppId != appID || (givenScheme != nil && givenScheme != config.scheme) {
            config.ascAppId = appID
            if let givenScheme { config.scheme = givenScheme }
            try? StoreProjectFiles.writeConfig(config, root: root)
        }
        let log = ProgressLog()
        let asc = AppStoreConnect(credentials: creds, http: http)

        var ipa: String
        var info: ArchiveInfo
        if let given = try a.optString("ipaPath") {
            ipa = (given as NSString).expandingTildeInPath
            guard FileManager.default.fileExists(atPath: ipa) else { throw ToolError("No .ipa at \(ipa).") }
            guard let short = try a.optString("shortVersion"), let build = try a.optString("buildVersion") else {
                throw ToolError("With ipaPath, also pass shortVersion and buildVersion (CFBundleShortVersionString and CFBundleVersion).")
            }
            info = ArchiveInfo(bundleID: "", shortVersion: short, buildVersion: build, schemeName: nil, teamID: nil)
        } else {
            guard let scheme else { throw ToolError("Pass scheme (see xcode_schemes).") }
            let ref: XcodeProjectRef
            if let p = try a.optString("project"), p.hasSuffix(".xcodeproj") || p.hasSuffix(".xcworkspace") { ref = try resolveProject(a, session) }
            else if let found = Self.findXcodeProject(in: root) { ref = found }
            else { throw ToolError("No .xcworkspace or .xcodeproj found in \(root) or its subfolders. Pass project.") }
            let configuration = try a.optString("configuration") ?? "Release"
            let dir = root + "/build/testflight"
            let archivePath = dir + "/\(GoldenDevice.sanitize(scheme)).xcarchive", exportPath = dir + "/export"
            try? FileManager.default.removeItem(atPath: archivePath)
            try? FileManager.default.removeItem(atPath: exportPath)
            let teamID = try a.optString("teamID") ?? config.teamID
            let plist = dir + "/ExportOptions.plist"
            try ExportOptions(destination: .export, teamID: teamID,
                              testFlightInternalTestingOnly: try a.bool("internalOnly", default: false)).write(to: plist)
            let auth = try XcodeAuthKey.temporary(creds)
            defer { auth.remove() }
            let xb = XcodeBuild(runner: runner)
            let ticket: HeavyJobTicket
            switch try await takeHeavySlot(kind: .xcodebuild, command: "xcodebuild archive \(scheme)", session: session, args: a, tool: "testflight_ship") {
            case .held(let t): ticket = t
            case .notYet(let out): return out
            }
            let failure: ToolOutput?
            do {
                failure = try await { () async throws -> ToolOutput? in
                    let arch = try await xb.archiveForDistribution(ref: ref, scheme: scheme, configuration: configuration, archivePath: archivePath, auth: auth)
                    guard arch.summary.succeeded else { return .fail("Archive failed.\n" + Self.formatBuild(arch, verb: "archive", maxDiagnostics: 20)) }
                    log.add("Archived \(scheme) (\(configuration)).")
                    let exp = try await xb.export(archivePath: archivePath, exportPath: exportPath, optionsPlist: plist, auth: auth)
                    guard exp.summary.succeeded, exp.appPath != nil else { return .fail("Export failed.\n" + Self.formatBuild(exp, verb: "export", maxDiagnostics: 20)) }
                    log.add("Exported an app-store-connect .ipa.")
                    return nil
                }()
            } catch {
                await admission.release(ticket)
                throw error
            }
            await admission.release(ticket)
            if let failure { return failure }
            guard let found = XcodeBuild.findIPA(exportPath: exportPath) else { throw ToolError("Export finished but no .ipa is in \(exportPath).") }
            ipa = found
            info = try ArchiveInfo.read(archivePath: archivePath)
        }

        let upload = try await asc.createBuildUpload(appID: appID, shortVersion: info.shortVersion, buildVersion: info.buildVersion)
        _ = try await asc.uploadBuildFile(uploadID: upload.id, fileURL: URL(fileURLWithPath: ipa))
        log.add("Uploaded \((ipa as NSString).lastPathComponent) as version \(info.shortVersion) (\(info.buildVersion)). Upload id \(upload.id).")

        guard try a.bool("wait", default: true) else {
            return .text(log.text + "\nProcessing takes 5 to 30 minutes. Call testflight_wait with uploadId \(upload.id), buildVersion \(info.buildVersion) and shortVersion \(info.shortVersion).")
        }
        return try await watchAndDistribute(asc: asc, appID: appID, uploadID: upload.id, info: info, groups: groups,
                                            whatToTest: try a.optString("whatToTest"), minutes: try a.int("timeoutMinutes", default: 90), log: log)
    }

    func testflightWait(_ a: ToolArgs, _ session: SessionID?) async throws -> ToolOutput {
        guard let creds = try credentials.load() else { throw ToolError(Self.ascNotConfigured) }
        let root = try storeRoot(a, session)
        let config = StoreProjectFiles.readConfig(root: root)
        guard let appID = try a.optString("appId") ?? config.ascAppId, !appID.isEmpty else { throw ToolError("Pass appId (from asc_apps).") }
        let groups = try a.has("groups") ? a.stringArray("groups") : (config.betaGroups ?? [])
        let info = ArchiveInfo(bundleID: "", shortVersion: try a.string("shortVersion"), buildVersion: try a.string("buildVersion"), schemeName: nil, teamID: nil)
        return try await watchAndDistribute(asc: AppStoreConnect(credentials: creds, http: http), appID: appID, uploadID: try a.optString("uploadId"),
                                            info: info, groups: groups, whatToTest: try a.optString("whatToTest"),
                                            minutes: try a.int("timeoutMinutes", default: 90), log: ProgressLog())
    }

    func watchAndDistribute(asc: AppStoreConnect, appID: String, uploadID: String?, info: ArchiveInfo, groups: [String],
                            whatToTest: String?, minutes: Int, log: ProgressLog) async throws -> ToolOutput {
        var watcher = BuildProcessingWatcher(asc: asc)
        watcher.deadline = TimeInterval(max(1, minutes) * 60)
        let outcome = try await watcher.wait(appID: appID, uploadID: uploadID, buildVersion: info.buildVersion,
                                             shortVersion: info.shortVersion.isEmpty ? nil : info.shortVersion) { log.add($0) }
        log.add(outcome.message)
        guard let build = outcome.build, outcome.ok else {
            TestFlightNotice.post(title: "TestFlight build did not finish", body: outcome.message)
            return .result(false, log.text)
        }
        let version = info.shortVersion.isEmpty ? info.buildVersion : "\(info.shortVersion) (\(info.buildVersion))"
        TestFlightNotice.post(title: "TestFlight build processed", body: "Version \(version) finished processing on App Store Connect.")
        let d = await TestFlightDistributor.distribute(asc: asc, appID: appID, buildID: build.id, groups: groups, whatToTest: whatToTest)
        d.lines.forEach { log.add($0) }
        if !d.failures.isEmpty { log.add("Problems:"); d.failures.forEach { log.add("- " + $0) } }
        if groups.isEmpty { log.add("No beta groups given. Add testers with asc_testflight_add (build id \(build.id)).") }
        return .result(d.failures.isEmpty, log.text)
    }
}

/// A native notification when a TestFlight build finishes processing, so the user doesn't have to
/// watch the agent. Posts through `osascript` like the daemon's other system notifications; tests
/// replace `handler` to capture it.
enum TestFlightNotice {
    nonisolated(unsafe) static var handler: (@Sendable (_ title: String, _ body: String) -> Void)? = nil

    static func post(title: String, body: String) {
        if let handler { handler(title, body); return }
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        func esc(_ s: String) -> String { s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") }
        let spec = ChildProcessSpec(executable: "/usr/bin/osascript",
                                    arguments: ["-e", "display notification \"\(esc(body))\" with title \"\(esc(title))\""],
                                    timeout: .seconds(15), collectOutput: false)
        Task.detached { _ = await ChildProcess.run(spec) }
    }
}

/// Collects progress lines from a `@Sendable` callback.
final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func add(_ s: String) { lock.lock(); lines.append(s); lock.unlock() }
    var text: String { lock.lock(); defer { lock.unlock() }; return lines.joined(separator: "\n") }
}

// MARK: Credentials (Settings › App Store Connect)

extension JoinerToolRouter {
    /// Used by the Mac app's settings page only (it is not in the agent tool catalog). Secrets never travel
    /// through the call: the app passes the path of the .p8 or service account file and this side reads it.
    /// Actions: status, save_asc, delete_asc, test_asc, save_play, delete_play, test_play.
    func storeCredentials(_ a: ToolArgs, _ session: SessionID?) async throws -> ToolOutput {
        let action = try a.string("action")
        switch action {
        case "status":
            var obj: [String: Any] = [:]
            if let c = try? credentials.load() {
                obj["asc"] = ["keyID": c.keyID, "issuerID": c.issuerID ?? ""] as [String: Any]
            }
            if let p = try? playCredentials.load() { obj["play"] = ["email": p.clientEmail] }
            obj["standardKeys"] = KeychainASCCredentialStore.standardKeyFiles().map { ["keyID": $0.keyID, "path": $0.path] }
            let data = (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])) ?? Data("{}".utf8)
            return .text(String(decoding: data, as: UTF8.self))
        case "save_asc":
            let c = try KeychainASCCredentialStore.credentials(fromP8: try a.string("p8Path"), keyID: try a.string("keyID").trimmingCharacters(in: .whitespaces),
                                                               issuerID: try a.optString("issuerID")?.trimmingCharacters(in: .whitespaces))
            try credentials.save(c)
            return .text("Saved the key \(c.keyID) to the Keychain.")
        case "delete_asc":
            try credentials.delete()
            return .text("Removed the App Store Connect key from the Keychain.")
        case "test_asc":
            guard let c = try credentials.load() else { return .fail(Self.ascNotConfigured) }
            do {
                let apps = try await AppStoreConnect(credentials: c, http: http).firstApps(limit: 5)
                return .text("Connected with key \(c.keyID). " + (apps.isEmpty ? "No apps in the account yet." : "Apps: " + apps.map(\.name).joined(separator: ", ") + "."))
            } catch AppDevError.http(let status, _) where status == 401 || status == 403 {
                return .fail("App Store Connect refused the key (HTTP \(status)). Check the key ID and issuer ID, and that the key has App Manager access.")
            }
        case "save_play":
            let path = (try a.string("jsonPath") as NSString).expandingTildeInPath
            guard let data = FileManager.default.contents(atPath: path) else { throw ToolError("Cannot read \(path).") }
            let email: String
            do { email = try playCredentials.save(json: data) } catch AppDevError.invalid(let m) { throw ToolError(m) }
            return .text("Saved the service account \(email) to the Keychain.")
        case "delete_play":
            try playCredentials.delete()
            return .text("Removed the Google Play service account from the Keychain.")
        case "test_play":
            let publisher = try playPublisher()
            return .text(try await publisher.check(package: try a.optString("package")))
        default:
            throw ToolError("Unknown action \(action).")
        }
    }
}
