import CryptoKit
import Foundation
import Synchronization
import Security
import Testing
import JoinerAppDev
import JoinerSystem
@testable import JoinerIntegration

/// Credentials kept in memory, with save and delete.
final class MemoryASCStore: ASCCredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var c: ASCCredentials?
    init(_ c: ASCCredentials? = nil) { self.c = c }
    func load() throws -> ASCCredentials? { lock.withLock { c } }
    func save(_ x: ASCCredentials) throws { lock.withLock { c = x } }
    func delete() throws { lock.withLock { c = nil } }
}

final class MemoryPlayStore: PlayCredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var a: PlayServiceAccount?
    func load() throws -> PlayServiceAccount? { lock.withLock { a } }
    func save(json: Data) throws -> String {
        let acc = try PlayServiceAccount.parse(json)
        lock.withLock { a = acc }
        return acc.clientEmail
    }
    func delete() throws { lock.withLock { a = nil } }
}

final class StoreFakeHTTP: HTTPClient, @unchecked Sendable {
    private let lock = NSLock()
    private var _requests: [HTTPRequest] = []
    var handler: @Sendable (HTTPRequest) -> HTTPResponse?
    init(_ h: @escaping @Sendable (HTTPRequest) -> HTTPResponse?) { handler = h }
    func send(_ r: HTTPRequest) async throws -> HTTPResponse {
        lock.withLock { _requests.append(r) }
        return handler(r) ?? HTTPResponse(status: 404, body: Data(#"{"errors":[{"status":"404","code":"NOT_FOUND","title":"no","detail":"no route"}]}"#.utf8))
    }
    var requests: [HTTPRequest] { lock.withLock { _requests } }
    func count(_ method: String, _ part: String) -> Int { requests.filter { $0.method == method && $0.url.absoluteString.contains(part) }.count }
}

private func ok(_ s: String) -> HTTPResponse { HTTPResponse(status: 200, body: Data(s.utf8)) }

@Suite struct StoreToolsTests {
    let key = P256.Signing.PrivateKey()
    var creds: ASCCredentials { ASCCredentials(keyID: "K1", issuerID: "I1", privateKeyPEM: key.pemRepresentation) }

    func router(creds: ASCCredentials?, http: any HTTPClient, play: any PlayCredentialStore = MemoryPlayStore(),
                handler: @escaping ToolsFakeRunner.Handler = { _ in CommandResult() }) -> JoinerToolRouter {
        let admission = AdmissionController(policy: .default, monitor: ToolsFakeMonitor(), inspector: ToolsFakeInspector(),
                                            recheckInterval: .milliseconds(50), deviceCacheSeconds: 0)
        return JoinerToolRouter(admission: admission, runner: ToolsFakeRunner(handler), credentials: MemoryASCStore(creds), http: http,
                                playCredentials: play, heavyWaitTimeout: .seconds(5))
    }

    func project() throws -> String {
        let dir = NSTemporaryDirectory() + "joiner-store-tools-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    func call(_ r: JoinerToolRouter, _ name: String, _ args: [String: Any]) async throws -> (ok: Bool, text: String) {
        let data = try JSONSerialization.data(withJSONObject: args)
        let out = await r.call(sessionID: nil, name: name, argumentsJSON: String(decoding: data, as: UTF8.self))
        return (out.ok, text(out))
    }

    @Test func captionsAndListingWriteFilesTheStoreScreenReads() async throws {
        let root = try project(); defer { try? FileManager.default.removeItem(atPath: root) }
        let r = router(creds: nil, http: StoreFakeHTTP { _ in nil })
        var out = try await call(r, "store_captions_write", ["project": root, "locale": "en-US", "captions": ["Rest on pace", "Every set logged"]])
        #expect(out.ok && out.text.contains("2 captions"))
        out = try await call(r, "store_listing_write", ["project": root, "locale": "en-US", "name": "Rest", "subtitle": "Lift on pace", "description": "Track sets."])
        #expect(out.ok && out.text.contains("live listing is unchanged"))
        let caps = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: root + "/.joiner/store/captions.json"))) as? [String: [String]])
        #expect(caps["en-US"] == ["Rest on pace", "Every set logged"])
        let listing = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: root + "/.joiner/store/listing.json"))) as? [String: [String: String]])
        #expect(listing["en-US"]?["subtitle"] == "Lift on pace")
        out = try await call(r, "store_listing_write", ["project": root])
        #expect(!out.ok && out.text.contains("Nothing to save"))
    }

    @Test func storeCapturePlanIsWrittenToPlanJson() async throws {
        let root = try project(); defer { try? FileManager.default.removeItem(atPath: root) }
        let r = router(creds: nil, http: StoreFakeHTTP { _ in nil }, handler: simHandler)
        let plan = #"{"bundleId":"com.x","devices":["No Such Phone"],"locales":["en-US"],"appearances":["light"],"screens":[{"name":"home","deepLink":"app://home"}]}"#
        _ = try await call(r, "store_capture", ["project": root, "plan_json": plan])
        let saved = try String(contentsOfFile: root + "/.joiner/store/plan.json", encoding: .utf8)
        #expect(saved.contains("com.x") && saved.contains("app://home"))
    }

    @Test func preflightToolReportsAndGatesUpload() async throws {
        let root = try project(); defer { try? FileManager.default.removeItem(atPath: root) }
        let http = StoreFakeHTTP { _ in nil }
        let r = router(creds: creds, http: http)
        var out = try await call(r, "store_preflight", ["project": root])
        #expect(!out.ok && out.text.contains("No App Store screenshots"))
        out = try await call(r, "store_upload", ["project": root, "appId": "42"])
        #expect(!out.ok && out.text.contains("confirm"))
        out = try await call(r, "store_upload", ["project": root, "appId": "42", "confirm": true])
        #expect(!out.ok && out.text.contains("Pre-flight found errors"), "\(out.text)")
        #expect(http.requests.isEmpty, "a failing pre-flight must not call Apple")
    }

    @Test func uploadNeedsCredentials() async throws {
        let root = try project(); defer { try? FileManager.default.removeItem(atPath: root) }
        let r = router(creds: nil, http: StoreFakeHTTP { _ in nil })
        var out = try await call(r, "store_upload", ["project": root, "confirm": true])
        #expect(!out.ok && out.text.contains("Settings › App Store Connect"))
        out = try await call(r, "store_upload", ["project": root, "confirm": true, "platform": "android"])
        #expect(!out.ok && out.text.contains("Google Play is not set up"))
    }

    @Test func iosUploadRunsEndToEndAgainstTheFake() async throws {
        let root = try project(); defer { try? FileManager.default.removeItem(atPath: root) }
        try FileManager.default.createDirectory(atPath: root + "/.joiner/store/en-US/iPhone 17 Pro Max", withIntermediateDirectories: true)
        try makePNG(width: 1320, height: 2868).write(to: URL(fileURLWithPath: root + "/.joiner/store/en-US/iPhone 17 Pro Max/01.png"))
        let http = StoreFakeHTTP { r in
            switch (r.method, r.url.path) {
            case ("GET", "/v1/apps/42/appStoreVersions"): return ok(#"{"data":[{"id":"v1","type":"appStoreVersions","attributes":{"versionString":"1.0","appStoreState":"PREPARE_FOR_SUBMISSION","platform":"IOS"}}]}"#)
            case ("GET", "/v1/appStoreVersions/v1/appStoreVersionLocalizations"): return ok(#"{"data":[{"id":"vl1","type":"appStoreVersionLocalizations","attributes":{"locale":"en-US"}}]}"#)
            case ("GET", "/v1/apps/42/appInfos"): return ok(#"{"data":[{"id":"ai1","type":"appInfos","attributes":{}}]}"#)
            case ("GET", "/v1/appInfos/ai1/appInfoLocalizations"): return ok(#"{"data":[]}"#)
            case ("GET", "/v1/appStoreVersionLocalizations/vl1/appScreenshotSets"): return ok(#"{"data":[]}"#)
            case ("POST", "/v1/appScreenshotSets"): return ok(#"{"data":{"id":"set1","type":"appScreenshotSets","attributes":{"screenshotDisplayType":"APP_IPHONE_67"}}}"#)
            case ("GET", "/v1/appScreenshotSets/set1/appScreenshots"): return ok(#"{"data":[{"id":"sc1","type":"appScreenshots","attributes":{"fileName":"01.png","assetDeliveryState":{"state":"COMPLETE"}}}]}"#)
            case ("POST", "/v1/appScreenshots"): return ok(#"{"data":{"id":"sc1","type":"appScreenshots","attributes":{"fileName":"01.png","uploadOperations":[{"method":"PUT","url":"https://up.example/a","offset":0,"length":10,"requestHeaders":[]}]}}}"#)
            case ("PUT", _): return ok("")
            default: return ok("{}")
            }
        }
        let r = router(creds: creds, http: http)
        let out = try await call(r, "store_upload", ["project": root, "appId": "42", "confirm": true, "metadata": false])
        #expect(out.ok, "\(out.text)")
        #expect(http.count("POST", "/v1/appScreenshots") == 1 && http.count("PUT", "up.example") == 1)
        // The app id is remembered for the Store screen.
        #expect(StoreProjectFiles.readConfig(root: root).ascAppId == "42")
    }

    @Test func testflightShipNeedsConfirmAndUploadsAnExistingIPA() async throws {
        let root = try project(); defer { try? FileManager.default.removeItem(atPath: root) }
        let ipa = root + "/App.ipa"
        try Data(repeating: 7, count: 8).write(to: URL(fileURLWithPath: ipa))
        let http = StoreFakeHTTP { r in
            switch (r.method, r.url.path) {
            case ("POST", "/v1/buildUploads"): return ok(#"{"data":{"id":"bu1","type":"buildUploads","attributes":{"state":{"state":"AWAITING_UPLOAD"}}}}"#)
            case ("POST", "/v1/buildUploadFiles"): return ok(#"{"data":{"id":"bf1","type":"buildUploadFiles","attributes":{"uploadOperations":[{"method":"PUT","url":"https://up.example/ipa","offset":0,"length":8,"requestHeaders":[]}]}}}"#)
            case ("GET", "/v1/buildUploads/bu1"): return ok(#"{"data":{"id":"bu1","type":"buildUploads","attributes":{"state":{"state":"COMPLETE"}},"relationships":{"build":{"data":{"type":"builds","id":"b9"}}}}}"#)
            case ("GET", "/v1/builds/b9"): return ok(#"{"data":{"id":"b9","type":"builds","attributes":{"version":"7","processingState":"VALID"}}}"#)
            case ("GET", "/v1/apps/42/betaGroups"): return ok(#"{"data":[{"id":"g1","type":"betaGroups","attributes":{"name":"Team","isInternalGroup":true}}]}"#)
            case ("GET", "/v1/builds/b9/betaBuildLocalizations"): return ok(#"{"data":[]}"#)
            default: return ok("{}")
            }
        }
        let r = router(creds: creds, http: http)
        var out = try await call(r, "testflight_ship", ["project": root, "appId": "42", "ipaPath": ipa, "shortVersion": "1.0", "buildVersion": "7"])
        #expect(!out.ok && out.text.contains("confirm") && http.requests.isEmpty)
        out = try await call(r, "testflight_ship", ["root": root, "appId": "42", "ipaPath": ipa, "shortVersion": "1.0", "buildVersion": "7",
                                                    "groups": ["Team"], "whatToTest": "Try it", "confirm": true])
        #expect(out.ok, "\(out.text)")
        #expect(out.text.contains("finished processing") && out.text.contains("Added to 'Team'"))
        #expect(http.count("POST", "/v1/betaGroups/g1/relationships/builds") == 1 && http.count("POST", "/v1/betaBuildLocalizations") == 1)
    }

    @Test func testflightShipArchivesExportsThenUploadsUnderTheBuildLock() async throws {
        let root = try project(); defer { try? FileManager.default.removeItem(atPath: root) }
        try FileManager.default.createDirectory(atPath: root + "/App.xcodeproj", withIntermediateDirectories: true)
        let seen = LockedLog()
        let http = StoreFakeHTTP { r in
            switch (r.method, r.url.path) {
            case ("POST", "/v1/buildUploads"): return ok(#"{"data":{"id":"bu1","type":"buildUploads","attributes":{"state":{"state":"AWAITING_UPLOAD"}}}}"#)
            case ("POST", "/v1/buildUploadFiles"): return ok(#"{"data":{"id":"bf1","type":"buildUploadFiles","attributes":{"uploadOperations":[{"method":"PUT","url":"https://up.example/ipa","offset":0,"length":3,"requestHeaders":[]}]}}}"#)
            default: return ok("{}")
            }
        }
        let r = router(creds: creds, http: http, handler: { spec in
            seen.add(spec.arguments.contains("archive") ? "archive" : spec.arguments.contains("-exportArchive") ? "export" : "other")
            if spec.arguments.contains("archive") {
                let path = spec.arguments[(spec.arguments.firstIndex(of: "-archivePath") ?? 0) + 1]
                try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
                let plist: [String: Any] = ["ApplicationProperties": ["CFBundleIdentifier": "com.x", "CFBundleShortVersionString": "2.0", "CFBundleVersion": "11"]]
                try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: URL(fileURLWithPath: path + "/Info.plist"))
                return CommandResult(stdout: Data("** ARCHIVE SUCCEEDED **".utf8))
            }
            if spec.arguments.contains("-exportArchive") {
                let dir = spec.arguments[(spec.arguments.firstIndex(of: "-exportPath") ?? 0) + 1]
                try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
                try? Data([1, 2, 3]).write(to: URL(fileURLWithPath: dir + "/App.ipa"))
                return CommandResult(stdout: Data("** EXPORT SUCCEEDED **".utf8))
            }
            return CommandResult()
        })
        let out = try await call(r, "testflight_ship", ["root": root, "scheme": "App", "appId": "42", "wait": false, "confirm": true])
        #expect(out.ok, "\(out.text)")
        #expect(seen.values == ["archive", "export"])
        #expect(out.text.contains("2.0 (11)") && out.text.contains("testflight_wait"))
        #expect(http.count("PUT", "up.example/ipa") == 1)
        #expect(StoreProjectFiles.readConfig(root: root).scheme == "App")
        // Export options use the app-store-connect method.
        let plist = try Data(contentsOf: URL(fileURLWithPath: root + "/build/testflight/ExportOptions.plist"))
        let d = try #require(try PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any])
        #expect(d["method"] as? String == "app-store-connect")
    }

    @Test func testflightWaitPostsANotificationWhenProcessed() async throws {
        let root = try project(); defer { try? FileManager.default.removeItem(atPath: root) }
        let http = StoreFakeHTTP { r in
            switch r.url.path {
            case "/v1/builds": return ok(#"{"data":[{"id":"b9","type":"builds","attributes":{"version":"7","processingState":"VALID"}}]}"#)
            case "/v1/builds/b9": return ok(#"{"data":{"id":"b9","type":"builds","attributes":{"version":"7","processingState":"VALID"}}}"#)
            default: return nil
            }
        }
        let posted = Mutex<[String]>([])
        TestFlightNotice.handler = { title, body in posted.withLock { $0.append(title + "|" + body) } }
        defer { TestFlightNotice.handler = nil }
        let r = router(creds: creds, http: http)
        _ = try await call(r, "testflight_wait", ["root": root, "appId": "42", "buildVersion": "7", "shortVersion": "1.0"])
        let mine = posted.withLock { $0 }.filter { $0.contains("1.0 (7)") }
        #expect(mine.count == 1 && mine[0].hasPrefix("TestFlight build processed"), "\(mine)")
    }

    @Test func archiveFailureStopsBeforeAnyUpload() async throws {
        let root = try project(); defer { try? FileManager.default.removeItem(atPath: root) }
        try FileManager.default.createDirectory(atPath: root + "/App.xcodeproj", withIntermediateDirectories: true)
        let http = StoreFakeHTTP { _ in nil }
        let r = router(creds: creds, http: http, handler: { _ in CommandResult(exitCode: 65, stdout: Data("error: Signing for \"App\" requires a development team.\n** ARCHIVE FAILED **".utf8)) })
        let out = try await call(r, "testflight_ship", ["root": root, "scheme": "App", "appId": "42", "confirm": true])
        #expect(!out.ok && out.text.contains("Archive failed"), "\(out.text)")
        #expect(http.requests.isEmpty)
    }

    @Test func credentialsStatusSaveTestDelete() async throws {
        let p8 = NSTemporaryDirectory() + "AuthKey_ZZ99.p8"
        try key.pemRepresentation.write(toFile: p8, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(atPath: p8) }
        let http = StoreFakeHTTP { r in r.url.path == "/v1/apps" ? ok(#"{"data":[{"id":"1","type":"apps","attributes":{"name":"Rest","bundleId":"com.x"}}]}"#) : nil }
        let r = router(creds: nil, http: http)
        var out = try await call(r, "store_credentials", ["action": "status"])
        let st = try #require(try JSONSerialization.jsonObject(with: Data(out.text.utf8)) as? [String: Any])
        #expect(st["asc"] == nil && st["play"] == nil)
        out = try await call(r, "store_credentials", ["action": "test_asc"])
        #expect(!out.ok && out.text.contains("Settings › App Store Connect"))
        out = try await call(r, "store_credentials", ["action": "save_asc", "keyID": "ZZ99", "issuerID": "ISS", "p8Path": p8])
        #expect(out.ok && !out.text.contains("BEGIN"))
        out = try await call(r, "store_credentials", ["action": "status"])
        #expect(out.text.contains("ZZ99") && !out.text.contains("BEGIN"))
        out = try await call(r, "store_credentials", ["action": "test_asc"])
        #expect(out.ok && out.text.contains("Rest"))
        // The request is signed with the stored key.
        #expect(http.requests.first?.headers["Authorization"]?.hasPrefix("Bearer ") == true)
        out = try await call(r, "store_credentials", ["action": "delete_asc"])
        #expect(out.ok)
        out = try await call(r, "store_credentials", ["action": "test_asc"])
        #expect(!out.ok)
    }

    @Test func badP8IsRejectedWithoutEchoingIt() async throws {
        let bad = NSTemporaryDirectory() + "junk-\(UUID().uuidString).p8"
        try "-----BEGIN PRIVATE KEY-----\nnot a key\n-----END PRIVATE KEY-----".write(toFile: bad, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(atPath: bad) }
        let r = router(creds: nil, http: StoreFakeHTTP { _ in nil })
        let out = try await call(r, "store_credentials", ["action": "save_asc", "keyID": "K", "p8Path": bad])
        #expect(!out.ok && !out.text.contains("not a key"))
    }

    @Test func playCredentialsSaveFromFile() async throws {
        let json = NSTemporaryDirectory() + "sa-\(UUID().uuidString).json"
        let pem = try PlayStoreKey.pem()
        try JSONSerialization.data(withJSONObject: ["type": "service_account", "client_email": "bot@p.iam.gserviceaccount.com", "private_key": pem])
            .write(to: URL(fileURLWithPath: json))
        defer { try? FileManager.default.removeItem(atPath: json) }
        let r = router(creds: nil, http: StoreFakeHTTP { _ in nil })
        var out = try await call(r, "store_credentials", ["action": "save_play", "jsonPath": json])
        #expect(out.ok && out.text.contains("bot@p.iam.gserviceaccount.com"))
        out = try await call(r, "store_credentials", ["action": "status"])
        #expect(out.text.contains("bot@p.iam.gserviceaccount.com") && !out.text.contains("BEGIN"))
        out = try await call(r, "store_credentials", ["action": "delete_play"])
        #expect(out.ok)
    }

    @Test func newToolsAreInTheCatalogAndDispatch() async throws {
        let names = ["store_captions_write", "store_listing_write", "store_preflight", "store_upload", "testflight_ship", "testflight_wait"]
        let r = router(creds: nil, http: StoreFakeHTTP { _ in nil })
        for n in names {
            let out = try await call(r, n, [:])
            #expect(!out.text.contains("Unknown tool"), "\(n)")
        }
    }

    @Test func standardKeyFolderListsOnlyNames() throws {
        let dir = NSTemporaryDirectory() + "keys-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try "x".write(toFile: dir + "/AuthKey_ABC123.p8", atomically: true, encoding: .utf8)
        try "x".write(toFile: dir + "/notes.txt", atomically: true, encoding: .utf8)
        let keys = KeychainASCCredentialStore.standardKeyFiles(directory: dir)
        #expect(keys.map(\.keyID) == ["ABC123"] && keys[0].path.hasSuffix("AuthKey_ABC123.p8"))
    }
}

final class LockedLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func add(_ s: String) { lock.lock(); items.append(s); lock.unlock() }
    var values: [String] { lock.lock(); defer { lock.unlock() }; return items }
}

enum PlayStoreKey {
    static func pem() throws -> String {
        var err: Unmanaged<CFError>?
        let key = try #require(SecKeyCreateRandomKey([kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048] as CFDictionary, &err))
        let der = try #require(SecKeyCopyExternalRepresentation(key, &err) as Data?)
        return "-----BEGIN RSA PRIVATE KEY-----\n" + der.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed]) + "\n-----END RSA PRIVATE KEY-----\n"
    }
}
