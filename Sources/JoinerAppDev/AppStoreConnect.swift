import Foundation
import CryptoKit

public struct HTTPRequest: Sendable, Equatable {
    public var method: String
    public var url: URL
    public var headers: [String: String]
    public var body: Data?
    public init(method: String, url: URL, headers: [String: String] = [:], body: Data? = nil) {
        self.method = method; self.url = url; self.headers = headers; self.body = body
    }
}

public struct HTTPResponse: Sendable, Equatable {
    public var status: Int
    public var headers: [String: String]
    public var body: Data
    public init(status: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.status = status; self.headers = headers; self.body = body
    }
}

public protocol HTTPClient: Sendable {
    func send(_ request: HTTPRequest) async throws -> HTTPResponse
}

public struct URLSessionHTTPClient: HTTPClient {
    public init() {}
    public func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        var r = URLRequest(url: request.url)
        r.httpMethod = request.method
        r.httpBody = request.body
        r.timeoutInterval = 120
        for (k, v) in request.headers { r.setValue(v, forHTTPHeaderField: k) }
        let (data, resp) = try await URLSession.shared.data(for: r)
        guard let h = resp as? HTTPURLResponse else { throw AppDevError.http(status: 0, body: "no HTTP response") }
        var headers: [String: String] = [:]
        for (k, v) in h.allHeaderFields { headers[String(describing: k).lowercased()] = String(describing: v) }
        return HTTPResponse(status: h.statusCode, headers: headers, body: data)
    }
}

public struct ScreenshotUploadResult: Sendable, Equatable { public var id: String; public var fileName: String }

