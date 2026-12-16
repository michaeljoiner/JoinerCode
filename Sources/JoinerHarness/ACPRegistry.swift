import Foundation

// The Agent Client Protocol registry lists agents that speak ACP, with how to run each one. It is fetched
// when someone asks (opening the "add an agent" list, pressing refresh), never on a timer, and kept on disk
// so the list still opens offline. A fetch sends `If-None-Match` with the saved ETag, so an unchanged
// registry costs one small round trip.

/// One agent from the registry.
public struct ACPRegistryAgent: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var name: String
    public var version: String?
    public var description: String?
    public var repository: String?
    /// How to run it: a command and its arguments, from the registry's `npx`, `uvx` or binary distribution.
    public var command: [String]
    /// Variables the agent needs set (names only).
    public var env: [String: String]

    public init(id: String, name: String, version: String? = nil, description: String? = nil, repository: String? = nil,
                command: [String], env: [String: String] = [:]) {
        self.id = id; self.name = name; self.version = version; self.description = description
        self.repository = repository; self.command = command; self.env = env
    }
}

public struct ACPRegistry: Sendable {
    public static let defaultURL = URL(string: "https://cdn.agentclientprotocol.com/registry/v1/latest/registry.json")!

    public enum RegistryError: Error, Equatable {
        case badResponse(Int)
        case unreadable
        case offlineAndEmpty
    }

    /// What is kept on disk.
    struct Cache: Codable {
        var etag: String?
        var fetchedAt: Date
        var agents: [ACPRegistryAgent]
    }

    public let cacheURL: URL
    public let url: URL
    private let fetchData: @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    public init(cacheURL: URL, url: URL = ACPRegistry.defaultURL,
                fetch: (@Sendable (URLRequest) async throws -> (Data, HTTPURLResponse))? = nil) {
        self.cacheURL = cacheURL
        self.url = url
        self.fetchData = fetch ?? { request in
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw RegistryError.unreadable }
            return (data, http)
        }
    }

    /// The agents saved by the last fetch, without touching the network. Empty when nothing is saved.
    public func cached() -> [ACPRegistryAgent] { loadCache()?.agents ?? [] }

    /// Fetches the registry now. A 304 keeps the saved list; a network failure falls back to it, and
    /// only fails when there is nothing saved.
    public func refresh() async throws -> [ACPRegistryAgent] {
        let saved = loadCache()
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let etag = saved?.etag { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        do {
            let (data, http) = try await fetchData(request)
            if http.statusCode == 304, let saved { return saved.agents }
            guard (200..<300).contains(http.statusCode) else { throw RegistryError.badResponse(http.statusCode) }
            let agents = try Self.parse(data)
            save(Cache(etag: http.value(forHTTPHeaderField: "ETag"), fetchedAt: Date(), agents: agents))
            return agents
        } catch {
            if let saved { return saved.agents }
            if error is RegistryError { throw error }
            throw RegistryError.offlineAndEmpty
        }
    }

    // MARK: Parsing

    /// Reads the registry JSON: `{"agents": [...]}` where each agent has `id`, `name` and a `distribution`
    /// naming an `npx` package, a `uvx` package or per-platform binaries. Agents with no way to run
    /// on this Mac are left out; unknown fields are ignored.
    public static func parse(_ data: Data, platform: String = currentPlatform) throws -> [ACPRegistryAgent] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = root["agents"] as? [[String: Any]] else { throw RegistryError.unreadable }
        return list.compactMap { a -> ACPRegistryAgent? in
            guard let id = a["id"] as? String, !id.isEmpty, let name = a["name"] as? String,
                  let command = command(from: a["distribution"] as? [String: Any], platform: platform) else { return nil }
            return ACPRegistryAgent(id: id, name: name, version: a["version"] as? String,
                                    description: a["description"] as? String, repository: a["repository"] as? String,
                                    command: command, env: (a["env"] as? [String: String]) ?? [:])
        }
    }

    public static var currentPlatform: String {
        #if arch(arm64)
        "darwin-aarch64"
        #else
        "darwin-x86_64"
        #endif
    }

    private static func command(from dist: [String: Any]?, platform: String) -> [String]? {
        guard let dist else { return nil }
        if let npx = dist["npx"] as? [String: Any], let pkg = npx["package"] as? String, !pkg.isEmpty {
            return ["npx", "-y", pkg] + ((npx["args"] as? [String]) ?? [])
        }
        if let uvx = dist["uvx"] as? [String: Any], let pkg = uvx["package"] as? String, !pkg.isEmpty {
            return ["uvx", pkg] + ((uvx["args"] as? [String]) ?? [])
        }
        if let binary = (dist["binary"] as? [String: Any])?[platform] as? [String: Any],
           let cmd = binary["cmd"] as? String, !cmd.isEmpty {
            return [cmd] + ((binary["args"] as? [String]) ?? [])
        }
        return nil
    }

    // MARK: Disk

    private func loadCache() -> Cache? {
        guard let data = try? Data(contentsOf: cacheURL) else { return nil }
        let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601
        return try? d.decode(Cache.self, from: data)
    }

    private func save(_ cache: Cache) {
        let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601
        guard let data = try? e.encode(cache) else { return }
        try? FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: cacheURL, options: .atomic)
    }
}
