import CryptoKit
import Foundation
import Testing
@testable import JoinerAppDev

@Suite struct AuditStoreFlowTests {
    static let key = P256.Signing.PrivateKey()
    let creds = ASCCredentials(keyID: "K", issuerID: "I", privateKeyPEM: key.pemRepresentation)
    static func res(_ type: String, _ id: String, _ attrs: String = "{}") -> String { #"{"id":"\#(id)","type":"\#(type)","attributes":\#(attrs)}"# }
    static func list(_ items: [String]) -> HTTPResponse { json(#"{"data":[\#(items.joined(separator: ","))]}"#) }

    /// An editable version with an en-US localization whose iPhone set already holds `old` screenshots.
    func fake(old: [String], failUploadFor: String? = nil, setsError: Bool = false) -> RoutedHTTP {
        RoutedHTTP { r in
            switch (r.method, r.url.path) {
            case ("GET", "/v1/apps/42/appStoreVersions"): return Self.list([Self.res("appStoreVersions", "v1", #"{"versionString":"1.2","appStoreState":"PREPARE_FOR_SUBMISSION","platform":"IOS"}"#)])
            case ("GET", "/v1/appStoreVersions/v1/appStoreVersionLocalizations"): return Self.list([Self.res("appStoreVersionLocalizations", "vl1", #"{"locale":"en-US"}"#)])
            case ("GET", "/v1/apps/42/appInfos"): return Self.list([])
            case ("GET", "/v1/appStoreVersionLocalizations/vl1/appScreenshotSets"):
                if setsError { return HTTPResponse(status: 403, body: Data(#"{"errors":[{"status":"403","code":"FORBIDDEN","title":"no","detail":"key revoked"}]}"#.utf8)) }
                return Self.list([Self.res("appScreenshotSets", "set1", #"{"screenshotDisplayType":"APP_IPHONE_67"}"#)])
            case ("GET", "/v1/appScreenshotSets/set1/appScreenshots"):
                return Self.list(old.map { Self.res("appScreenshots", $0, #"{"fileName":"\#($0).png","assetDeliveryState":{"state":"COMPLETE"}}"#) })
            case ("POST", "/v1/appScreenshots"):
                let name = ((((try? JSONSerialization.jsonObject(with: r.body ?? Data()) as? [String: Any])?["data"] as? [String: Any])?["attributes"] as? [String: Any])?["fileName"] as? String) ?? "?"
                if name == failUploadFor { return HTTPResponse(status: 409, body: Data(#"{"errors":[{"status":"409","code":"X","title":"bad","detail":"nope"}]}"#.utf8)) }
                let id = "new-" + name
                return json(#"{"data":{"id":"\#(id)","type":"appScreenshots","attributes":{"fileName":"\#(name)","uploadOperations":[{"method":"PUT","url":"https://up.example/\#(id)","offset":0,"length":1,"requestHeaders":[]}]}}}"#)
            case ("PUT", _), ("DELETE", _): return HTTPResponse(status: 204)
            case ("PATCH", _): return json("{}")
            default: return nil
            }
        }
    }

    func upload(_ http: RoutedHTTP, files: [String]) async throws -> StoreUploadResult {
        let uploader = StoreUploader(asc: AppStoreConnect(credentials: creds, http: http, sleep: { _ in }), readFile: { _ in Data([1]) }, sleep: { _ in })
        let set = StoreScreenshotSet(locale: "en-US", classID: "iphone-6.9", displayType: "APP_IPHONE_67", files: files)
        var options = StoreUploader.Options(appID: "42", metadata: false)
        options.processingBackoff = []
        return try await uploader.upload(sets: [set], listing: [:], options: options)
    }

    @Test func newScreenshotsUploadBeforeTheOldOnesAreDeleted() async throws {
        let http = fake(old: ["old1", "old2"])
        let r = try await upload(http, files: ["/a/01.png", "/a/02.png", "/a/03.png"])
        #expect(r.ok, "\(r.text)")
        let seq = http.requests.compactMap { q -> String? in
            if q.method == "POST", q.url.path == "/v1/appScreenshots" { return "upload" }
            if q.method == "DELETE" { return "delete" }
            if q.method == "PATCH", q.url.path.hasSuffix("/relationships/appScreenshots") { return "reorder" }
            return nil
        }
        #expect(seq == ["upload", "upload", "upload", "reorder", "delete", "delete"])
        let order = try #require(http.matching("PATCH", "/relationships/appScreenshots").first)
        let ids = ((try JSONSerialization.jsonObject(with: order.body ?? Data()) as? [String: Any])?["data"] as? [[String: Any]])?.compactMap { $0["id"] as? String }
        #expect(ids == ["new-01.png", "new-02.png", "new-03.png", "old1", "old2"])
    }

    @Test func aFailedUploadLeavesTheOldSetAndRemovesTheBatch() async throws {
        let http = fake(old: ["old1"], failUploadFor: "02.png")
        let r = try await upload(http, files: ["/a/01.png", "/a/02.png"])
        #expect(!r.ok)
        let deleted = http.matching("DELETE", "/v1/appScreenshots/").map { $0.url.lastPathComponent }
        #expect(!deleted.contains("old1"))
        #expect(deleted.allSatisfy { $0.hasPrefix("new-") })
    }

    @Test func fullSetsMakeRoomOnlyForTheSurplus() async throws {
        let old = (1...10).map { "old\($0)" }
        let http = fake(old: old)
        _ = try await upload(http, files: ["/a/01.png", "/a/02.png"])
        let deletesBeforeFirstUpload = http.requests.prefix { !($0.method == "POST" && $0.url.path == "/v1/appScreenshots") }.filter { $0.method == "DELETE" }
        #expect(Set(deletesBeforeFirstUpload.map { $0.url.lastPathComponent }) == ["old10", "old9"])
    }

    @Test func existingSetsErrorIsReportedNotHidden() async throws {
        let http = fake(old: [], setsError: true)
        let r = try await upload(http, files: ["/a/01.png"])
        #expect(r.failures.contains { $0.contains("key revoked") })
        #expect(http.matching("POST", "/v1/appScreenshots").isEmpty)
    }

    // MARK: Import

    func importHTTP(failing: Bool) -> RoutedHTTP {
        RoutedHTTP { r in
            switch (r.method, r.url.path) {
            case ("GET", "/v1/apps/42"): return json(#"{"data":\#(Self.res("apps", "42", #"{"name":"B","bundleId":"x","primaryLocale":"en-US"}"#))}"#)
            case ("GET", "/v1/apps/42/appStoreVersions"): return Self.list([Self.res("appStoreVersions", "v1", #"{"versionString":"1.4","appStoreState":"READY_FOR_SALE","platform":"IOS"}"#)])
            case ("GET", "/v1/appStoreVersions/v1/appStoreVersionLocalizations"):
                return Self.list([Self.res("appStoreVersionLocalizations", "en", #"{"locale":"en-US"}"#), Self.res("appStoreVersionLocalizations", "bad", #"{"locale":"../../evil"}"#)])
            case ("GET", "/v1/apps/42/appInfos"): return Self.list([])
            case ("GET", "/v1/appStoreVersionLocalizations/en/appScreenshotSets"):
                return Self.list([Self.res("appScreenshotSets", "s1", #"{"screenshotDisplayType":"APP_IPHONE_67"}"#)])
            case ("GET", "/v1/appScreenshotSets/s1/appScreenshots"):
                return Self.list(["a", "b", "c"].map { StoreImportTests.shot($0, 1, 1) })
            default:
                if r.url.host == "img.example" {
                    if failing, r.url.path.hasPrefix("/b/") { return HTTPResponse(status: 500) }
                    return HTTPResponse(status: 200, body: Data(r.url.path.utf8))
                }
                return nil
            }
        }
    }

    @Test func aFailedDownloadKeepsTheUsersFilesAndNamesTheSkipped() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "audit-import-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: root) }
        let phone = root + "/.joiner/store/en-US/iphone-6.9"
        try FileManager.default.createDirectory(atPath: phone, withIntermediateDirectories: true)
        try Data("mine".utf8).write(to: URL(fileURLWithPath: phone + "/05.png"))
        let http = importHTTP(failing: true)
        let r = try await StoreImport.run(asc: AppStoreConnect(credentials: creds, http: http, sleep: { _ in }), appID: "42", root: root)
        #expect(try FileManager.default.contentsOfDirectory(atPath: phone) == ["05.png"])
        #expect(r.screenshots == 0 && r.skipped == 1)
        #expect(r.skippedFiles.contains { $0.contains("en-US/iphone-6.9/b.png") })
        #expect(!r.locales.contains("../../evil"))
        #expect(!FileManager.default.fileExists(atPath: root + "/evil"))
    }

    @Test func aCleanImportReplacesTheFolder() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "audit-import-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: root) }
        let phone = root + "/.joiner/store/en-US/iphone-6.9"
        try FileManager.default.createDirectory(atPath: phone, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: URL(fileURLWithPath: phone + "/05.png"))
        let http = importHTTP(failing: false)
        let r = try await StoreImport.run(asc: AppStoreConnect(credentials: creds, http: http, sleep: { _ in }), appID: "42", root: root)
        #expect(r.screenshots == 3 && r.skipped == 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: phone).sorted() == ["01.png", "02.png", "03.png"])
    }

    // MARK: TestFlight watcher

    @Test func watcherStopsWithTheLastErrorAfterThreeFailedPolls() async throws {
        let http = RoutedHTTP { _ in HTTPResponse(status: 401, body: Data(#"{"errors":[{"status":"401","code":"NOT_AUTHORIZED","title":"x","detail":"key revoked"}]}"#.utf8)) }
        let w = BuildProcessingWatcher(asc: AppStoreConnect(credentials: creds, http: http, sleep: { _ in }), sleep: { _ in })
        let o = try await w.wait(appID: "42", uploadID: nil, buildVersion: "1", shortVersion: nil)
        #expect(o.state == "ERROR" && o.message.contains("key revoked") && !o.ok)
    }
}
