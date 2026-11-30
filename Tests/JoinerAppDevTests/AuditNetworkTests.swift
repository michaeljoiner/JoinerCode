import CryptoKit
import Foundation
import Testing
@testable import JoinerAppDev

/// Plays a script: each request gets the next step, which can throw.
final class ScriptedHTTP: HTTPClient, @unchecked Sendable {
    enum Step { case respond(HTTPResponse), fail(URLError.Code) }
    private let lock = NSLock()
    private var steps: [Step]
    private(set) var requests: [HTTPRequest] = []
    init(_ steps: [Step]) { self.steps = steps }
    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        let step: Step? = lock.withLock { requests.append(request); return steps.isEmpty ? nil : steps.removeFirst() }
        switch step {
        case .fail(let c)?: throw URLError(c)
        case .respond(let r)?: return r
        case nil: return HTTPResponse(status: 200, body: Data(#"{"data":[]}"#.utf8))
        }
    }
}

@Suite struct AuditNetworkTests {
    static let key = P256.Signing.PrivateKey()
    let creds = ASCCredentials(keyID: "K", issuerID: "I", privateKeyPEM: key.pemRepresentation)
    func asc(_ http: any HTTPClient) -> AppStoreConnect { AppStoreConnect(credentials: creds, http: http, sleep: { _ in }) }

