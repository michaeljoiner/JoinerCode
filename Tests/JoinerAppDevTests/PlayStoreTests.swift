import Foundation
import Security
import Testing
@testable import JoinerAppDev

@Suite struct PlayStoreTests {
    static func rsaPEM() throws -> String {
        var err: Unmanaged<CFError>?
        let attrs: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048]
        let key = try #require(SecKeyCreateRandomKey(attrs as CFDictionary, &err))
        let der = try #require(SecKeyCopyExternalRepresentation(key, &err) as Data?)
        let b64 = der.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        return "-----BEGIN RSA PRIVATE KEY-----\n\(b64)\n-----END RSA PRIVATE KEY-----\n"
    }

    static func account() throws -> PlayServiceAccount {
        let o: [String: Any] = ["type": "service_account", "client_email": "bot@proj.iam.gserviceaccount.com", "private_key": try rsaPEM(),
                                "token_uri": "https://oauth2.example/token", "project_id": "proj"]
        return try PlayServiceAccount.parse(JSONSerialization.data(withJSONObject: o))
    }

    @Test func parseRejectsWrongFilesAndHidesKey() throws {
        #expect(throws: AppDevError.self) { try PlayServiceAccount.parse(Data("nope".utf8)) }
        #expect(throws: AppDevError.self) { try PlayServiceAccount.parse(Data(#"{"type":"authorized_user"}"#.utf8)) }
        #expect(throws: AppDevError.self) { try PlayServiceAccount.parse(Data(#"{"type":"service_account","client_email":"a@b"}"#.utf8)) }
        let a = try Self.account()
        #expect(a.clientEmail.hasSuffix("iam.gserviceaccount.com") && !"\(a)".contains("BEGIN"))
    }

    @Test func assertionHasRS256ClaimsForPlayScope() throws {
        let jwt = try PlayJWT.assertion(try Self.account(), now: Date(timeIntervalSince1970: 1_700_000_000))
        let parts = jwt.split(separator: ".").map(String.init)
        #expect(parts.count == 3)
        let claimData = try #require(ASCJWT.decodeBase64url(parts[1]))
        let claims = try #require(try JSONSerialization.jsonObject(with: claimData) as? [String: Any])
        #expect(claims["scope"] as? String == PlayJWT.scope && claims["aud"] as? String == "https://oauth2.example/token")
        #expect(claims["exp"] as? Int == 1_700_003_600)
    }

    @Test func listingTextRespectsPlayLimits() {
        let l = LocaleListing(name: String(repeating: "n", count: 50), subtitle: String(repeating: "s", count: 100), keywords: "", promotionalText: "", description: String(repeating: "d", count: 5000), whatsNew: "")
        let t = PlayListingText.from(l)
        #expect(t.title.count == 30 && t.shortDescription.count == 80 && t.fullDescription.count == 4000)
    }

    @Test func androidImagesGoToSlotsAndAppleFoldersAreLeftOut() {
        func img(_ folder: String, _ name: String, _ w: Int, _ h: Int) -> StoreImage {
            StoreImage(path: "/s/en-US/\(folder)/\(name)", locale: "en-US", deviceFolder: folder, size: PixelSize(w, h), hasAlpha: false, framed: false)
        }
        let slots = PlayStoreUpload.imageSlots([img("Pixel 9", "01.png", 1080, 2400), img("Pixel Tablet", "01.png", 1600, 2560), img("iPhone 17", "01.png", 1320, 2868)])
        #expect(slots["en-US"]?[.phoneScreenshots]?.count == 1 && slots["en-US"]?[.tenInchScreenshots]?.count == 1)
        #expect(slots["en-US"]?.count == 2)
    }

    @Test func publishFlowOpensEditUploadsAndCommits() async throws {
        let http = RoutedHTTP { r in
            let p = r.url.path
            if r.url.host == "oauth2.example" { return json(#"{"access_token":"tok","expires_in":3600}"#) }
            if r.method == "POST", p.hasSuffix("/edits") { return json(#"{"id":"edit1"}"#) }
            if r.method == "PATCH" || r.method == "DELETE" || r.method == "POST" { return json("{}") }
            return nil
        }
        let pub = GooglePlayPublisher(account: try Self.account(), http: http)
        func image(_ n: String) -> StoreImage { StoreImage(path: "/s/en-US/Pixel 9/\(n)", locale: "en-US", deviceFolder: "Pixel 9", size: PixelSize(1080, 2400), hasAlpha: false, framed: false) }
        let slots = ["en-US": [PlayImageType.phoneScreenshots: [image("01.png"), image("02.png")]]]
        let lines = try await PlayStoreUpload.run(publisher: pub, package: "com.x.app",
                                                  listing: ["en-US": LocaleListing(name: "Rest", subtitle: "", keywords: "", promotionalText: "", description: "Desc", whatsNew: "")],
                                                  slots: slots, readFile: { _ in Data([9]) })
        #expect(lines.last?.contains("Committed") == true)
        let order = http.requests.filter { $0.url.host != "oauth2.example" }.map { "\($0.method) \($0.url.path)" }
        #expect(order.first == "POST /androidpublisher/v3/applications/com.x.app/edits")
        #expect(order.last?.hasSuffix("edit1:commit") == true)
        #expect(http.matching("POST", "phoneScreenshots").count == 2)
        #expect(http.requests.filter { $0.url.path.contains("/upload/") }.allSatisfy { $0.headers["Authorization"] == "Bearer tok" })
    }

    @Test func failedUploadDeletesTheEdit() async throws {
        let http = RoutedHTTP { r in
            if r.url.host == "oauth2.example" { return json(#"{"access_token":"tok","expires_in":3600}"#) }
            if r.method == "POST", r.url.path.hasSuffix("/edits") { return json(#"{"id":"edit1"}"#) }
            if r.method == "PATCH" { return HTTPResponse(status: 400, body: Data(#"{"error":{"message":"bad title"}}"#.utf8)) }
            return json("{}")
        }
        let pub = GooglePlayPublisher(account: try Self.account(), http: http)
        await #expect(throws: AppDevError.self) {
            _ = try await PlayStoreUpload.run(publisher: pub, package: "com.x.app",
                                              listing: ["en-US": LocaleListing(name: "R", subtitle: "", keywords: "", promotionalText: "", description: "D", whatsNew: "")], slots: [:])
        }
        #expect(http.matching("DELETE", "/edits/edit1").count == 1 && http.matching("POST", ":commit").isEmpty)
    }
}
