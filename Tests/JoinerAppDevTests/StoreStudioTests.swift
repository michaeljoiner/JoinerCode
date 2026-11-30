import CryptoKit
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import JoinerAppDev

/// HTTP fake that answers by method and path, and records every request.
final class RoutedHTTP: HTTPClient, @unchecked Sendable {
    typealias Handler = @Sendable (HTTPRequest) -> HTTPResponse?
    private let lock = NSLock()
    private(set) var requests: [HTTPRequest] = []
    var handler: Handler
    init(_ handler: @escaping Handler) { self.handler = handler }
    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        lock.withLock { requests.append(request) }
        return handler(request) ?? HTTPResponse(status: 404, body: Data(#"{"errors":[{"status":"404","code":"NOT_FOUND","title":"x","detail":"no route"}]}"#.utf8))
    }
    func matching(_ method: String, _ pathPart: String) -> [HTTPRequest] {
        lock.withLock { requests.filter { $0.method == method && $0.url.absoluteString.contains(pathPart) } }
    }
}

func png(_ w: Int, _ h: Int, alpha: Bool = false) -> Data {
    let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                        bitmapInfo: (alpha ? CGImageAlphaInfo.premultipliedLast : CGImageAlphaInfo.noneSkipLast).rawValue)!
    ctx.setFillColor(red: 0.1, green: 0.4, blue: 0.8, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
    let out = NSMutableData()
    let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
    CGImageDestinationFinalize(dest)
    return out as Data
}

func tempProject() throws -> String {
    let dir = NSTemporaryDirectory() + "joiner-store-\(UUID().uuidString)"
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    return dir
}

func put(_ data: Data, _ path: String) throws {
    try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try data.write(to: URL(fileURLWithPath: path))
}

@Suite struct StoreFilesTests {
    @Test func listingWritesMergePerLocaleAndRoundTrip() throws {
        let root = try tempProject()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try StoreProjectFiles.writeListing(ListingPatch(name: "Rest", subtitle: "On pace"), locale: "en-US", root: root)
        let merged = try StoreProjectFiles.writeListing(ListingPatch(keywords: "gym,timer"), locale: "en-US", root: root)
        #expect(merged.name == "Rest" && merged.keywords == "gym,timer")
        try StoreProjectFiles.writeListing(ListingPatch(name: "Pause"), locale: "de-DE", root: root)
        let all = StoreProjectFiles.readListing(root: root)
        #expect(all.keys.sorted() == ["de-DE", "en-US"] && all["en-US"]?.subtitle == "On pace")
        // The Store screen reads the same file as flat string maps.
        let raw = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: StoreProjectFiles.listingPath(root)))) as? [String: [String: String]])
        #expect(raw["en-US"]?["keywords"] == "gym,timer")
    }

    @Test func captionsReplaceOneLocaleAndEmptyRemoves() throws {
        let root = try tempProject()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try StoreProjectFiles.writeCaptions(["One", "Two"], locale: "en-US", root: root)
        try StoreProjectFiles.writeCaptions(["Eins"], locale: "de-DE", root: root)
        try StoreProjectFiles.writeCaptions([], locale: "de-DE", root: root)
        #expect(StoreProjectFiles.readCaptions(root: root) == ["en-US": ["One", "Two"]])
    }

    @Test func planRoundTrips() throws {
        let root = try tempProject()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let plan = try StoreCapturePlan.parse(#"{"bundleId":"com.x","devices":["iPhone 17 Pro Max"],"locales":["en-US"],"appearances":["light","dark"],"screens":[{"name":"home","deepLink":"app://home","settle":2}]}"#)
        try StoreProjectFiles.writePlan(plan, root: root)
        let back = try #require(StoreProjectFiles.readPlan(root: root))
        #expect(back.bundleID == "com.x" && back.devices == plan.devices && back.screens.first?.deepLink == "app://home")
        #expect(StoreProjectFiles.primaryLocale(root: root) == "en-US")
    }

    @Test func configKeepsFields() throws {
        let root = try tempProject()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try StoreProjectFiles.writeConfig(StoreProjectConfig(ascAppId: "123", scheme: "App", betaGroups: ["Team"]), root: root)
        let c = StoreProjectFiles.readConfig(root: root)
        #expect(c.ascAppId == "123" && c.scheme == "App" && c.betaGroups == ["Team"] && c.playPackage == nil)
    }
}

