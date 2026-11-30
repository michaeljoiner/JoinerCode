import Foundation

/// Binary records on a screencast connection: 4-byte big-endian length, then that many JPEG bytes.
public enum ScreencastFraming {
    public static let maxRecord = 32 * 1024 * 1024

    public static func encode(_ jpeg: Data) -> Data {
        var out = Data(capacity: jpeg.count + 4)
        let n = UInt32(truncatingIfNeeded: jpeg.count)
        out.append(contentsOf: [UInt8(n >> 24), UInt8((n >> 16) & 0xFF), UInt8((n >> 8) & 0xFF), UInt8(n & 0xFF)])
        out.append(jpeg)
        return out
    }

    /// Reassembles records from arbitrary read chunks.
    public struct Decoder: Sendable {
        private var buffer = Data()
        public private(set) var overflowed = false
        public init() {}

        public mutating func push(_ chunk: Data) -> [Data] {
            buffer.append(chunk)
            var out: [Data] = []
            while buffer.count >= 4 {
                let b = buffer.startIndex
                let len = Int(buffer[b]) << 24 | Int(buffer[b + 1]) << 16 | Int(buffer[b + 2]) << 8 | Int(buffer[b + 3])
                if len > ScreencastFraming.maxRecord { overflowed = true; buffer.removeAll(); return out }
                guard buffer.count >= 4 + len else { break }
                out.append(Data(buffer[(b + 4)..<(b + 4 + len)]))
                buffer = Data(buffer[(b + 4 + len)...])
            }
            return out
        }
    }
}

/// The first line of a screencast, tab list or input connection.
public enum ScreencastRequest: Equatable, Sendable {
    case stream(session: String, tab: Int?, maxWidth: Int)
    case tabs(session: String)
    case input(session: String, tab: Int?, event: BrowserInputEvent)

    public static func parse(_ obj: [String: Any]) -> ScreencastRequest? {
        func tab(_ v: Any?) -> Int? {
            if let i = v as? Int { return i }
            if let s = v as? String { return Int(s) }
            return nil
        }
        func num(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue }
        if let sid = obj["screencast"] as? String {
            let w = (obj["maxWidth"] as? Int) ?? 1280
            return .stream(session: sid, tab: tab(obj["tab"]), maxWidth: min(max(w, 200), 3000))
        }
        if let sid = obj["browserTabs"] as? String { return .tabs(session: sid) }
        if let sid = obj["browserInput"] as? String, let e = obj["event"] as? [String: Any],
           let kind = (e["kind"] as? String).flatMap(BrowserInputEvent.Kind.init(rawValue:)) {
            var ev = BrowserInputEvent(kind: kind)
            ev.type = (e["type"] as? String) ?? ""
            ev.x = num(e["x"]); ev.y = num(e["y"]); ev.nx = num(e["nx"]); ev.ny = num(e["ny"])
            ev.button = (e["button"] as? String) ?? "left"
            ev.clickCount = (e["clickCount"] as? Int) ?? 1
            ev.deltaX = num(e["deltaX"]) ?? 0; ev.deltaY = num(e["deltaY"]) ?? 0
            ev.modifiers = (e["modifiers"] as? Int) ?? 0
            ev.key = (e["key"] as? String) ?? ""; ev.code = (e["code"] as? String) ?? ""
            ev.keyCode = (e["keyCode"] as? Int) ?? 0
            ev.text = e["text"] as? String
            return .input(session: sid, tab: tab(obj["tab"]), event: ev)
        }
        return nil
    }
}
