import Testing
import Foundation
@testable import JoinerHarness

@Suite struct ACPRegistryTests {
    static let json = """
    {"version":"1","agents":[
      {"id":"gemini","name":"Gemini CLI","version":"1.0","distribution":{"npx":{"package":"@google/gemini-cli","args":["--acp"]}}},
      {"id":"goose","name":"Goose","distribution":{"binary":{"darwin-aarch64":{"cmd":"./goose","args":["acp"]}}}},
      {"id":"winonly","name":"Win","distribution":{"binary":{"windows-x86_64":{"cmd":"w.exe"}}}},
      {"id":"","name":"bad"}
    ]}
    """

    func makeURL() -> URL { FileManager.default.temporaryDirectory.appending(path: "acp-\(UUID().uuidString)/registry.json") }

    @Test func parsesRunnableAgentsAndSkipsTheRest() throws {
        let agents = try ACPRegistry.parse(Data(Self.json.utf8), platform: "darwin-aarch64")
        #expect(agents.map(\.id) == ["gemini", "goose"])
        #expect(agents[0].command == ["npx", "-y", "@google/gemini-cli", "--acp"])
        #expect(agents[1].command == ["./goose", "acp"])
    }

    @Test func fetchesOnDemandCachesWithETagAndFallsBackOffline() async throws {
        let url = makeURL()
        let calls = Counter()
        let reg = ACPRegistry(cacheURL: url, fetch: { req in
            let n = calls.next()
            let resp: (Int, [String: String]) = n == 1 ? (200, ["ETag": "\"v1\""]) : n == 2 ? (304, [:]) : (0, [:])
            if resp.0 == 0 { throw URLError(.notConnectedToInternet) }
            if n == 2 { #expect(req.value(forHTTPHeaderField: "If-None-Match") == "\"v1\"") }
            let http = HTTPURLResponse(url: req.url!, statusCode: resp.0, httpVersion: nil, headerFields: resp.1)!
            return (n == 1 ? Data(Self.json.utf8) : Data(), http)
        })
        #expect(reg.cached().isEmpty)                      // nothing is fetched until asked
        #expect(try await reg.refresh().count >= 1)        // 200
        #expect(reg.cached().count >= 1)
        #expect(try await reg.refresh().count >= 1)        // 304 keeps the saved list
        #expect(try await reg.refresh().count >= 1)        // offline falls back to it
        #expect(calls.count == 3)
    }

    @Test func offlineWithNothingSavedFails() async {
        let reg = ACPRegistry(cacheURL: makeURL(), fetch: { _ in throw URLError(.notConnectedToInternet) })
        await #expect(throws: ACPRegistry.RegistryError.offlineAndEmpty) { try await reg.refresh() }
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock(); private(set) var count = 0
    func next() -> Int { lock.lock(); defer { lock.unlock() }; count += 1; return count }
}
