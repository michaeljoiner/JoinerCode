import CryptoKit
import Foundation
import Testing
@testable import JoinerAppDev

@Suite struct StoreImportTests {
    static let key = P256.Signing.PrivateKey()
    let creds = ASCCredentials(keyID: "K", issuerID: "I", privateKeyPEM: key.pemRepresentation)

    static func res(_ type: String, _ id: String, _ attrs: String = "{}") -> String { #"{"id":"\#(id)","type":"\#(type)","attributes":\#(attrs)}"# }
    static func list(_ items: [String]) -> HTTPResponse { json(#"{"data":[\#(items.joined(separator: ","))]}"#) }
    static func shot(_ id: String, _ w: Int, _ h: Int) -> String {
        res("appScreenshots", id, #"{"fileName":"\#(id).png","imageAsset":{"templateUrl":"https://img.example/\#(id)/{w}x{h}bb.{f}","width":\#(w),"height":\#(h)}}"#)
    }

    /// One live version (and a newer draft), en-US and de-DE text, an iPhone 6.9" set with two shots
    /// (one still processing) and an iPad 13" set with one.
    func fake() -> RoutedHTTP {
        RoutedHTTP { r in
            switch (r.method, r.url.path) {
            case ("GET", "/v1/apps/42"): return json(#"{"data":\#(Self.res("apps", "42", #"{"name":"Bible","bundleId":"com.x.bible","primaryLocale":"en-US"}"#))}"#)
            case ("GET", "/v1/apps/42/appStoreVersions"):
                return Self.list([Self.res("appStoreVersions", "v2", #"{"versionString":"2.0","appStoreState":"PREPARE_FOR_SUBMISSION","platform":"IOS"}"#),
                                  Self.res("appStoreVersions", "v1", #"{"versionString":"1.4","appStoreState":"READY_FOR_SALE","platform":"IOS"}"#)])
            case ("GET", "/v1/appStoreVersions/v1/appStoreVersionLocalizations"):
                return Self.list([Self.res("appStoreVersionLocalizations", "en", #"{"locale":"en-US","description":"Read daily.","keywords":"bible,daily"}"#),
                                  Self.res("appStoreVersionLocalizations", "de", #"{"locale":"de-DE","description":"Täglich lesen."}"#)])
            case ("GET", "/v1/apps/42/appInfos"): return Self.list([Self.res("appInfos", "info1")])
            case ("GET", "/v1/appInfos/info1/appInfoLocalizations"):
                return Self.list([Self.res("appInfoLocalizations", "i1", #"{"locale":"en-US","name":"Bible for Me","subtitle":"Read every day"}"#)])
            case ("GET", "/v1/appStoreVersionLocalizations/en/appScreenshotSets"):
                return Self.list([Self.res("appScreenshotSets", "s1", #"{"screenshotDisplayType":"APP_IPHONE_67"}"#),
                                  Self.res("appScreenshotSets", "s2", #"{"screenshotDisplayType":"APP_IPAD_PRO_3GEN_129"}"#)])
            case ("GET", "/v1/appStoreVersionLocalizations/de/appScreenshotSets"): return Self.list([])
            case ("GET", "/v1/appScreenshotSets/s1/appScreenshots"):
                return Self.list([Self.shot("a", 1320, 2868), Self.res("appScreenshots", "b", #"{"fileName":"b.png"}"#)])
            case ("GET", "/v1/appScreenshotSets/s2/appScreenshots"): return Self.list([Self.shot("c", 2064, 2752)])
            default:
                if r.url.host == "img.example" { return HTTPResponse(status: 200, body: Data(r.url.path.utf8)) }
                return nil
            }
        }
    }

    @Test func importsTheLiveListingAndScreenshots() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "import-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: root) }
        // A stale shot from an earlier import is replaced, not kept beside the new ones.
        let phone = root + "/.joiner/store/en-US/iphone-6.9"
        try FileManager.default.createDirectory(atPath: phone, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: URL(fileURLWithPath: phone + "/05.png"))

        let http = fake()
        let r = try await StoreImport.run(asc: AppStoreConnect(credentials: creds, http: http), appID: "42", root: root)
        #expect(r.version == "1.4")   // the live version, not the newer draft
        #expect(r.locales == ["de-DE", "en-US"])
        #expect(r.screenshots == 2 && r.skipped == 1)

        #expect(try FileManager.default.contentsOfDirectory(atPath: phone).sorted() == ["01.png"])
        #expect(FileManager.default.contents(atPath: phone + "/01.png") == Data("/a/1320x2868bb.png".utf8))
        #expect(FileManager.default.fileExists(atPath: root + "/.joiner/store/en-US/ipad-13/01.png"))
        // Images come from Apple's public CDN; the API token only goes to the API.
        #expect(http.requests.filter { $0.url.host == "img.example" }.allSatisfy { $0.headers["Authorization"] == nil })

        let listing = StoreProjectFiles.readListing(root: root)
        #expect(listing["en-US"] == LocaleListing(name: "Bible for Me", subtitle: "Read every day", keywords: "bible,daily", description: "Read daily."))
        #expect(listing["de-DE"]?.description == "Täglich lesen.")
        #expect(StoreProjectFiles.readConfig(root: root).ascAppId == "42")
    }

    @Test func findsTheBundleIDInASubfolderProject() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "bundle-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: root) }
        try FileManager.default.createDirectory(atPath: root + "/Ember", withIntermediateDirectories: true)
        try """
            targets:
              Ember:
                settings:
                  PRODUCT_BUNDLE_IDENTIFIER: com.x.bible
              EmberWidget:
                settings:
                  PRODUCT_BUNDLE_IDENTIFIER: com.x.bible.widget
              EmberTests:
                settings:
                  PRODUCT_BUNDLE_IDENTIFIER: com.x.bible.tests
            """.write(toFile: root + "/Ember/project.yml", atomically: true, encoding: .utf8)
        #expect(StoreImport.bundleIDs(root: root) == ["com.x.bible"])
    }

    @Test func imageURLFillsApplesTemplate() {
        #expect(ASCScreenshot.imageURL(template: "https://i.example/{w}x{h}bb.{f}", width: 10, height: 20)?.absoluteString
                == "https://i.example/10x20bb.png")
        #expect(ASCScreenshot.imageURL(template: nil, width: 10, height: 20) == nil)
        #expect(StoreImport.folder(for: "APP_IPHONE_67") == "iphone-6.9")
        #expect(StoreImport.folder(for: "APP_IPHONE_55") == "app_iphone_55")
    }
}