@Suite struct StorePreflightTests {
    func shots(_ root: String, locale: String = "en-US", folder: String = "iPhone 17 Pro Max", count: Int, size: (Int, Int) = (1320, 2868), alpha: Bool = false) throws {
        for i in 1...count { try put(png(size.0, size.1, alpha: alpha), "\(root)/.joiner/store/\(locale)/\(folder)/\(String(format: "%02d", i)).png") }
    }

    @Test func goodSetIsReadyAndMapsToDisplayType() throws {
        let root = try tempProject(); defer { try? FileManager.default.removeItem(atPath: root) }
        try shots(root, count: 3)
        try StoreProjectFiles.writeListing(ListingPatch(name: "Rest", subtitle: "On pace", keywords: "gym,timer", description: "Track every set."), locale: "en-US", root: root)
        let r = StorePreflight.run(root: root)
        #expect(r.sets.count == 1 && r.sets[0].displayType == "APP_IPHONE_67" && r.sets[0].files.count == 3)
        #expect(r.sets[0].files == r.sets[0].files.sorted())
        #expect(r.isReady, "\(r.text)")
    }

    @Test func tooManyScreenshotsIsAnError() throws {
        let root = try tempProject(); defer { try? FileManager.default.removeItem(atPath: root) }
        try shots(root, count: 11)
        let r = StorePreflight.run(root: root)
        #expect(!r.isReady && r.errors.contains { $0.message.contains("at most 10") })
    }

    @Test func alphaAndWrongSizeAreErrors() throws {
        let root = try tempProject(); defer { try? FileManager.default.removeItem(atPath: root) }
        try shots(root, count: 1, alpha: true)
        try shots(root, folder: "iPhone odd", count: 1, size: (1000, 2000))
        let r = StorePreflight.run(root: root)
        #expect(r.errors.contains { $0.message.contains("alpha") })
        #expect(r.errors.contains { $0.scope.contains("iPhone odd") })
    }

    @Test func noScreenshotsIsNotReady() throws {
        let root = try tempProject(); defer { try? FileManager.default.removeItem(atPath: root) }
        let r = StorePreflight.run(root: root)
        #expect(r.sets.isEmpty && r.text.contains("No App Store screenshots"))
    }

    @Test func listingErrorsBlock() throws {
        let root = try tempProject(); defer { try? FileManager.default.removeItem(atPath: root) }
        try shots(root, count: 2)
        try StoreProjectFiles.writeListing(ListingPatch(name: String(repeating: "N", count: 40), subtitle: "x", description: "d"), locale: "en-US", root: root)
        let r = StorePreflight.run(root: root)
        #expect(!r.isReady)
    }

    @Test func darkVariantsAreSkippedAndFramedWins() throws {
        let root = try tempProject(); defer { try? FileManager.default.removeItem(atPath: root) }
        let base = "\(root)/.joiner/store/en-US/iPhone 17 Pro Max"
        try put(png(1320, 2868), base + "/01.png"); try put(png(1320, 2868), base + "/01-dark.png")
        var imgs = StorePreflight.scan(storeDirectory: root + "/.joiner/store")
        #expect(imgs.map(\.fileName) == ["01.png"])
        try put(png(1320, 2868), base + "/framed/01.png")
        imgs = StorePreflight.scan(storeDirectory: root + "/.joiner/store")
        #expect(imgs.count == 1 && imgs[0].framed)
    }

    @Test func displayTypesAreAcceptedAscValues() {
        for c in ScreenshotSpec.all { #expect(ScreenshotSpec.ascDisplayTypes.contains(c.ascDisplayType), "\(c.ascDisplayType)") }
    }
}

@Suite struct StoreUploadFlowTests {
    static let key = P256.Signing.PrivateKey()
    let creds = ASCCredentials(keyID: "K", issuerID: "I", privateKeyPEM: key.pemRepresentation)

