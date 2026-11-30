import CryptoKit
import Foundation
import Testing
@testable import JoinerAppDev

final class FakeHTTP: HTTPClient, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var requests: [HTTPRequest] = []
    var responses: [HTTPResponse] = []
    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        return lock.withLock {
            requests.append(request)
            return responses.isEmpty ? HTTPResponse(status: 200, body: Data(#"{"data":[]}"#.utf8)) : responses.removeFirst()
        }
    }
}

func json(_ s: String, status: Int = 200, headers: [String: String] = [:]) -> HTTPResponse {
    HTTPResponse(status: status, headers: headers, body: Data(s.utf8))
}

@Suite struct ASCTests {
    let key = P256.Signing.PrivateKey()
    var creds: ASCCredentials { ASCCredentials(keyID: "KEY123", issuerID: "ISS-1", privateKeyPEM: key.pemRepresentation) }

    @Test func jwtShapeAndSignature() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let t = try ASCJWT.makeToken(creds, now: now)
        let parts = t.split(separator: ".").map(String.init)
        #expect(parts.count == 3)
        let hd = try #require(ASCJWT.decodeBase64url(parts[0]))
        let cd = try #require(ASCJWT.decodeBase64url(parts[1]))
        let h = try #require(try JSONSerialization.jsonObject(with: hd) as? [String: Any])
        let c = try #require(try JSONSerialization.jsonObject(with: cd) as? [String: Any])
        #expect(h["alg"] as? String == "ES256" && h["kid"] as? String == "KEY123" && h["typ"] as? String == "JWT")
        #expect(c["iss"] as? String == "ISS-1" && c["aud"] as? String == "appstoreconnect-v1")
        #expect(c["iat"] as? Int == 1_700_000_000)
        let exp = try #require(c["exp"] as? Int)
        #expect(exp - 1_700_000_000 <= 20 * 60)
        #expect(ASCJWT.verify(t, publicKey: key.publicKey))
        #expect(!ASCJWT.verify(t, publicKey: P256.Signing.PrivateKey().publicKey))
    }

    @Test func individualKeyUsesSub() throws {
        let c = ASCCredentials(keyID: "K", issuerID: nil, privateKeyPEM: key.pemRepresentation)
        let t = try ASCJWT.makeToken(c)
        let cd = try #require(ASCJWT.decodeBase64url(String(t.split(separator: ".")[1])))
        let claims = try #require(try JSONSerialization.jsonObject(with: cd) as? [String: Any])
        #expect(claims["sub"] as? String == "user" && claims["iss"] == nil)
    }

    @Test func tokenCachedThenRefreshed() throws {
        let box = ClockBox()
        let p = ASCTokenProvider(creds, clock: { box.now })
        let a = try p.token()
        box.now = box.now.addingTimeInterval(600)
        #expect(try p.token() == a)
        box.now = box.now.addingTimeInterval(600)
        #expect(try p.token() != a)
    }

    @Test func credentialsNeverPrintKey() {
        #expect(!"\(creds)".contains("BEGIN"))
    }

    @Test func paginationFollowsNext() async throws {
        let http = FakeHTTP()
        http.responses = [
            json(#"{"data":[{"id":"1","type":"apps","attributes":{"name":"A","bundleId":"x.a"}}],"links":{"next":"https://api.appstoreconnect.apple.com/v1/apps?cursor=2"}}"#),
            json(#"{"data":[{"id":"2","type":"apps","attributes":{"name":"B","bundleId":"x.b"}}]}"#),
        ]
        let asc = AppStoreConnect(credentials: creds, http: http)
        let apps = try await asc.listApps()
        #expect(apps.map(\.name) == ["A", "B"])
        #expect(http.requests.count == 2)
        #expect(http.requests[0].headers["Authorization"]?.hasPrefix("Bearer ") == true)
        #expect(http.requests[1].url.absoluteString.contains("cursor=2"))
    }

    @Test func retriesOn429WithRetryAfter() async throws {
        let http = FakeHTTP()
        http.responses = [json("{}", status: 429, headers: ["retry-after": "7"]), json(#"{"data":[]}"#)]
        let slept = SleepLog()
        let asc = AppStoreConnect(credentials: creds, http: http, sleep: { slept.add($0) })
        _ = try await asc.listApps()
        #expect(slept.values == [7])
        #expect(http.requests.count == 2)
    }

    @Test func errorBodyParsed() async {
        let http = FakeHTTP()
        http.responses = [json(#"{"errors":[{"status":"409","code":"ENTITY_ERROR","title":"Bad","detail":"subtitle too long"}]}"#, status: 409)]
        let asc = AppStoreConnect(credentials: creds, http: http)
        do { _ = try await asc.listApps(); Issue.record("expected throw") }
        catch let AppDevError.asc(status, errs) { #expect(status == 409 && errs.first?.detail == "subtitle too long") }
        catch { Issue.record("wrong error \(error)") }
    }

    @Test func screenshotUploadReservationPutCommit() async throws {
        let http = FakeHTTP()
        let reservation = #"{"data":{"id":"SS1","type":"appScreenshots","attributes":{"uploadOperations":[{"method":"PUT","url":"https://up.example/a","offset":0,"length":3,"requestHeaders":[{"name":"Content-Type","value":"image/png"}]},{"method":"PUT","url":"https://up.example/b","offset":3,"length":2,"requestHeaders":[]}]}}}"#
        http.responses = [json(reservation, status: 201), HTTPResponse(status: 200), HTTPResponse(status: 200), json(#"{"data":{"id":"SS1","type":"appScreenshots"}}"#)]
        let asc = AppStoreConnect(credentials: creds, http: http)
        let data = Data([1, 2, 3, 4, 5])
        let r = try await asc.uploadScreenshot(setID: "SET", fileName: "a.png", data: data)
        #expect(r.id == "SS1")
        #expect(http.requests.count == 4)
        #expect(http.requests[1].body == Data([1, 2, 3]) && http.requests[2].body == Data([4, 5]))
        #expect(http.requests[1].headers["Authorization"] == nil)
        let md5 = Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
        #expect(String(decoding: http.requests[3].body ?? Data(), as: UTF8.self).contains(md5))
        #expect(http.requests[3].method == "PATCH")
    }

    @Test func localizationUpdateBody() async throws {
        let http = FakeHTTP()
        let asc = AppStoreConnect(credentials: creds, http: http)
        try await asc.updateVersionLocalization(id: "L1", VersionLocalizationUpdate(keywords: "a,b", promotionalText: "hi"))
        let r = http.requests[0]
        #expect(r.method == "PATCH" && r.url.path == "/v1/appStoreVersionLocalizations/L1")
        let b = String(decoding: r.body ?? Data(), as: UTF8.self)
        #expect(b.contains("\"keywords\":\"a,b\"") && b.contains("\"id\":\"L1\"") && !b.contains("description"))
    }
}

final class ClockBox: @unchecked Sendable { var now = Date(timeIntervalSince1970: 1_700_000_000) }
final class SleepLog: @unchecked Sendable {
    private let l = NSLock(); private var v: [TimeInterval] = []
    func add(_ x: TimeInterval) { l.lock(); v.append(x); l.unlock() }
    var values: [TimeInterval] { l.lock(); defer { l.unlock() }; return v }
}
