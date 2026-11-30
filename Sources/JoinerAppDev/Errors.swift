import Foundation

public struct ASCError: Sendable, Equatable, Codable {
    public var status: String?
    public var code: String?
    public var title: String?
    public var detail: String?
}

public enum AppDevError: Error, Sendable, Equatable, CustomStringConvertible {
    case toolMissing(tool: String, installHint: String)
    case commandFailed(command: String, exitCode: Int32, stderr: String)
    case timedOut(command: String)
    case leaseDenied(id: String)
    case invalid(String)
    case parse(String)
    case http(status: Int, body: String)
    case asc(status: Int, errors: [ASCError])

    public var description: String {
        switch self {
        case let .toolMissing(tool, hint): return "\(tool) not found. \(hint)"
        case let .commandFailed(cmd, code, err):
            return "\(cmd) failed (exit \(code)): \(err.trimmingCharacters(in: .whitespacesAndNewlines))"
        case let .timedOut(cmd): return "\(cmd) timed out"
        case let .leaseDenied(id): return "Device lease denied for \(id)"
        case let .invalid(m): return "Invalid input: \(m)"
        case let .parse(m): return "Could not parse output: \(m)"
        case let .http(s, b): return "HTTP \(s): \(b.prefix(300))"
        case let .asc(s, errs):
            let msg = errs.map { [$0.code, $0.title, $0.detail].compactMap { $0 }.joined(separator: ": ") }.joined(separator: "; ")
            return "App Store Connect error \(s): \(msg)"
        }
    }
}

/// Platform of a leased device.
public enum DevicePlatform: String, Sendable, Codable { case ios, android }

/// Injected by the host. Every boot goes through `acquire`; every shutdown calls `release`.
public protocol DeviceGate: Sendable {
    func acquire(platform: DevicePlatform, id: String, name: String) async -> Bool
    func release(id: String) async
}

/// Gate that always allows. For tests and tools that are not lease-managed.
public struct OpenGate: DeviceGate {
    public init() {}
    public func acquire(platform: DevicePlatform, id: String, name: String) async -> Bool { true }
    public func release(id: String) async {}
}