    static func res(_ type: String, _ id: String, _ attrs: String = "{}") -> String { #"{"id":"\#(id)","type":"\#(type)","attributes":\#(attrs)}"# }
    static func list(_ items: [String]) -> HTTPResponse { json(#"{"data":[\#(items.joined(separator: ","))]}"#) }

    /// A fake App Store Connect with one editable version, an en-US localization and one existing screenshot.
    func fake() -> RoutedHTTP {
        RoutedHTTP { r in
            let p = r.url.path
            switch (r.method, p) {
            case ("GET", "/v1/apps/42/appStoreVersions"): return Self.list([Self.res("appStoreVersions", "v1", #"{"versionString":"1.2","appStoreState":"PREPARE_FOR_SUBMISSION","platform":"IOS"}"#)])
            case ("GET", "/v1/appStoreVersions/v1/appStoreVersionLocalizations"): return Self.list([Self.res("appStoreVersionLocalizations", "vl1", #"{"locale":"en-US"}"#)])
            case ("GET", "/v1/apps/42/appInfos"): return Self.list([Self.res("appInfos", "ai1", #"{"appStoreState":"PREPARE_FOR_SUBMISSION"}"#)])
            case ("GET", "/v1/appInfos/ai1/appInfoLocalizations"): return Self.list([Self.res("appInfoLocalizations", "il1", #"{"locale":"en-US"}"#)])
            case ("PATCH", "/v1/appStoreVersionLocalizations/vl1"), ("PATCH", "/v1/appInfoLocalizations/il1"): return json("{}")
            case ("GET", "/v1/appStoreVersionLocalizations/vl1/appScreenshotSets"): return Self.list([])
            case ("POST", "/v1/appScreenshotSets"): return json(#"{"data":\#(Self.res("appScreenshotSets", "set1", #"{"screenshotDisplayType":"APP_IPHONE_67"}"#))}"#)
            case ("GET", "/v1/appScreenshotSets/set1/appScreenshots"):
                // First call lists a stale shot to delete; later calls report processing results.
                return Self.list([Self.res("appScreenshots", "s-new-1", #"{"fileName":"01.png","assetDeliveryState":{"state":"COMPLETE"}}"#),
                                  Self.res("appScreenshots", "s-new-2", #"{"fileName":"02.png","assetDeliveryState":{"state":"COMPLETE"}}"#)])
            case ("DELETE", _): return HTTPResponse(status: 204, body: Data())
            case ("POST", "/v1/appScreenshots"):
                let n = (try? JSONSerialization.jsonObject(with: r.body ?? Data()) as? [String: Any])
                let name = ((n?["data"] as? [String: Any])?["attributes"] as? [String: Any])?["fileName"] as? String ?? "?"
                let id = name.hasPrefix("01") ? "s-new-1" : "s-new-2"
                return json(#"{"data":{"id":"\#(id)","type":"appScreenshots","attributes":{"fileName":"\#(name)","uploadOperations":[{"method":"PUT","url":"https://upload.example/\#(id)","offset":0,"length":1,"requestHeaders":[{"name":"Content-Type","value":"image/png"}]}]}}}"#)
            case ("PUT", _): return HTTPResponse(status: 200, body: Data())
            case ("PATCH", _): return json("{}")
            default: return nil
            }
        }
    }

    @Test func uploadsTextThenScreenshotsInOrderWithMD5() async throws {
        let http = fake()
        let asc = AppStoreConnect(credentials: creds, http: http, sleep: { _ in })
        let files: [String: Data] = ["/a/01.png": Data([1]), "/a/02.png": Data([2])]
        let uploader = StoreUploader(asc: asc, readFile: { files[$0] ?? Data() }, sleep: { _ in })
        let set = StoreScreenshotSet(locale: "en-US", classID: "iphone-6.9", displayType: "APP_IPHONE_67", files: ["/a/01.png", "/a/02.png"])
        let listing = ["en-US": LocaleListing(name: "Rest", subtitle: "On pace", keywords: "gym", promotionalText: "", description: "Desc", whatsNew: "")]
        let result = try await uploader.upload(sets: [set], listing: listing, options: .init(appID: "42"))
        #expect(result.ok, "\(result.text)")
        #expect(result.screenshotsUploaded == 2)
        // Text: description and keywords to the version localization, name and subtitle to app info.
        let vloc = try #require(http.matching("PATCH", "/v1/appStoreVersionLocalizations/vl1").first)
        let attrs = (((try JSONSerialization.jsonObject(with: vloc.body ?? Data()) as? [String: Any])?["data"] as? [String: Any])?["attributes"] as? [String: Any]) ?? [:]
        #expect(attrs["description"] as? String == "Desc" && attrs["keywords"] as? String == "gym" && attrs["promotionalText"] == nil)
        #expect(http.matching("PATCH", "/v1/appInfoLocalizations/il1").count == 1)
        // Screenshots: set created, old ones deleted, two reservations, PUT parts without auth, commit with MD5, then order.
        #expect(http.matching("POST", "/v1/appScreenshotSets").count == 1)
        #expect(http.matching("DELETE", "/v1/appScreenshots/").count == 2)
        #expect(http.matching("POST", "/v1/appScreenshots").count == 2)
        let puts = http.matching("PUT", "upload.example")
        #expect(puts.count == 2 && puts.allSatisfy { $0.headers["Authorization"] == nil })
        let commit = try #require(http.matching("PATCH", "/v1/appScreenshots/s-new-1").first)
        let md5 = Insecure.MD5.hash(data: Data([1])).map { String(format: "%02x", $0) }.joined()
        let c = (((try JSONSerialization.jsonObject(with: commit.body ?? Data()) as? [String: Any])?["data"] as? [String: Any])?["attributes"] as? [String: Any]) ?? [:]
        #expect(c["uploaded"] as? Bool == true && c["sourceFileChecksum"] as? String == md5)
        let order = try #require(http.matching("PATCH", "/relationships/appScreenshots").first)
        let ids = ((try JSONSerialization.jsonObject(with: order.body ?? Data()) as? [String: Any])?["data"] as? [[String: Any]])?.compactMap { $0["id"] as? String }
        #expect(ids == ["s-new-1", "s-new-2"])
    }

    @Test func noEditableVersionFailsClearly() async throws {
        let http = RoutedHTTP { r in
            r.url.path == "/v1/apps/42/appStoreVersions" ? Self.list([Self.res("appStoreVersions", "v0", #"{"versionString":"1.0","appStoreState":"READY_FOR_SALE","platform":"IOS"}"#)]) : nil
        }
        let uploader = StoreUploader(asc: AppStoreConnect(credentials: creds, http: http, sleep: { _ in }), sleep: { _ in })
        await #expect(throws: AppDevError.self) { _ = try await uploader.upload(sets: [], listing: [:], options: .init(appID: "42")) }
    }

    @Test func rejectedScreenshotIsReported() async throws {
        let http = fake()
        let base = http.handler
        http.handler = { r in
            if r.method == "GET", r.url.path == "/v1/appScreenshotSets/set1/appScreenshots" {
                return Self.list([Self.res("appScreenshots", "s-new-1", #"{"fileName":"01.png","assetDeliveryState":{"state":"FAILED"}}"#)])
            }
            return base(r)
        }
        let uploader = StoreUploader(asc: AppStoreConnect(credentials: creds, http: http, sleep: { _ in }), readFile: { _ in Data([1]) }, sleep: { _ in })
        let set = StoreScreenshotSet(locale: "en-US", classID: "iphone-6.9", displayType: "APP_IPHONE_67", files: ["/a/01.png"])
        let result = try await uploader.upload(sets: [set], listing: [:], options: .init(appID: "42", metadata: false))
        #expect(!result.ok && result.failures.contains { $0.contains("rejected") })
    }
}

@Suite struct TestFlightTests {
    let creds = ASCCredentials(keyID: "K", issuerID: "I", privateKeyPEM: P256.Signing.PrivateKey().pemRepresentation)

    @Test func exportOptionsPlist() throws {
        var o = ExportOptions(destination: .export, teamID: "TEAM123")
        o.testFlightInternalTestingOnly = true
        let d = try #require(try PropertyListSerialization.propertyList(from: o.plistData(), format: nil) as? [String: Any])
        #expect(d["method"] as? String == "app-store-connect" && d["destination"] as? String == "export")
        #expect(d["teamID"] as? String == "TEAM123" && d["signingStyle"] as? String == "automatic")
        #expect(d["testFlightInternalTestingOnly"] as? Bool == true)
        #expect(ExportOptions(destination: .upload).dictionary["teamID"] == nil)
    }

    @Test func archiveInfoParsesPlist() throws {
        let plist: [String: Any] = ["SchemeName": "App", "ApplicationProperties": [
            "CFBundleIdentifier": "com.x.app", "CFBundleShortVersionString": "1.4.0", "CFBundleVersion": "57", "Team": "ABCDE12345"]]
        let info = try ArchiveInfo.parse(PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0))
        #expect(info == ArchiveInfo(bundleID: "com.x.app", shortVersion: "1.4.0", buildVersion: "57", schemeName: "App", teamID: "ABCDE12345"))
        #expect(throws: AppDevError.self) { try ArchiveInfo.parse(Data("junk".utf8)) }
    }

    @Test func archiveCommandUsesGenericIOSDeviceAndKey() async throws {
        let runner = FakeRunner { _ in CommandResult(stdout: Data("** ARCHIVE SUCCEEDED **".utf8)) }
        let xb = XcodeBuild(runner: runner)
        let auth = XcodeAuthKey(keyPath: "/tmp/k.p8", keyID: "K", issuerID: "I")
        let r = try await xb.archiveForDistribution(ref: .project("/p/App.xcodeproj"), scheme: "App", archivePath: "/p/App.xcarchive", auth: auth)
        #expect(r.summary.succeeded)
        let args = runner.lastArgs
        #expect(args.contains("archive") && args.contains("generic/platform=iOS") && args.contains("Release"))
        #expect(args.contains("-allowProvisioningUpdates") && args.contains("-authenticationKeyID"))
        let e = try await xb.export(archivePath: "/p/App.xcarchive", exportPath: "/p/out", optionsPlist: "/p/Export.plist", auth: nil)
        _ = e
        #expect(runner.lastArgs.starts(with: ["-exportArchive", "-archivePath"]) && runner.lastArgs.contains("/p/Export.plist"))
    }

    @Test func temporaryAuthKeyIsPrivateAndRemovable() throws {
        let k = try XcodeAuthKey.temporary(creds)
        let attrs = try FileManager.default.attributesOfItem(atPath: k.keyPath)
        #expect((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        #expect(!k.arguments.joined(separator: " ").contains("BEGIN"))
        k.remove()
        #expect(!FileManager.default.fileExists(atPath: k.keyPath))
    }

    @Test func buildUploadFlowReservesPutsAndCommitsMD5() async throws {
        let ipa = NSTemporaryDirectory() + "t-\(UUID().uuidString).ipa"
        let bytes = Data((0..<10).map { UInt8($0) })
        try bytes.write(to: URL(fileURLWithPath: ipa))
        defer { try? FileManager.default.removeItem(atPath: ipa) }
        let http = RoutedHTTP { r in
            switch (r.method, r.url.path) {
            case ("POST", "/v1/buildUploads"): return json(#"{"data":{"id":"bu1","type":"buildUploads","attributes":{"state":{"state":"AWAITING_UPLOAD"}}}}"#)
            case ("POST", "/v1/buildUploadFiles"):
                return json(#"{"data":{"id":"bf1","type":"buildUploadFiles","attributes":{"uploadOperations":[{"method":"PUT","url":"https://up.example/1","offset":0,"length":6,"requestHeaders":[]},{"method":"PUT","url":"https://up.example/2","offset":6,"length":4,"requestHeaders":[]}]}}}"#)
            case ("PUT", _): return HTTPResponse(status: 200, body: Data())
            case ("PATCH", "/v1/buildUploadFiles/bf1"): return json("{}")
            default: return nil
            }
        }
        let asc = AppStoreConnect(credentials: creds, http: http, sleep: { _ in })
        let up = try await asc.createBuildUpload(appID: "42", shortVersion: "1.0", buildVersion: "7")
        _ = try await asc.uploadBuildFile(uploadID: up.id, fileURL: URL(fileURLWithPath: ipa))
        let puts = http.matching("PUT", "up.example")
        #expect(puts.count == 2 && puts[0].body == bytes.prefix(6) && puts[1].body == bytes.suffix(4))
        let commit = try #require(http.matching("PATCH", "/v1/buildUploadFiles/bf1").first)
        let a = (((try JSONSerialization.jsonObject(with: commit.body ?? Data()) as? [String: Any])?["data"] as? [String: Any])?["attributes"] as? [String: Any]) ?? [:]
        let md5 = Insecure.MD5.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        #expect(a["uploaded"] as? Bool == true && ((a["sourceFileChecksums"] as? [String: Any])?["file"] as? [String: Any])?["hash"] as? String == md5)
    }

    /// The build shows PROCESSING twice, then VALID; the watcher sleeps with growing gaps in between.
    @Test func watcherBacksOffThenSucceeds() async throws {
        let polls = LockedCounter()
        let http = RoutedHTTP { r in
            switch r.url.path {
            case "/v1/buildUploads/bu1": return json(#"{"data":{"id":"bu1","type":"buildUploads","attributes":{"state":{"state":"COMPLETE"}},"relationships":{"build":{"data":{"type":"builds","id":"b9"}}}}}"#)
            case "/v1/builds/b9":
                let state = polls.next() >= 3 ? "VALID" : "PROCESSING"
                return json(#"{"data":{"id":"b9","type":"builds","attributes":{"version":"7","processingState":"\#(state)"}}}"#)
            default: return nil
            }
        }
        let slept = SleepLog()
        let w = BuildProcessingWatcher(asc: AppStoreConnect(credentials: creds, http: http, sleep: { _ in }), sleep: { slept.add($0) })
        let outcome = try await w.wait(appID: "42", uploadID: "bu1", buildVersion: "7", shortVersion: "1.0")
        #expect(outcome.ok && outcome.build?.id == "b9")
        #expect(slept.values == [20, 30])
    }

    @Test func watcherReportsFailedUploadAndTimeout() async throws {
        let failing = RoutedHTTP { r in
            r.url.path == "/v1/buildUploads/bu1"
                ? json(#"{"data":{"id":"bu1","type":"buildUploads","attributes":{"state":{"state":"FAILED","errors":[{"code":"90186","message":"Invalid Pre-Release Train"}]}}}}"#) : nil
        }
        let w = BuildProcessingWatcher(asc: AppStoreConnect(credentials: creds, http: failing, sleep: { _ in }), sleep: { _ in })
        let o = try await w.wait(appID: "42", uploadID: "bu1", buildVersion: "7", shortVersion: "1.0")
        #expect(!o.ok && o.state == "FAILED" && o.message.contains("Invalid Pre-Release Train"))

        let clock = ClockBox()
        let never = RoutedHTTP { r in r.url.path == "/v1/builds" ? json(#"{"data":[]}"#) : nil }
        var w2 = BuildProcessingWatcher(asc: AppStoreConnect(credentials: creds, http: never, sleep: { _ in }),
                                        sleep: { s in clock.now = clock.now.addingTimeInterval(s) }, clock: { clock.now })
        w2.deadline = 600
        let t = try await w2.wait(appID: "42", uploadID: nil, buildVersion: "7", shortVersion: nil)
        #expect(!t.ok && t.message.contains("Still processing"))
    }

    @Test func distributeSetsNotesGroupsAndBetaReview() async throws {
        let http = RoutedHTTP { r in
            switch (r.method, r.url.path) {
            case ("PATCH", "/v1/builds/b9"): return json("{}")
            case ("GET", "/v1/builds/b9/betaBuildLocalizations"): return json(#"{"data":[]}"#)
            case ("POST", "/v1/betaBuildLocalizations"): return json("{}")
            case ("GET", "/v1/apps/42/betaGroups"): return json(#"{"data":[{"id":"g1","type":"betaGroups","attributes":{"name":"Team","isInternalGroup":true}},{"id":"g2","type":"betaGroups","attributes":{"name":"Public","isInternalGroup":false}}]}"#)
            case ("POST", "/v1/betaGroups/g1/relationships/builds"), ("POST", "/v1/betaGroups/g2/relationships/builds"): return HTTPResponse(status: 204, body: Data())
            case ("POST", "/v1/betaAppReviewSubmissions"): return json("{}")
            default: return nil
            }
        }
        let asc = AppStoreConnect(credentials: creds, http: http, sleep: { _ in })
        let d = await TestFlightDistributor.distribute(asc: asc, appID: "42", buildID: "b9", groups: ["team", "Public", "Nope"], whatToTest: "Try the timer")
        #expect(http.matching("POST", "/v1/betaGroups/g1").count == 1 && http.matching("POST", "/v1/betaGroups/g2").count == 1)
        #expect(http.matching("POST", "/v1/betaAppReviewSubmissions").count == 1)
        #expect(d.failures.count == 1 && d.failures[0].contains("Nope"))
        #expect(d.lines.contains { $0.contains("What to Test") })
    }
}

final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func next() -> Int { lock.lock(); defer { lock.unlock() }; n += 1; return n }
}
