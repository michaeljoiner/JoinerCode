import Foundation
import JoinerProtocol

public enum MCPEntry {
    /// Runs the MCP server on stdin/stdout until stdin closes. Returns the process exit code.
    /// `tools` limits what the agent sees; nil reads the comma-separated `JOINER_TOOLS` env var
    /// (ToolKind raw values) and falls back to everything.
    /// `role` is `coordinator` or `worker`; nil reads `JOINER_ROLE`. Workers never see coordinator-only tools.
    /// `profile` is `full` or `core`; nil reads `JOINER_TOOL_PROFILE` and falls back to full.
    /// `sessionToken` is `--token` or `JOINER_SESSION_TOKEN`.
    /// Arguments win over the environment because some harnesses (Codex) start MCP servers with a filtered env.
    public static func runStdio(sessionID: String?, socketURL: URL, tools: [ToolKind]? = nil, role: String? = nil,
                                profile: ToolProfile? = nil, sessionToken: String? = nil) async -> Int32 {
        signal(SIGPIPE, SIG_IGN)
        let env = ProcessInfo.processInfo.environment
        let host = HostCapabilities.detect()
        let catalog = ToolCatalog.session(tools: tools ?? env["JOINER_TOOLS"].map(parseToolKinds),
                                          coordinator: (role ?? env["JOINER_ROLE"]) == SessionRole.coordinator.rawValue,
                                          host: host)
        let chosen = profile ?? env["JOINER_TOOL_PROFILE"].flatMap(ToolProfile.init(rawValue:)) ?? .full
        let server = MCPServer(backend: SocketToolBackend(socketURL: socketURL, sessionID: sessionID,
                                                     sessionToken: sessionToken ?? env["JOINER_SESSION_TOKEN"], catalog: catalog),
                               tools: catalog, profile: chosen, host: host)

        let input = AsyncStream<Data>(bufferingPolicy: .unbounded) { cont in
            let thread = Thread {
                var buf = [UInt8](repeating: 0, count: 256 * 1024)
                while true {
                    let n = read(STDIN_FILENO, &buf, buf.count)
                    if n > 0 { cont.yield(Data(buf[0..<n])) }
                    else if n < 0 && errno == EINTR { continue }
                    else { break }
                }
                cont.finish()
            }
            thread.stackSize = 1 << 20
            thread.start()
        }
        let writer = StdoutWriter()
        await server.serve(input: input) { writer.send($0) }
        return 0
    }
}

/// `iosSimulator,browser` to kinds; unknown names are skipped.
public func parseToolKinds(_ csv: String) -> [ToolKind] {
    csv.split(separator: ",").compactMap { ToolKind(rawValue: $0.trimmingCharacters(in: .whitespaces)) }
}

/// Serializes whole-message writes to stdout, handling partial writes of multi-MB payloads.
final class StdoutWriter: Sendable {
    private let lock = NSLock()

    func send(_ message: Data) {
        var out = message
        out.append(0x0A)
        lock.lock(); defer { lock.unlock() }
        out.withUnsafeBytes { raw in
            var off = 0
            while off < raw.count {
                let n = write(STDOUT_FILENO, raw.baseAddress!.advanced(by: off), raw.count - off)
                if n < 0 { if errno == EINTR { continue }; return }
                off += n
            }
        }
    }
}