    @Test func getRetriesTransportErrorsAnd5xx() async throws {
        let http = ScriptedHTTP([.fail(.timedOut), .respond(json("{}", status: 503)), .respond(json(#"{"data":[]}"#))])
        _ = try await asc(http).firstApps()
        #expect(http.requests.count == 3)
    }

    @Test func postIsNotRetriedOn5xxButIsOn429AndConnectionFailure() async throws {
        let http500 = ScriptedHTTP([.respond(json("{}", status: 500)), .respond(json("{}"))])
        await #expect(throws: AppDevError.self) { try await asc(http500).respond(toReview: "R", text: "hi") }
        #expect(http500.requests.count == 1)
        let http429 = ScriptedHTTP([.respond(json("{}", status: 429)), .fail(.cannotConnectToHost), .respond(json("{}"))])
        try await asc(http429).respond(toReview: "R", text: "hi")
        #expect(http429.requests.count == 3)
    }

    @Test func nonTransientErrorsAreNotRetried() async {
        let http = ScriptedHTTP([.fail(.badURL)])
        await #expect(throws: (any Error).self) { _ = try await asc(http).firstApps() }
        #expect(http.requests.count == 1)
    }

    @Test func uploadChunkRetriesOn5xxAndDrops() async throws {
        let reservation = #"{"data":{"id":"SS1","type":"appScreenshots","attributes":{"uploadOperations":[{"method":"PUT","url":"https://up.example/a","offset":0,"length":2,"requestHeaders":[]}]}}}"#
        let http = ScriptedHTTP([.respond(json(reservation, status: 201)), .fail(.networkConnectionLost), .respond(HTTPResponse(status: 502)),
                                 .respond(HTTPResponse(status: 200)), .respond(json(#"{"data":{"id":"SS1","type":"appScreenshots"}}"#))])
        let r = try await asc(http).uploadScreenshot(setID: "S", fileName: "a.png", data: Data([1, 2]))
        #expect(r.id == "SS1")
        #expect(http.requests.filter { $0.method == "PUT" }.count == 3)
        #expect(http.requests.last?.method == "PATCH")
    }

    @Test func nextLinkToAnotherHostIsNotFollowedAndNeverGetsTheToken() async throws {
        let http = ScriptedHTTP([.respond(json(#"{"data":[{"id":"1","type":"apps","attributes":{}}],"links":{"next":"https://evil.example/v1/apps?cursor=2"}}"#))])
        let apps = try await asc(http).listApps()
        #expect(apps.count == 1 && http.requests.count == 1)
    }

    @Test func reviewsStopAtTheLimit() async throws {
        let items = (1...5).map { #"{"id":"\#($0)","type":"customerReviews","attributes":{}}"# }.joined(separator: ",")
        let http = ScriptedHTTP([.respond(json(#"{"data":[\#(items)],"links":{"next":"https://api.appstoreconnect.apple.com/v1/x?c=2"}}"#))])
        let r = try await asc(http).reviews(appID: "1", limit: 3)
        #expect(r.count == 3 && http.requests.count == 1)
    }

    @Test func salesReportAsksForGzip() async throws {
        let http = ScriptedHTTP([.respond(HTTPResponse(status: 200, body: Data([1])))])
        _ = try await asc(http).salesReport(vendorNumber: "V", reportDate: "2026-01-01")
        #expect(http.requests[0].headers["Accept"] == "application/a-gzip")
    }

    @Test func undecodableDataIsAnErrorNotAnEmptyList() async {
        let http = ScriptedHTTP([.respond(json(#"{"data":[{"type":"apps"}]}"#))])
        await #expect(throws: AppDevError.self) { _ = try await asc(http).listApps() }
        #expect(JSONValue.double(1e30).int == nil)
    }

    @Test func playRetriesAndRefreshesTheTokenOn401() async throws {
        let account = try PlayStoreTests.account()
        let tokenBody = json(#"{"access_token":"tok","expires_in":3600}"#)
        let http = ScriptedHTTP([.respond(tokenBody), .respond(json("{}", status: 401)), .respond(tokenBody),
                                 .fail(.timedOut), .respond(json(#"{"id":"edit9"}"#))])
        let play = GooglePlayPublisher(account: account, http: http, sleep: { _ in })
        let id = try await play.insertEdit(package: "com.x")
        #expect(id == "edit9")
        #expect(http.requests.filter { $0.url.host == "oauth2.example" }.count == 2)
    }
}

@Suite struct AuditValidationTests {
    @Test func localesAreCodesOnly() {
        for ok in ["en", "en-US", "zh-Hans-CN", "pt_BR", "es-419"] { #expect(SafeInput.isValidLocale(ok), "\(ok)") }
        for bad in ["../../x", "en/../x", "", "e", "en-", "en US", "en-US\n", "/etc", "en-US/../../x"] { #expect(!SafeInput.isValidLocale(bad), "\(bad)") }
    }

    @Test func planRejectsPathLikeLocales() {
        let json = #"{"bundleId":"a","devices":["d"],"locales":["../../x"],"screens":[{"name":"s"}]}"#
        #expect(throws: AppDevError.self) { try StoreCapturePlan.parse(json) }
    }

    @Test func capturePlanUsesTheRealLocaleArguments() throws {
        let plan = ScreenshotSpec.capturePlan(bundleID: "com.x", screens: [CaptureScreen(name: "a")], devices: [ScreenshotSpec.iPhone63],
                                              locales: ["ja", "zh-Hans-CN", "../bad"])
        let launches = plan.shots.compactMap { s -> [String]? in
            for case let .launch(_, args, _) in s.steps { return args }
            return nil
        }
        #expect(launches.count == 2)
        #expect(launches[0] == ["-AppleLanguages", "(ja)", "-AppleLocale", "ja"])
        #expect(launches[1] == ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"])
        #expect(plan.warnings.contains { $0.contains("bad") })
    }

    @Test func hostileAndroidStringsNeverReachAdb() async {
        let runner = FakeRunner()
        let adb = Adb(runner: runner)
        let evil = "x; rm -rf /sdcard/*"
        await #expect(throws: AppDevError.self) { try await adb.clearData("e", package: evil) }
        await #expect(throws: AppDevError.self) { try await adb.forceStop("e", package: "a$(reboot)") }
        await #expect(throws: AppDevError.self) { try await adb.grant("e", package: "com.x", permission: "p; reboot") }
        await #expect(throws: AppDevError.self) { try await adb.launch("e", package: "com.x", activity: ".A; reboot") }
        await #expect(throws: AppDevError.self) { try await adb.launch("e", package: evil) }
        await #expect(throws: AppDevError.self) { try await adb.keyEvent("e", "KEYCODE_BACK; id") }
        await #expect(throws: AppDevError.self) { try await adb.openDeepLink("e", url: "app://x", package: "a b") }
        #expect(runner.calls.isEmpty)
        try? await adb.grant("e", package: "com.x.app", permission: "android.permission.CAMERA")
        try? await adb.keyEvent("e", "KEYCODE_BACK")
        #expect(runner.calls.count == 2)
    }

    @Test func logcatForAPackageUsesItsPid() async throws {
        let runner = FakeRunner { s in s.arguments.contains("pidof") ? CommandResult(out: "1234\n") : CommandResult() }
        runner.streamLines = ["line"]
        var lines: [String] = []
        for try await l in Adb(runner: runner).logcat("e", package: "com.x") { lines.append(l) }
        #expect(lines == ["line"])
        #expect(runner.lastArgs.contains("--pid") && runner.lastArgs.contains("1234"))
    }
}
