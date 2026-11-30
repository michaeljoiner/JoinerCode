import Foundation

/// `joiner sim boot|shutdown|mode|fold`: simulator control for project scripts, through the daemon
/// (device lease, memory check, slim policy, the iPhone Duo hinge) instead of `xcrun simctl`.
public enum SimCLI {
    public static let usage = """
    usage: joiner sim boot <udid> [--mode slim|stock|auto] [--keep cat,cat]
           joiner sim shutdown <udid>
           joiner sim mode <udid> [--mode slim|stock|auto] [--keep cat,cat]
           joiner sim fold <udid> closed|half-open|open|toggle [--angle 1-179]
           joiner sim fold <udid> --status
    """

    public struct Call: Sendable, Equatable {
        public var tool: String
        public var arguments: [String: JSONValue]
        public var udid: String
        public var argumentsJSON: String { JSONValue.object(arguments).jsonString }
    }

    /// The tool call for the command line, or a message for stderr.
    public static func parse(_ args: [String]) -> Result<Call, CLIError> {
        if args.first == "fold" { return parseFold(Array(args.dropFirst())) }
        guard let verb = args.first, ["boot", "shutdown", "mode"].contains(verb) else { return .failure(CLIError(usage)) }
        var udid: String?
        var mode: String?
        var keep: [String] = []
        var i = 1
        while i < args.count {
            let a = args[i]
            func value() -> String? { i + 1 < args.count ? args[i + 1] : nil }
            switch a {
            case "--mode":
                guard let v = value()?.lowercased(), ["slim", "stock", "auto"].contains(v) else { return .failure(CLIError("--mode takes slim, stock or auto")) }
                mode = v; i += 2
            case "--keep":
                guard let v = value() else { return .failure(CLIError("--keep takes a comma-separated list")) }
                keep += v.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }; i += 2
            default:
                guard !a.hasPrefix("-"), udid == nil else { return .failure(CLIError("unexpected \(a)\n" + usage)) }
                udid = a; i += 1
            }
        }
        guard let udid, !udid.isEmpty else { return .failure(CLIError(usage)) }
        if verb == "shutdown", mode != nil || !keep.isEmpty { return .failure(CLIError("shutdown takes only a udid")) }
        var o: [String: JSONValue] = ["udid": .string(udid)]
        if let mode { o["mode"] = .string(mode) }
        if !keep.isEmpty { o["keep"] = .array(keep.map(JSONValue.string)) }
        let tool = ["boot": "sim_boot", "shutdown": "sim_shutdown", "mode": "sim_mode"][verb] ?? "sim_boot"
        return .success(Call(tool: tool, arguments: o, udid: udid))
    }

    /// Pose words `fold` takes; the daemon also knows the older folded and unfolded.
    static let foldPoses = ["closed", "half-open", "half_open", "open", "toggle", "folded", "unfolded"]

    /// `fold <udid> <pose> [--angle N]`, `fold <udid> --angle N` or `fold <udid> --status`.
    static func parseFold(_ args: [String]) -> Result<Call, CLIError> {
        var udid: String?
        var pose: String?
        var angle: Double?
        var status = false
        var i = 0
        while i < args.count {
            let a = args[i]
            switch a {
            case "--status": status = true; i += 1
            case "--angle":
                guard i + 1 < args.count, let v = Double(args[i + 1]) else { return .failure(CLIError("--angle takes degrees, 1 to 179")) }
                angle = v; i += 2
            default:
                guard !a.hasPrefix("-") else { return .failure(CLIError("unexpected \(a)\n" + usage)) }
                if udid == nil { udid = a } else if pose == nil, foldPoses.contains(a.lowercased()) { pose = a.lowercased() }
                else { return .failure(CLIError("unexpected \(a): the pose is closed, half-open, open or toggle")) }
                i += 1
            }
        }
        guard let udid else { return .failure(CLIError(usage)) }
        if status, pose != nil || angle != nil { return .failure(CLIError("--status takes only a udid")) }
        guard status || pose != nil || angle != nil else { return .failure(CLIError(usage)) }
        var o: [String: JSONValue] = ["udid": .string(udid)]
        if let pose { o["pose"] = .string(pose.replacingOccurrences(of: "-", with: "_")) }
        if let angle { o["hinge_degrees"] = .double(angle) }
        return .success(Call(tool: "sim_fold", arguments: o, udid: udid))
    }

    /// "<udid> <pose>" for stdout from sim_fold's structured result: the pose it moved to, or for a
    /// status read, closed or open (the screens can't tell half open from open).
    public static func foldLine(udid: String, structured: JSONValue?) -> String {
        let pose = structured?["pose"]?.stringValue
            ?? structured?["state"]?.stringValue.map { $0 == "folded" ? "closed" : "open" }
        return "\(udid) \(pose ?? "unknown")"
    }

    /// The mode `sim_mode` with `json` reports for `udid` ("slim" or "stock"), if any.
    public static func mode(of udid: String, inReport json: String) -> String? {
        guard let sims = JSONValue.parse(json)?["simulators"]?.arrayValue else { return nil }
        return sims.first { $0["udid"]?.stringValue == udid }?["mode"]?.stringValue
    }

    public struct CLIError: Error, Sendable, Equatable {
        public var message: String
        public init(_ m: String) { message = m }
    }
}
