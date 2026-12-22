import Foundation

public struct UIFrame: Sendable, Equatable, Codable {
    public var x: Double, y: Double, width: Double, height: Double
    public var center: (x: Double, y: Double) { (x + width / 2, y + height / 2) }
}

/// One element of the accessibility tree (simulator via AXe, or Android via uiautomator).
public struct UINode: Sendable, Equatable, Codable {
    public var type: String?
    public var label: String?
    public var identifier: String?
    public var value: String?
    public var frame: UIFrame?
    public var enabled: Bool?
    public var children: [UINode]
    /// A password field (AXSecureTextField, as a type, role or subrole).
    public var secure: Bool?

    public var flattened: [UINode] { [self] + children.flatMap(\.flattened) }
}

public struct SimulatorUI: Sendable {
    public let runner: any CommandRunner
    public static let installHint = "install with: brew install cameroncooke/axe/axe"

    public init(runner: any CommandRunner = ProcessRunner()) { self.runner = runner }

    @discardableResult
    private func axe(_ args: [String], _ udid: String, timeout: TimeInterval = 30) async throws -> CommandResult {
        do {
            return try await runner.runChecked(CommandSpec("axe", args + ["--udid", udid], timeout: timeout))
        } catch AppDevError.toolMissing {
            throw AppDevError.toolMissing(tool: "axe", installHint: "Simulator UI automation needs AXe: " + Self.installHint)
        }
    }

    public func isAvailable() async -> Bool {
        (try? await runner.run(CommandSpec("axe", ["--help"], timeout: 10)))?.exitCode == 0
    }

    public func tap(_ udid: String, x: Double, y: Double) async throws {
        try await axe(["tap", "-x", fmt(x), "-y", fmt(y)], udid)
    }
    /// Taps by accessibility label. `waitTimeout` lets AXe wait for the element.
    public func tap(_ udid: String, label: String, waitTimeout: Int = 5) async throws {
        try await axe(["tap", "--label", label, "--wait-timeout", String(waitTimeout)], udid, timeout: Double(waitTimeout) + 30)
    }
    public func tap(_ udid: String, id: String, waitTimeout: Int = 5) async throws {
        try await axe(["tap", "--id", id, "--wait-timeout", String(waitTimeout)], udid, timeout: Double(waitTimeout) + 30)
    }
    /// Holds one finger down for `duration` seconds. AXe's swipe refuses equal start and end points,
    /// so a long press is a touch down and up with a delay between them.
    public func longPress(_ udid: String, x: Double, y: Double, duration: Double) async throws {
        try await axe(["touch", "-x", fmt(x), "-y", fmt(y), "--down", "--up", "--delay", fmt(duration)], udid, timeout: duration + 30)
    }
    /// Text starting with `-` would be read as a flag, so it follows `--`.
    public func type(_ udid: String, text: String) async throws { try await axe(["type", "--", text], udid) }
    public func swipe(_ udid: String, fromX: Double, fromY: Double, toX: Double, toY: Double, duration: Double = 0.3) async throws {
        try await axe(["swipe", "--start-x", fmt(fromX), "--start-y", fmt(fromY),
                       "--end-x", fmt(toX), "--end-y", fmt(toY), "--duration", fmt(duration)], udid)
    }
    /// HID keycode, e.g. 40 is Return.
    public func key(_ udid: String, keycode: Int) async throws { try await axe(["key", String(keycode)], udid) }
    public func button(_ udid: String, _ name: String) async throws { try await axe(["button", name], udid) }

    public func describeUIRaw(_ udid: String) async throws -> String { try await axe(["describe-ui"], udid).out }

    public func describeUI(_ udid: String) async throws -> [UINode] {
        try Self.parseDescribeUI(Data(try await describeUIRaw(udid).utf8))
    }

    /// AXe emits an array (or single object) of elements with AXLabel, AXUniqueId, type/role, frame, children.
    public static func parseDescribeUI(_ data: Data) throws -> [UINode] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) else { throw AppDevError.parse("describe-ui is not JSON") }
        if let arr = obj as? [[String: Any]] { return arr.map(node) }
        if let d = obj as? [String: Any] { return [node(d)] }
        throw AppDevError.parse("describe-ui: unexpected JSON shape")
    }

    private static func node(_ d: [String: Any]) -> UINode {
        func str(_ keys: String...) -> String? { for k in keys { if let s = d[k] as? String, !s.isEmpty { return s } }; return nil }
        var frame: UIFrame?
        if let f = d["frame"] as? [String: Any] {
            func n(_ k: String) -> Double { (f[k] as? Double) ?? Double((f[k] as? Int) ?? 0) }
            frame = UIFrame(x: n("x"), y: n("y"), width: n("width"), height: n("height"))
        }
        let kids = (d["children"] as? [[String: Any]] ?? []).map(node)
        let kinds = ["type", "role", "subrole", "AXRole", "AXSubrole", "role_description"].compactMap { d[$0] as? String }
        let secure = kinds.contains { $0.localizedCaseInsensitiveContains("secure") }
        return UINode(type: str("type", "role", "AXRole"), label: str("AXLabel", "label"),
                      identifier: str("AXUniqueId", "identifier"), value: str("AXValue", "value"),
                      frame: frame, enabled: d["enabled"] as? Bool, children: kids, secure: secure ? true : nil)
    }

    private func fmt(_ v: Double) -> String { v == v.rounded() ? String(Int(v)) : String(v) }
}
