import Testing
import Foundation
import Darwin
@testable import JoinerDaemonKit

@Suite struct HTTPHookTests {
    func request(path: String, token: String?, body: String) -> Data {
        var head = "POST \(path) HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\n"
        if let token { head += "X-Joiner-Token: \(token)\r\n" }
        return Data((head + "\r\n" + body).utf8)
    }

    @Test func parsesASessionAndEventAndWaitsForTheWholeBody() {
        let full = request(path: "/hook/abc-123/PostToolUse", token: "t", body: "{\"a\":1}")
        #expect(HTTPHookRequest.parse(full.prefix(40)) == .needMore)
        #expect(HTTPHookRequest.parse(full.dropLast(2)) == .needMore)
        guard case .parsed(let p) = HTTPHookRequest.parse(full) else { Issue.record("not parsed"); return }
        #expect(p.sessionID == "abc-123" && p.event == "PostToolUse" && p.token == "t" && String(decoding: p.body, as: UTF8.self) == "{\"a\":1}")
    }

    @Test func refusesOtherPathsMethodsAndOversizedBodies() {
        #expect(HTTPHookRequest.parse(request(path: "/hook/abc/PreToolUse", token: nil, body: "{}")) == .reject(404))
        #expect(HTTPHookRequest.parse(request(path: "/hook/../x/PostToolUse", token: nil, body: "{}")) == .reject(404))
        #expect(HTTPHookRequest.parse(Data("GET /hook/a/PostToolUse HTTP/1.1\r\n\r\n".utf8)) == .reject(405))
        let big = "POST /hook/a/PostToolUse HTTP/1.1\r\nContent-Length: \(HTTPHookRequest.maxBody + 1)\r\n\r\n"
        #expect(HTTPHookRequest.parse(Data(big.utf8)) == .reject(413))
    }

    @Test func tokenComparison() {
        #expect(HTTPHookRequest.tokensMatch("abc", "abc"))
        #expect(!HTTPHookRequest.tokensMatch("abd", "abc"))
        #expect(!HTTPHookRequest.tokensMatch(nil, "abc"))
    }

    @Test func listenerAnswersOnLoopbackAndRejectsABadToken() async throws {
        let q = DispatchQueue(label: "t.http")
        let got = Mutex2<String>()
        let listener = try #require(HTTPHookListener(queue: q) { req, done in
            got.set(req.event + ":" + String(decoding: req.body, as: UTF8.self))
            done("{\"ok\":true}")
        })
        defer { listener.stop() }
        func post(_ token: String) async throws -> String {
            let url = URL(string: listener.endpoint.url(sessionID: "s1", event: "PostToolUse"))!
            var r = URLRequest(url: url); r.httpMethod = "POST"; r.httpBody = Data("{}".utf8)
            r.setValue(token, forHTTPHeaderField: HTTPHookEndpoint.tokenHeader)
            let (data, resp) = try await URLSession.shared.data(for: r)
            return "\((resp as? HTTPURLResponse)?.statusCode ?? 0) " + String(decoding: data, as: UTF8.self)
        }
        #expect(try await post(listener.endpoint.token) == "200 {\"ok\":true}")
        #expect(try await post("wrong").hasPrefix("401"))
        #expect(got.value == "PostToolUse:{}")
    }
}

final class Mutex2<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock(); private var v: T?
    func set(_ x: T) { lock.lock(); v = x; lock.unlock() }
    var value: T? { lock.lock(); defer { lock.unlock() }; return v }
}
