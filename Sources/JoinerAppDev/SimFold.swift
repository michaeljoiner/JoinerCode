import Foundation
import JoinerProtocol

/// Folding and unfolding the iPhone Duo simulator. Neither simctl nor Simulator has a fold command
/// (Xcode 27.1 ships no Simulator.app menu for it, and `simctl io` only powers screens on and off,
/// which the device ignores). The hinge is a vendor HID event that Device Hub sends; DuoHelper
/// posts the same event from inside the simulator. The state is read back from the screens: the
/// inner (bigger) panel is dark exactly when the phone is closed. The outer panel can stay lit
/// while open, so it says nothing.

/// Whether a folding phone is closed or open (partly open counts as open: the inner screen is on).
public enum FoldState: String, Codable, Sendable, CaseIterable {
    case folded, unfolded

    public init(hingeDegrees d: Double) { self = FoldPose(hingeDegrees: d) == .closed ? .folded : .unfolded }

    /// The hinge angle that puts the phone in this state: flat shut or flat open.
    public var hingeDegrees: Double { self == .folded ? FoldPose.closed.hingeDegrees : FoldPose.open.hingeDegrees }
    public var toggled: FoldState { self == .folded ? .unfolded : .folded }
}

/// What a caller asks a folding phone to do: take a pose, stop at a hinge angle, or go from closed
/// to open and back.
public enum FoldRequest: Sendable, Equatable {
    case pose(FoldPose)
    case hinge(Double)
    case toggle

    /// The names agents and scripts use, in the order the tool lists them.
    public static let names = ["closed", "half_open", "open", "toggle"]
    /// Hinge angles a caller may pick; 0 and 180 are closed and open.
    public static let hingeRange: ClosedRange<Double> = 1...179

    /// The request for a pose name and an optional hinge angle, or nil when both are missing (a
    /// status read). Takes the older `folded` and `unfolded`, `half-open` and `partiallyOpen` too.
    /// An angle goes alone or with half_open.
    public static func parse(pose: String?, hingeDegrees: Double?) throws -> FoldRequest? {
        if let hingeDegrees {
            guard hingeRange.contains(hingeDegrees) else {
                throw AppDevError.invalid("hinge_degrees is 1 to 179. For 0 or 180 use pose closed or open.")
            }
            guard pose == nil || pose.flatMap(FoldPose.init(name:)) == .partiallyOpen else {
                throw AppDevError.invalid("hinge_degrees goes alone or with pose half_open.")
            }
            return .hinge(hingeDegrees)
        }
        guard let pose else { return nil }
        if pose.lowercased() == "toggle" { return .toggle }
        guard let p = FoldPose(name: pose) else {
            throw AppDevError.invalid("Unknown pose '\(pose)'. Use closed, half_open, open or toggle.")
        }
        return .pose(p)
    }

    /// The hinge angle to move to, given what the screens show now (only toggle looks).
    public func hingeDegrees(from current: FoldState) -> Double {
        switch self {
        case .pose(let p): p.hingeDegrees
        case .hinge(let d): d
        case .toggle: current.toggled.hingeDegrees
        }
    }

    /// Whether the current state has to be read first.
    public var needsCurrentState: Bool { self == .toggle }
}

extension FoldPose {
    /// The name agents and scripts use: closed, half_open or open.
    public var name: String {
        switch self {
        case .closed: "closed"
        case .partiallyOpen: "half_open"
        case .open: "open"
        }
    }

    /// A pose from its name, a hyphen or space spelling, the raw value or the older state names.
    public init?(name: String) {
        switch name.lowercased().replacingOccurrences(of: "-", with: "_").replacingOccurrences(of: " ", with: "_") {
        case "closed", "folded": self = .closed
        case "half_open", "partiallyopen", "partially_open": self = .partiallyOpen
        case "open", "unfolded": self = .open
        default: return nil
        }
    }
}

/// Where a fold ended: the angle asked for and what the screens show afterwards.
public struct FoldOutcome: Sendable, Equatable {
    public var hingeDegrees: Double
    /// Read back from the inner screen; nil when it couldn't be read.
    public var seen: FoldState?

    public init(hingeDegrees: Double, seen: FoldState?) { self.hingeDegrees = hingeDegrees; self.seen = seen }

    public var pose: FoldPose { FoldPose(hingeDegrees: hingeDegrees) }

    /// One line for the agent: the pose, the angle and the screen that is on.
    public var summary: String {
        let expected = FoldState(hingeDegrees: hingeDegrees)
        let degrees = SimFoldSupport.hingeArgument(hingeDegrees)
        let state = seen ?? expected
        let screen = state == .folded ? "outer" : "inner"
        var line = "\(pose.name.replacingOccurrences(of: "_", with: " ").capitalizedFirst), hinge at \(degrees)°: the \(screen) screen is on."
        if let seen, seen != expected {
            line += " The phone did not follow the hinge; try again or check sim_screenshot."
        }
        return line
    }
}

private extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}

/// Which simulators fold, by device type. Names can't be trusted: owners rename their devices
/// ("Relay Duo"), and an ordinary phone can be called anything.
public enum SimFoldSupport {
    /// Device types with a hinge. The alias is the product class CoreSimulator also accepts.
    public static let foldableDeviceTypes: Set<String> = [
        "com.apple.CoreSimulator.SimDeviceType.iPhone-Duo",
        "com.apple.CoreSimulator.SimDeviceType.V68",
    ]

    /// What sim_boot adds for a folding phone, so an agent finds the hinge without asking.
    public static func bootNote(udid: String) -> String {
        "This is a folding iPhone Duo. It boots closed, on the outer screen. Open it with sim_fold pose open "
            + "(or half_open, or hinge_degrees 1 to 179); in scripts run `joiner sim fold \(udid) open`. "
            + "It works headless, no Simulator window needed, and sim_screenshot captures the screen that is on."
    }

    public static func isFoldable(deviceTypeIdentifier id: String?) -> Bool {
        guard let id else { return false }
        if foldableDeviceTypes.contains(id) { return true }
        // Later sizes of the same phone ("iPhone-Duo-Max" and the like) fold the same way.
        return id.hasPrefix("com.apple.CoreSimulator.SimDeviceType.iPhone-Duo-")
    }

    /// The inner panel of a folding phone: the biggest. `simctl io enumerate` lists the panels in
    /// an order that changes between boots, so size is the only reliable tell.
    public static func innerPanel(_ panels: [SimDisplay]) -> SimDisplay? {
        guard panels.count > 1 else { return nil }
        return panels.max { $0.width * $0.height < $1.width * $1.height }
    }

    /// The outer panel of a folding phone: the smallest.
    public static func outerPanel(_ panels: [SimDisplay]) -> SimDisplay? {
        guard panels.count > 1 else { return nil }
        return panels.min { $0.width * $0.height < $1.width * $1.height }
    }

    /// The fold state from whether the inner panel is dark.
    public static func state(innerDark: Bool) -> FoldState { innerDark ? .folded : .unfolded }

    /// Degrees as the helper takes them: clamped to 0...180, no trailing ".0".
    static func hingeArgument(_ degrees: Double) -> String {
        let d = min(max(degrees, 0), 180)
        return d == d.rounded() ? String(Int(d)) : String(d)
    }

    /// The full `simctl` arguments that run the helper in a simulator.
    public static func spawnArguments(udid: String, helper: String, _ helperArgs: [String]) -> [String] {
        ["spawn", udid, helper] + helperArgs
    }
}

extension Simctl {
    /// The device type of one simulator, from `simctl list devices -j` (no runtimes or device types).
    public func deviceTypeIdentifier(_ udid: String) async throws -> String? {
        let list = try SimctlList.parse(try await run(["list", "devices", "-j"], timeout: 20).stdout)
        return list.devices.first { $0.udid == udid }?.deviceTypeIdentifier
    }

    /// Whether this simulator folds, by its device type.
    public func isFoldable(_ udid: String) async throws -> Bool {
        SimFoldSupport.isFoldable(deviceTypeIdentifier: try await deviceTypeIdentifier(udid))
    }

    /// Reads whether a folding phone is closed or open, from its inner screen.
    public func foldState(_ udid: String) async throws -> FoldState {
        try await requireFoldable(udid)
        return try await foldState(udid, panels: try await panels(udid))
    }

    func foldState(_ udid: String, panels: [SimDisplay]) async throws -> FoldState {
        guard let inner = SimFoldSupport.innerPanel(panels) else {
            throw AppDevError.invalid("Could not find the inner screen. Is the simulator booted?")
        }
        return SimFoldSupport.state(innerDark: ImageLuma.isDark(try await screenshot(udid, display: inner.id)))
    }

    /// Moves a folding phone's hinge (a pose, an angle, or closed to open and back) and returns the
    /// angle with what the inner screen shows afterwards. Throws on a phone that doesn't fold.
    @discardableResult
    public func setFold(_ udid: String, _ request: FoldRequest) async throws -> FoldOutcome {
        try await requireFoldable(udid)
        let panels = try await panels(udid)
        let current: FoldState? = request.needsCurrentState ? try await foldState(udid, panels: panels) : nil
        let degrees = request.hingeDegrees(from: current ?? .unfolded)
        try await moveHinge(udid, degrees: degrees, panels: panels)
        return FoldOutcome(hingeDegrees: degrees, seen: try? await foldState(udid, panels: panels))
    }

    func requireFoldable(_ udid: String) async throws {
        guard try await isFoldable(udid) else { throw AppDevError.invalid("This simulator doesn't fold. Only the iPhone Duo does.") }
    }
}
