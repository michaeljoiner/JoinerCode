import Foundation

/// Sends a prompt to a running OpenCode TUI through its HTTP server (`prompt_async`), so the
/// text never touches the terminal.
public enum OpenCodePrompt {
    /// The most recently updated session id in a `GET /session` reply.
    static func latestSessionID(_ data: Data) -> String? {
        guard let list = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return nil }
        func updated(_ o: [String: Any]) -> Double {
            ((o["time"] as? [String: Any])?["updated"] as? NSNumber)?.doubleValue ?? 0
        }
        return list.max { updated($0) < updated($1) }?["id"] as? String
    }

    static func body(text: String) -> [String: Any] {
        ["parts": [["type": "text", "text": text]]]
    }

    public static func send(port: Int, text: String, host: String = "127.0.0.1",
                            urlSession: URLSession = .shared) async throws {
        guard let list = URL(string: "http://\(host):\(port)/session") else { throw URLError(.badURL) }
        var get = URLRequest(url: list)
        get.timeoutInterval = 5
        let (data, resp) = try await urlSession.data(for: get)
        guard (resp as? HTTPURLResponse)?.statusCode == 200, let id = latestSessionID(data),
              let url = URL(string: "http://\(host):\(port)/session/\(id)/prompt_async") else {
            throw HarnessError.io("OpenCode has no session to send to")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 10
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body(text: text))
        let (_, r) = try await urlSession.data(for: req)
        guard let code = (r as? HTTPURLResponse)?.statusCode, (200..<300).contains(code) else {
            throw HarnessError.io("OpenCode refused the prompt")
        }
    }
}

/// Compacts an OpenCode conversation through its server (`POST /session/{id}/summarize`), the same
/// thing `/compact` does in the TUI. The endpoint needs the model to summarize with: the one the
/// conversation's newest message used, else the config's default, else the one JoinerCode launched.
public enum OpenCodeSummarize {
    public struct Model: Equatable, Sendable {
        public var providerID: String
        public var modelID: String
        public init(providerID: String, modelID: String) { self.providerID = providerID; self.modelID = modelID }
    }

    /// The model of the newest message in a `GET /session/{id}/message` reply. Assistant messages
    /// carry `providerID`/`modelID`; user messages carry `model: {providerID, modelID}`.
    static func latestModel(_ data: Data) -> Model? {
        guard let list = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return nil }
        func created(_ info: [String: Any]) -> Double {
            ((info["time"] as? [String: Any])?["created"] as? NSNumber)?.doubleValue ?? 0
        }
        var best: (Double, Model)?
        for (i, item) in list.enumerated() {
            let info = item["info"] as? [String: Any] ?? item
            var found: Model?
            if let p = info["providerID"] as? String, let m = info["modelID"] as? String, !p.isEmpty, !m.isEmpty {
                found = Model(providerID: p, modelID: m)
            } else if let model = info["model"] as? [String: Any], let p = model["providerID"] as? String,
                      let m = model["modelID"] as? String, !p.isEmpty, !m.isEmpty {
                found = Model(providerID: p, modelID: m)
            }
            guard let found else { continue }
            // Newest by creation time; list order breaks ties.
            let key = created(info) + Double(i) * 1e-6
            if best.map({ key >= $0.0 }) ?? true { best = (key, found) }
        }
        return best?.1
    }

    /// `provider/model`, the form OpenCode's config and `--model` use.
    static func parse(_ s: String?) -> Model? {
        guard let s, let slash = s.firstIndex(of: "/") else { return nil }
        let p = String(s[..<slash]), m = String(s[s.index(after: slash)...])
        return p.isEmpty || m.isEmpty ? nil : Model(providerID: p, modelID: m)
    }

    static func body(_ m: Model) -> [String: Any] { ["providerID": m.providerID, "modelID": m.modelID] }

    /// OpenCode ids are `ses_` plus letters and digits; anything else never reaches a URL path.
    static func isSafeID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 128 && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
    }

    /// - Parameters:
    ///   - sessionID: OpenCode's own session id; nil uses the most recently updated one.
    ///   - launchModel: the `provider/model` JoinerCode started the TUI with, as a last resort.
    public static func send(port: Int, sessionID: String?, launchModel: String?, host: String = "127.0.0.1",
                            urlSession: URLSession = .shared) async throws {
        let base = "http://\(host):\(port)"
        var sid = sessionID
        if sid == nil, let url = URL(string: base + "/session") {
            let (data, resp) = try await urlSession.data(for: request(url, timeout: 5))
            if (resp as? HTTPURLResponse)?.statusCode == 200 { sid = OpenCodePrompt.latestSessionID(data) }
        }
        guard let sid, isSafeID(sid) else { throw HarnessError.io("OpenCode has no session to compact") }

        var model: Model?
        if let url = URL(string: base + "/session/\(sid)/message?limit=50"),
           let (data, resp) = try? await urlSession.data(for: request(url, timeout: 5)),
           (resp as? HTTPURLResponse)?.statusCode == 200 {
            model = latestModel(data)
        }
        if model == nil, let url = URL(string: base + "/config"),
           let (data, resp) = try? await urlSession.data(for: request(url, timeout: 5)),
           (resp as? HTTPURLResponse)?.statusCode == 200,
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            model = parse(obj["model"] as? String)
        }
        if model == nil { model = parse(launchModel) }
        guard let model else { throw HarnessError.io("OpenCode didn't say which model this conversation uses") }

        guard let url = URL(string: base + "/session/\(sid)/summarize") else { throw URLError(.badURL) }
        // Summarizing runs the model, so it can take a while.
        var req = request(url, timeout: 600)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body(model))
        let (data, resp) = try await urlSession.data(for: req)
        guard let code = (resp as? HTTPURLResponse)?.statusCode, (200..<300).contains(code) else {
            let detail = String(decoding: data.prefix(300), as: UTF8.self)
            throw HarnessError.io("OpenCode refused to compact (\((resp as? HTTPURLResponse)?.statusCode ?? 0)): \(detail)")
        }
    }

    private static func request(_ url: URL, timeout: TimeInterval) -> URLRequest {
        var r = URLRequest(url: url)
        r.timeoutInterval = timeout
        return r
    }
}
