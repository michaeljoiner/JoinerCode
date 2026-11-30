import Foundation
import JoinerProtocol
import JoinerCore

/// What a `.callTool` came back with: the text parts of the MCP content array.
struct ToolReply: Sendable {
    var ok: Bool
    var text: String

    static func failure(_ message: String) -> ToolReply { ToolReply(ok: false, text: message) }

    /// Joins the `text` entries of an MCP `content` array.
    static func parse(ok: Bool, contentJSON: String) -> ToolReply {
        let arr = (try? JSONSerialization.jsonObject(with: Data(contentJSON.utf8))) as? [[String: Any]] ?? []
        let text = arr.compactMap { $0["text"] as? String }.joined(separator: "\n")
        return ToolReply(ok: ok, text: text.isEmpty && arr.isEmpty ? contentJSON : text)
    }
}

/// Wraps the real transport so the app can await `.toolResult` events, which ClientStore ignores.
/// Every event is passed on unchanged; results for requests made through `call` are also delivered
/// to the waiting caller.
final class TeeTransport: DaemonTransport, @unchecked Sendable {
    private let base: any DaemonTransport
    private let lock = NSLock()
    private var waiters: [String: CheckedContinuation<ToolReply, Never>] = [:]

    init(_ base: any DaemonTransport) { self.base = base }

    func send(_ envelope: CommandEnvelope) async throws { try await base.send(envelope) }
    func connectionStates() -> AsyncStream<Bool> { base.connectionStates() }

    func events() -> AsyncStream<ServerEvent> {
        let upstream = base.events()
        return AsyncStream { continuation in
            let task = Task { [weak self] in
                for await event in upstream {
                    if case .toolResult(let id, let ok, let json) = event {
                        self?.resolve(id, ToolReply.parse(ok: ok, contentJSON: json))
                    }
                    continuation.yield(event)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func take(_ id: String) -> CheckedContinuation<ToolReply, Never>? {
        lock.lock(); defer { lock.unlock() }
        return waiters.removeValue(forKey: id)
    }

    private func resolve(_ id: String, _ reply: ToolReply) { take(id)?.resume(returning: reply) }

    /// Runs a tool through the daemon and waits for its result. Never throws and never hangs past `timeout`.
    func call(_ name: String, _ arguments: [String: any Sendable], sessionID: SessionID? = nil,
              timeout: Duration = .seconds(120)) async -> ToolReply {
        guard let data = try? JSONSerialization.data(withJSONObject: arguments),
              let json = String(data: data, encoding: .utf8) else { return .failure("Bad arguments.") }
        let envelope = CommandEnvelope(command: .callTool(sessionID: sessionID, name: name, argumentsJSON: json))
        let id = envelope.requestID
        let timer = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            self?.resolve(id, .failure("\(name) did not answer in time."))
        }
        defer { timer.cancel() }
        return await withCheckedContinuation { (cont: CheckedContinuation<ToolReply, Never>) in
            lock.lock(); waiters[id] = cont; lock.unlock()
            Task { [weak self, base] in
                do { try await base.send(envelope) } catch {
                    self?.resolve(id, .failure("Could not reach the daemon."))
                }
            }
        }
    }
}