public actor AppStoreConnect {
    public static let baseURL = URL(string: "https://api.appstoreconnect.apple.com")!

    private let http: any HTTPClient
    private let tokens: ASCTokenProvider
    private let sleep: @Sendable (TimeInterval) async -> Void
    private let maxRetries: Int

    public init(credentials: ASCCredentials, http: any HTTPClient = URLSessionHTTPClient(), maxRetries: Int = 4,
                clock: @escaping @Sendable () -> Date = { .now },
                sleep: @escaping @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) }) {
        self.http = http; self.tokens = ASCTokenProvider(credentials, clock: clock)
        self.sleep = sleep; self.maxRetries = maxRetries
    }

    // MARK: Transport

    func url(_ path: String, _ query: [(String, String)] = []) throws -> URL {
        guard var c = URLComponents(url: Self.baseURL, resolvingAgainstBaseURL: false) else { throw AppDevError.invalid("base url") }
        c.path = path
        if !query.isEmpty { c.queryItems = query.map { URLQueryItem(name: $0.0, value: $0.1) } }
        guard let u = c.url else { throw AppDevError.invalid("bad path \(path)") }
        return u
    }

    /// Sends with auth. Retries with backoff (honors Retry-After): transport errors and 429 for every
    /// method, 5xx for everything except POST (a POST that reached the server may have created
    /// something). Refreshes the token once on 401.
    func send(_ method: String, _ url: URL, body: Data? = nil, accept: String = "application/json") async throws -> HTTPResponse {
        var attempt = 0
        var refreshed = false
        while true {
            var headers = ["Authorization": "Bearer " + (try tokens.token()), "Accept": accept]
            if body != nil { headers["Content-Type"] = "application/json" }
            let resp: HTTPResponse
            do { resp = try await http.send(HTTPRequest(method: method, url: url, headers: headers, body: body)) }
            catch {
                guard HTTPRetry.isTransient(error), attempt < maxRetries else { throw error }
                await sleep(HTTPRetry.backoff(attempt: attempt))
                attempt += 1
                continue
            }
            switch resp.status {
            case 200..<300: return resp
            case 401 where !refreshed:
                refreshed = true; tokens.invalidate()
            case let s where HTTPRetry.shouldRetry(status: s, method: method):
                guard attempt < maxRetries else { throw Self.error(resp) }
                let retryAfter = resp.headers.first { $0.key.lowercased() == "retry-after" }.flatMap { Double($0.value) }
                await sleep(HTTPRetry.backoff(attempt: attempt, retryAfter: retryAfter))
                attempt += 1
            default: throw Self.error(resp)
            }
        }
    }

    static func error(_ r: HTTPResponse) -> AppDevError {
        struct Body: Decodable { var errors: [ASCError]? }
        if let b = try? JSONDecoder().decode(Body.self, from: r.body), let e = b.errors, !e.isEmpty {
            return .asc(status: r.status, errors: e)
        }
        return .http(status: r.status, body: String(decoding: r.body.prefix(500), as: UTF8.self))
    }

    func get(_ path: String, _ query: [(String, String)] = []) async throws -> ASCDocument {
        try decode(try await send("GET", url(path, query)).body)
    }

    /// Follows `links.next` to the end (bounded by `maxPages`), or until `maxResults` are collected.
    /// A `next` link that points anywhere but the API host is ignored, so the bearer token never leaves Apple.
    func getAll(_ path: String, _ query: [(String, String)] = [], maxPages: Int = 50, maxResults: Int? = nil) async throws -> [ASCResource] {
        var results: [ASCResource] = []
        var next: URL? = try url(path, query.contains { $0.0 == "limit" } ? query : query + [("limit", "200")])
        var pages = 0
        while let u = next, pages < maxPages {
            let doc: ASCDocument = try decode(try await send("GET", u).body)
            results += doc.data
            if let maxResults, results.count >= maxResults { return Array(results.prefix(maxResults)) }
            next = doc.next.flatMap(URL.init(string:)).flatMap { $0.host == Self.baseURL.host && $0.scheme == "https" ? $0 : nil }
            pages += 1
        }
        return results
    }

    func decode(_ data: Data) throws -> ASCDocument {
        do { return try JSONDecoder().decode(ASCDocument.self, from: data) }
        catch { throw AppDevError.parse("App Store Connect response: \(error)") }
    }

    func body(_ type: String, id: String? = nil, attributes: [String: String]? = nil, relationships: [String: (String, String)] = [:]) throws -> Data {
        var data: [String: Any] = ["type": type]
        if let id { data["id"] = id }
        if let attributes { data["attributes"] = attributes }
        if !relationships.isEmpty {
            data["relationships"] = relationships.mapValues { ["data": ["type": $0.0, "id": $0.1]] }
        }
        return try JSONSerialization.data(withJSONObject: ["data": data], options: [.sortedKeys])
    }

    // MARK: Apps

    public func listApps() async throws -> [ASCApp] { try await getAll("/v1/apps").map(ASCApp.init) }
    public func app(id: String) async throws -> ASCApp {
        guard let r = try await get("/v1/apps/\(id)").data.first else { throw AppDevError.parse("app \(id) not found") }
        return ASCApp(r)
    }

    public func appInfos(appID: String) async throws -> [ASCResource] { try await getAll("/v1/apps/\(appID)/appInfos") }

    // MARK: Builds and TestFlight

    public func builds(appID: String, limit: Int = 25) async throws -> [ASCBuild] {
        try await get("/v1/builds", [("filter[app]", appID), ("sort", "-uploadedDate"), ("limit", String(limit))]).data.map(ASCBuild.init)
    }
    public func betaGroups(appID: String) async throws -> [ASCBetaGroup] {
        try await getAll("/v1/apps/\(appID)/betaGroups").map(ASCBetaGroup.init)
    }
    public func addBuild(_ buildID: String, toGroup groupID: String) async throws {
        let b = try JSONSerialization.data(withJSONObject: ["data": [["type": "builds", "id": buildID]]])
        _ = try await send("POST", url("/v1/betaGroups/\(groupID)/relationships/builds"), body: b)
    }
    public func betaBuildLocalizations(buildID: String) async throws -> [ASCResource] {
        try await getAll("/v1/builds/\(buildID)/betaBuildLocalizations")
    }
    /// Sets "What to Test" for one locale, creating the localization if needed.
    public func setWhatToTest(buildID: String, locale: String, text: String) async throws {
        let existing = try await betaBuildLocalizations(buildID: buildID).first { $0.str("locale") == locale }
        if let existing {
            _ = try await send("PATCH", url("/v1/betaBuildLocalizations/\(existing.id)"),
                               body: body("betaBuildLocalizations", id: existing.id, attributes: ["whatsNew": text]))
        } else {
            _ = try await send("POST", url("/v1/betaBuildLocalizations"),
                               body: body("betaBuildLocalizations", attributes: ["locale": locale, "whatsNew": text],
                                          relationships: ["build": ("builds", buildID)]))
        }
    }

    // MARK: Store listing

    public func versions(appID: String) async throws -> [ASCVersion] {
        try await getAll("/v1/apps/\(appID)/appStoreVersions").map(ASCVersion.init)
    }
    public func versionLocalizations(versionID: String) async throws -> [ASCVersionLocalization] {
        try await getAll("/v1/appStoreVersions/\(versionID)/appStoreVersionLocalizations").map(ASCVersionLocalization.init)
    }
    public func updateVersionLocalization(id: String, _ u: VersionLocalizationUpdate) async throws {
        _ = try await send("PATCH", url("/v1/appStoreVersionLocalizations/\(id)"),
                           body: body("appStoreVersionLocalizations", id: id, attributes: u.attributes))
    }
    @discardableResult
    public func createVersionLocalization(versionID: String, locale: String, _ u: VersionLocalizationUpdate) async throws -> ASCVersionLocalization {
        var attrs = u.attributes; attrs["locale"] = locale
        let r = try await send("POST", url("/v1/appStoreVersionLocalizations"),
                               body: body("appStoreVersionLocalizations", attributes: attrs, relationships: ["appStoreVersion": ("appStoreVersions", versionID)]))
        guard let res = try decode(r.body).data.first else { throw AppDevError.parse("no version localization returned") }
        return ASCVersionLocalization(res)
    }
    public func infoLocalizations(appInfoID: String) async throws -> [ASCInfoLocalization] {
        try await getAll("/v1/appInfos/\(appInfoID)/appInfoLocalizations").map(ASCInfoLocalization.init)
    }
    public func updateInfoLocalization(id: String, _ u: InfoLocalizationUpdate) async throws {
        _ = try await send("PATCH", url("/v1/appInfoLocalizations/\(id)"),
                           body: body("appInfoLocalizations", id: id, attributes: u.attributes))
    }
    public func createInfoLocalization(appInfoID: String, locale: String, _ u: InfoLocalizationUpdate) async throws {
        var attrs = u.attributes; attrs["locale"] = locale
        _ = try await send("POST", url("/v1/appInfoLocalizations"),
                           body: body("appInfoLocalizations", attributes: attrs, relationships: ["appInfo": ("appInfos", appInfoID)]))
    }

    // MARK: Screenshots

    public func screenshotSets(localizationID: String) async throws -> [ASCScreenshotSet] {
        try await getAll("/v1/appStoreVersionLocalizations/\(localizationID)/appScreenshotSets").map(ASCScreenshotSet.init)
    }
    public func createScreenshotSet(localizationID: String, displayType: String) async throws -> ASCScreenshotSet {
        let r = try await send("POST", url("/v1/appScreenshotSets"),
                               body: body("appScreenshotSets", attributes: ["screenshotDisplayType": displayType],
                                          relationships: ["appStoreVersionLocalization": ("appStoreVersionLocalizations", localizationID)]))
        guard let res = try decode(r.body).data.first else { throw AppDevError.parse("no screenshot set returned") }
        return ASCScreenshotSet(res)
    }
    public func screenshots(setID: String) async throws -> [ASCScreenshot] {
        try await getAll("/v1/appScreenshotSets/\(setID)/appScreenshots").map(ASCScreenshot.init)
    }
    /// Downloads a processed screenshot. The image URL is public, so no token is sent.
    public func download(_ url: URL) async throws -> Data {
        let r = try await http.send(HTTPRequest(method: "GET", url: url))
        guard (200..<300).contains(r.status) else { throw AppDevError.http(status: r.status, body: String(decoding: r.body.prefix(300), as: UTF8.self)) }
        return r.body
    }
    public func deleteScreenshot(id: String) async throws { _ = try await send("DELETE", url("/v1/appScreenshots/\(id)")) }

    public func reorderScreenshots(setID: String, ids: [String]) async throws {
        let b = try JSONSerialization.data(withJSONObject: ["data": ids.map { ["type": "appScreenshots", "id": $0] }])
        _ = try await send("PATCH", url("/v1/appScreenshotSets/\(setID)/relationships/appScreenshots"), body: b)
    }

    /// Reserve, PUT each part, then commit with the MD5 of the file.
    public func uploadScreenshot(setID: String, fileName: String, data: Data) async throws -> ScreenshotUploadResult {
        let reserve = try await send("POST", url("/v1/appScreenshots"),
                                     body: JSONSerialization.data(withJSONObject: ["data": [
                                        "type": "appScreenshots",
                                        "attributes": ["fileName": fileName, "fileSize": data.count],
                                        "relationships": ["appScreenshotSet": ["data": ["type": "appScreenshotSets", "id": setID]]],
                                     ] as [String: Any]]))
        guard let res = try decode(reserve.body).data.first else { throw AppDevError.parse("no screenshot reservation returned") }
        try await performUploadOperations(res.attributes["uploadOperations"]?.array ?? [], totalSize: data.count) { offset, length in
            data.subdata(in: offset..<(offset + length))
        }
        let md5 = Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let commit = try JSONSerialization.data(withJSONObject: ["data": [
            "type": "appScreenshots", "id": res.id,
            "attributes": ["uploaded": true, "sourceFileChecksum": md5],
        ] as [String: Any]])
        _ = try await send("PATCH", url("/v1/appScreenshots/\(res.id)"), body: commit)
        return ScreenshotUploadResult(id: res.id, fileName: fileName)
    }

    /// PUTs each part of a reservation to its pre-signed URL. `chunk(offset, length)` supplies the bytes
    /// (read one part at a time, in order). Each part retries transport errors, 429 and 5xx with backoff;
    /// `concurrency` parts upload at once (Apple allows several).
    func performUploadOperations(_ ops: [JSONValue], totalSize: Int, concurrency: Int = 1,
                                 chunk: (Int, Int) throws -> Data) async throws {
        guard !ops.isEmpty else { throw AppDevError.parse("reservation has no uploadOperations") }
        let http = self.http, sleep = self.sleep, maxRetries = self.maxRetries
        try await withThrowingTaskGroup(of: Void.self) { group in
            var inFlight = 0
            for op in ops {
                guard let method = op["method"]?.string, let urlStr = op["url"]?.string, let u = URL(string: urlStr),
                      let offset = op["offset"]?.int, let length = op["length"]?.int, offset >= 0, length >= 0, offset + length <= totalSize else {
                    throw AppDevError.parse("malformed upload operation")
                }
                var headers: [String: String] = [:]
                for h in op["requestHeaders"]?.array ?? [] { if let n = h["name"]?.string, let v = h["value"]?.string { headers[n] = v } }
                // Upload URLs are pre-signed: no Authorization header.
                let request = HTTPRequest(method: method, url: u, headers: headers, body: try chunk(offset, length))
                if inFlight >= max(1, concurrency) { _ = try await group.next(); inFlight -= 1 }
                group.addTask { try await Self.sendPart(request, http: http, sleep: sleep, maxRetries: maxRetries) }
                inFlight += 1
            }
            try await group.waitForAll()
        }
    }

    static func sendPart(_ request: HTTPRequest, http: any HTTPClient, sleep: @escaping @Sendable (TimeInterval) async -> Void,
                         maxRetries: Int) async throws {
        var attempt = 0
        while true {
            let part: HTTPResponse
            do { part = try await http.send(request) }
            catch {
                guard HTTPRetry.isTransient(error), attempt < maxRetries else { throw error }
                await sleep(HTTPRetry.backoff(attempt: attempt)); attempt += 1; continue
            }
            if (200..<300).contains(part.status) { return }
            // The pre-signed PUT is idempotent, so 5xx is safe to repeat here.
            if (part.status == 429 || (500..<600).contains(part.status)) && attempt < maxRetries {
                await sleep(HTTPRetry.backoff(attempt: attempt)); attempt += 1; continue
            }
            throw AppDevError.http(status: part.status, body: String(decoding: part.body.prefix(300), as: UTF8.self))
        }
    }

    // MARK: Reviews

    public func reviews(appID: String, sortNewestFirst: Bool = true, limit: Int = 200) async throws -> [ASCReview] {
        try await getAll("/v1/apps/\(appID)/customerReviews", [("sort", sortNewestFirst ? "-createdDate" : "createdDate"), ("limit", String(min(max(limit, 1), 200)))],
                         maxResults: limit).map(ASCReview.init)
    }
    public func respond(toReview reviewID: String, text: String) async throws {
        _ = try await send("POST", url("/v1/customerReviewResponses"),
                           body: body("customerReviewResponses", attributes: ["responseBody": text],
                                      relationships: ["review": ("customerReviews", reviewID)]))
    }

    // MARK: Read-only availability and pricing

    public func availability(appID: String) async throws -> [ASCResource] { try await get("/v1/apps/\(appID)/appAvailabilityV2").data }
    public func priceSchedule(appID: String) async throws -> [ASCResource] { try await get("/v1/apps/\(appID)/appPriceSchedule").data }

    // MARK: Reports (stubs)

    /// Raw gzip TSV from /v1/salesReports. Caller decompresses.
    public func salesReport(vendorNumber: String, frequency: String = "DAILY", reportDate: String, reportType: String = "SALES", subType: String = "SUMMARY") async throws -> Data {
        try await send("GET", url("/v1/salesReports", [
            ("filter[vendorNumber]", vendorNumber), ("filter[frequency]", frequency), ("filter[reportDate]", reportDate),
            ("filter[reportType]", reportType), ("filter[reportSubType]", subType), ("filter[version]", "1_1"),
        ]), accept: "application/a-gzip").body
    }
    /// Starts analytics reporting for an app (accessType ONGOING or ONE_TIME_SNAPSHOT).
    public func requestAnalyticsReport(appID: String, accessType: String = "ONGOING") async throws -> String {
        let r = try await send("POST", url("/v1/analyticsReportRequests"),
                               body: body("analyticsReportRequests", attributes: ["accessType": accessType], relationships: ["app": ("apps", appID)]))
        return try decode(r.body).data.first?.id ?? ""
    }
}
