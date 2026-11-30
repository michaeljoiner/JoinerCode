import Testing
import Foundation
import Darwin

/// `joiner hook PreToolUse` with no daemon decision: a coordinator's gated call is blocked (exit 2),
/// anyone else's goes ahead (exit 0). Runs the built `joiner` binary against a socket path in a temp
/// folder, never the live daemon's.
@Suite(.serialized) struct AuditCoordinatorHookTests {
    private static let joiner: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: ".build/debug/joiner")

    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appending(path: "jch-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func hook(socket: String, extra: [String] = [], role: String? = nil,
                      tool: String = "Bash") throws -> (code: Int32, stderr: String) {
        let exe = Self.joiner
        try #require(FileManager.default.isExecutableFile(atPath: exe.path), "build the joiner product first")
        let p = Process()
        p.executableURL = exe
        p.arguments = ["hook", "PreToolUse", "--session", "test-session"] + extra
        // A clean environment: never the parent's JOINER_* (the test may run inside a JoinerCode session).
        var env = ["PATH": "/usr/bin:/bin", "JOINER_SOCKET": socket]
        if let role { env["JOINER_ROLE"] = role }
        p.environment = env
        let input = Pipe(), err = Pipe()
        p.standardInput = input; p.standardError = err; p.standardOutput = FileHandle.nullDevice
        try p.run()
        input.fileHandleForWriting.write(Data(#"{"tool_name":"\#(tool)","tool_input":{"command":"ls"}}"#.utf8))
        try input.fileHandleForWriting.close()
        let text = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        return (p.terminationStatus, text)
    }

    /// A socket that accepts connections into its backlog but never reads or answers: a wedged daemon.
    private func silentListener(at path: String) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(fd >= 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        try #require(bytes.count < MemoryLayout.size(ofValue: addr.sun_path))
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            for (i, b) in bytes.enumerated() { buf[i] = b }
        }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        try #require(bound == 0)
        try #require(listen(fd, 8) == 0)
        return fd
    }

    @Test func aCoordinatorIsBlockedWhenNoDaemonListens() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let socket = dir.appending(path: "none.sock").path
        let r = try hook(socket: socket, extra: ["--coordinator"], role: "coordinator")
        #expect(r.code == 2)
        #expect(r.stderr.contains("daemon is not answering"))
        // The environment alone is enough for a gated tool, in case the flag is ever missing.
        #expect(try hook(socket: socket, role: "coordinator").code == 2)
        // ...but not for a tool whose hook is async (it can't block, so it stays quiet).
        #expect(try hook(socket: socket, role: "coordinator", tool: "Read").code == 0)
    }

    @Test func anOrdinarySessionStillGoesAheadWhenNoDaemonListens() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let socket = dir.appending(path: "none.sock").path
        let r = try hook(socket: socket, role: "worker")
        #expect(r.code == 0)
        #expect(r.stderr.isEmpty)
        #expect(try hook(socket: socket).code == 0)
    }

    @Test func aSilentDaemonBlocksACoordinatorAndNotAWorker() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let socket = dir.appending(path: "s.sock").path
        let fd = try silentListener(at: socket)
        defer { close(fd) }
        #expect(try hook(socket: socket, extra: ["--coordinator"]).code == 2)
        #expect(try hook(socket: socket, role: "worker").code == 0)
    }
}
