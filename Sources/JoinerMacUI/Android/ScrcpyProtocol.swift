import Foundation

/// The scrcpy server protocol, as the 5.x server speaks it. Checked against the 5.0.1 server's own code
/// (`Streamer`, `DesktopConnection`, `ControlMessageReader`, `Options`): the server refuses any client whose
/// version string differs from its own, and 5.x changed the stream framing (session packets instead of a
/// width and height in the codec header), so only the major version verified here is used. Anything else
/// falls back to screenshots.
enum Scrcpy {
    /// Major versions whose framing this client implements.
    static let supportedMajors: Set<Int> = [5]

    struct Version: Equatable, Comparable, Sendable, CustomStringConvertible {
        var major: Int, minor: Int, patch: Int
        /// The exact string the server expects as its first argument ("5.0.1").
        var text: String

        init?(_ s: String) {
            let core = s.split(whereSeparator: { $0 == "-" || $0 == "+" }).first.map(String.init) ?? s
            let parts = core.split(separator: ".")
            guard (2...3).contains(parts.count), let ma = Int(parts[0]), let mi = Int(parts[1]) else { return nil }
            let pa = parts.count == 3 ? Int(parts[2]) : 0
            guard let pa else { return nil }
            major = ma; minor = mi; patch = pa; text = s
        }

        var description: String { text }
        static func < (a: Version, b: Version) -> Bool { (a.major, a.minor, a.patch) < (b.major, b.minor, b.patch) }
    }

    /// The version from `scrcpy --version`, whose first line is "scrcpy 5.0.1 <https://...>".
    static func parseVersionOutput(_ text: String) -> Version? {
        for line in text.split(whereSeparator: \.isNewline) {
            let words = line.split(separator: " ")
            guard words.count >= 2, words[0] == "scrcpy" else { continue }
            return Version(String(words[1]))
        }
        return nil
    }

    static func isSupported(_ v: Version) -> Bool { supportedMajors.contains(v.major) }

    /// Where the server jar goes on the device. Named for the version, so a scrcpy run by hand (which
    /// uses /data/local/tmp/scrcpy-server.jar) never meets a mismatched copy of ours.
    static func devicePath(version: Version) -> String { "/data/local/tmp/joiner-scrcpy-\(version.text).jar" }

    /// The device's abstract socket for a session id: "scrcpy_" and eight hex digits.
    static func socketName(scid: UInt32) -> String { String(format: "scrcpy_%08x", scid) }

    /// A session id: 31 bits, as the server rejects negative ones.
    static func randomSCID() -> UInt32 { UInt32.random(in: 0..<0x8000_0000) }

    struct ServerOptions: Sendable, Equatable {
        var scid: UInt32
        /// Longest side of the video, in pixels. The panel shows phones at a few hundred points, so full
        /// resolution would only cost encode and decode time.
        var maxSize = 1440
        var maxFPS = 30
        var bitRate = 6_000_000
        /// Turn the screen on at start. Off: looking at a device must not wake it.
        var powerOn = false

        /// key=value arguments after the server class and version.
        func arguments() -> [String] {
            [
                String(format: "scid=%08x", scid),
                "log_level=info",
                "video=true", "audio=false", "control=true",
                "video_codec=h264",
                "max_size=\(maxSize)", "max_fps=\(maxFPS)", "video_bit_rate=\(bitRate)",
                "tunnel_forward=true",
                "send_dummy_byte=true", "send_device_meta=true", "send_stream_meta=true", "send_frame_meta=true",
                "power_on=\(powerOn)", "stay_awake=false", "show_touches=false",
                "clipboard_autosync=false", "cleanup=true", "downsize_on_error=true",
            ]
        }
    }

    /// `adb shell` arguments that start the server from `jar`.
    static func serverShellArguments(jar: String, version: Version, options: ServerOptions) -> [String] {
        ["shell", "CLASSPATH=\(jar)", "app_process", "/", "com.genymobile.scrcpy.Server", version.text] + options.arguments()
    }

    /// Codec ids from the stream header: the codec name's four ASCII bytes, big-endian.
    static let codecH264: UInt32 = 0x6832_3634   // "h264"
    static let codecH265: UInt32 = 0x6832_3635   // "h265"
    static let codecAV1: UInt32 = 0x0061_7631    // "av1"

    static func codecName(_ id: UInt32) -> String {
        switch id {
        case codecH264: "h264"
        case codecH265: "h265"
        case codecAV1: "av1"
        default: String(format: "0x%08x", id)
        }
    }
}

// MARK: Video stream

enum ScrcpyStreamError: Error, Equatable, CustomStringConvertible {
    case packetTooLarge(Int)
    case streamDisabled(error: Bool)

    var description: String {
        switch self {
        case .packetTooLarge(let n): "video packet of \(n) bytes is too large"
        case .streamDisabled(let error): error ? "the device could not capture its screen" : "the device sent no video"
        }
    }
}

/// Incremental parser for the video socket. Layout (5.x):
/// - optional dummy byte (forward tunnel, first socket only)
/// - optional 64-byte device name, NUL padded (first socket only)
/// - 4-byte codec id; 0 means the stream is disabled, 1 that capture failed
/// - then 12-byte headers. A header whose first bit is set starts a capture session:
///   u32 (0x80000000, bit 0 a flag), u32 width, u32 height, no payload. A new session follows every
///   rotation, fold and display resize, with fresh codec config.
///   Otherwise: u64 pts and flags (bit 62 config packet, bit 61 key frame), u32 size, then the payload.
struct ScrcpyVideoParser {
    struct Packet: Equatable, Sendable {
        var config: Bool
        var keyFrame: Bool
        /// Microseconds; nil on config packets.
        var pts: UInt64?
        var data: Data
    }

    enum Event: Equatable, Sendable {
        case deviceName(String)
        case codec(UInt32)
        case session(width: Int, height: Int)
        case packet(Packet)
    }

    static let maxPacket = 64 * 1024 * 1024
    static let flagConfig: UInt64 = 1 << 62
    static let flagKeyFrame: UInt64 = 1 << 61
    static let flagSession: UInt64 = 1 << 63

    private enum Stage { case dummy, deviceName, codec, header, payload(config: Bool, key: Bool, pts: UInt64?, size: Int) }
    private var stage: Stage
    private var buffer = Data()
    private var start = 0

    init(expectDummyByte: Bool = false, expectDeviceMeta: Bool = true) {
        stage = expectDummyByte ? .dummy : (expectDeviceMeta ? .deviceName : .codec)
        self.expectDeviceMeta = expectDeviceMeta
    }
    private let expectDeviceMeta: Bool

    /// Bytes held but not yet parsed.
    var pending: Int { buffer.count - start }

    mutating func feed(_ bytes: Data) throws -> [Event] {
        buffer.append(bytes)
        var out: [Event] = []
        while let e = try next() { out.append(e) }
        // Drop what was consumed once it is a good share of the buffer, so it never grows without bound.
        if start > 0 && (start >= buffer.count || start > 1 << 20) {
            buffer.removeSubrange(buffer.startIndex..<buffer.startIndex + start)
            start = 0
        }
        return out
    }

    private mutating func take(_ n: Int) -> Data? {
        guard pending >= n else { return nil }
        let from = buffer.startIndex + start
        start += n
        return buffer.subdata(in: from..<from + n)
    }

    private mutating func next() throws -> Event? {
        switch stage {
        case .dummy:
            guard take(1) != nil else { return nil }
            stage = expectDeviceMeta ? .deviceName : .codec
            return try next()
        case .deviceName:
            guard let raw = take(64) else { return nil }
            stage = .codec
            let bytes = raw.prefix { $0 != 0 }
            return .deviceName(String(decoding: bytes, as: UTF8.self))
        case .codec:
            guard let raw = take(4) else { return nil }
            let id = Self.u32(raw, 0)
            if id == 0 || id == 1 { throw ScrcpyStreamError.streamDisabled(error: id == 1) }
            stage = .header
            return .codec(id)
        case .header:
            guard let h = take(12) else { return nil }
            let first = Self.u64(h, 0)
            if first & Self.flagSession != 0 {
                // Session: the first 8 bytes are u32 marker + u32 width, then u32 height.
                let w = Int(Self.u32(h, 4)), hgt = Int(Self.u32(h, 8))
                return .session(width: w, height: hgt)
            }
            let size = Int(Self.u32(h, 8))
            guard size <= Self.maxPacket else { throw ScrcpyStreamError.packetTooLarge(size) }
            let config = first & Self.flagConfig != 0
            let key = first & Self.flagKeyFrame != 0
            let pts: UInt64? = config ? nil : first & ~(Self.flagConfig | Self.flagKeyFrame | Self.flagSession)
            stage = .payload(config: config, key: key, pts: pts, size: size)
            return try next()
        case .payload(let config, let key, let pts, let size):
            guard let data = take(size) else { return nil }
            stage = .header
            return .packet(Packet(config: config, keyFrame: key, pts: pts, data: data))
        }
    }

    static func u32(_ d: Data, _ at: Int) -> UInt32 {
        let b = d.startIndex + at
        return UInt32(d[b]) << 24 | UInt32(d[b + 1]) << 16 | UInt32(d[b + 2]) << 8 | UInt32(d[b + 3])
    }

    static func u64(_ d: Data, _ at: Int) -> UInt64 {
        UInt64(u32(d, at)) << 32 | UInt64(u32(d, at + 4))
    }
}

// MARK: Control messages

/// Messages for the control socket, byte for byte as the 5.x `ControlMessageReader` reads them.
/// All integers are big-endian.
enum ScrcpyControl {
    enum MessageType: UInt8 {
        case injectKeycode = 0, injectText = 1, injectTouch = 2, injectScroll = 3, backOrScreenOn = 4
        case expandNotificationPanel = 5, expandSettingsPanel = 6, collapsePanels = 7
        case setDisplayPower = 10, rotateDevice = 11, resetVideo = 17
    }

    /// MotionEvent actions.
    enum TouchAction: UInt8, Sendable { case down = 0, up = 1, move = 2 }
    /// KeyEvent actions.
    enum KeyAction: UInt8, Sendable { case down = 0, up = 1 }

    /// The pointer id scrcpy uses for a plain finger (-2): the server injects it as a touchscreen event.
    static let fingerPointer: UInt64 = 0xFFFF_FFFF_FFFF_FFFE
    /// Text injection is capped by the server at 300 bytes per message.
    static let maxTextBytes = 300

    /// 32 bytes: type, action, pointer id, position (x, y, screen width, screen height), pressure,
    /// action button, buttons. `width` and `height` must be the current video size, or the server drops it.
    static func touch(_ action: TouchAction, pointer: UInt64 = fingerPointer, x: Int, y: Int,
                      width: Int, height: Int, pressure: Float? = nil) -> Data {
        var d = Data([MessageType.injectTouch.rawValue, action.rawValue])
        d.appendBE(pointer)
        d.appendPosition(x: x, y: y, width: width, height: height)
        d.appendBE(u16FixedPoint(pressure ?? (action == .up ? 0 : 1)))
        d.appendBE(UInt32(0))   // action button
        d.appendBE(UInt32(0))   // buttons
        return d
    }

    /// 21 bytes. `h` and `v` are scroll amounts in wheel notches, positive is up and left as Android has it;
    /// the server takes them divided by 16 as signed fixed point.
    static func scroll(x: Int, y: Int, width: Int, height: Int, h: Float, v: Float) -> Data {
        var d = Data([MessageType.injectScroll.rawValue])
        d.appendPosition(x: x, y: y, width: width, height: height)
        d.appendBE(UInt16(bitPattern: i16FixedPoint(max(-1, min(1, h / 16)))))
        d.appendBE(UInt16(bitPattern: i16FixedPoint(max(-1, min(1, v / 16)))))
        d.appendBE(UInt32(0))   // buttons
        return d
    }

    /// 14 bytes: type, action, keycode, repeat count, meta state.
    static func key(_ action: KeyAction, keycode: Int32, repeatCount: Int32 = 0, meta: Int32 = 0) -> Data {
        var d = Data([MessageType.injectKeycode.rawValue, action.rawValue])
        d.appendBE(UInt32(bitPattern: keycode))
        d.appendBE(UInt32(bitPattern: repeatCount))
        d.appendBE(UInt32(bitPattern: meta))
        return d
    }

    /// Down then up.
    static func press(keycode: Int32, meta: Int32 = 0) -> Data {
        key(.down, keycode: keycode, meta: meta) + key(.up, keycode: keycode, meta: meta)
    }

    /// Type, u32 byte length, UTF-8. Longer text is cut at a character boundary under 300 bytes;
    /// `textChunks` splits it instead.
    static func text(_ s: String) -> Data {
        let bytes = truncatedUTF8(s, max: maxTextBytes)
        var d = Data([MessageType.injectText.rawValue])
        d.appendBE(UInt32(bytes.count))
        d.append(contentsOf: bytes)
        return d
    }

    /// The text as messages of at most 300 bytes each, never splitting a character.
    static func textChunks(_ s: String) -> [Data] {
        var out: [Data] = [], current = ""
        for ch in s {
            if (current + String(ch)).utf8.count > maxTextBytes { out.append(text(current)); current = "" }
            current.append(ch)
        }
        if !current.isEmpty { out.append(text(current)) }
        return out
    }

    /// Back, or wakes the screen when it is off.
    static func backOrScreenOn(_ action: KeyAction) -> Data { Data([MessageType.backOrScreenOn.rawValue, action.rawValue]) }
    static func rotateDevice() -> Data { Data([MessageType.rotateDevice.rawValue]) }
    /// Restarts capture: a new session, config and key frame follow.
    static func resetVideo() -> Data { Data([MessageType.resetVideo.rawValue]) }
    static func expandNotifications() -> Data { Data([MessageType.expandNotificationPanel.rawValue]) }

    static func truncatedUTF8(_ s: String, max: Int) -> [UInt8] {
        var out: [UInt8] = []
        for ch in s {
            let b = Array(String(ch).utf8)
            if out.count + b.count > max { break }
            out += b
        }
        return out
    }

    /// 0...1 to unsigned 16-bit fixed point (1.0 is 0xffff), as scrcpy's `sc_float_to_u16fp`.
    static func u16FixedPoint(_ f: Float) -> UInt16 {
        let c = max(0, min(1, f))
        let u = UInt32(c * 65536)
        return u >= 0xFFFF ? 0xFFFF : UInt16(u)
    }

    /// -1...1 to signed 16-bit fixed point, as scrcpy's `sc_float_to_i16fp`.
    static func i16FixedPoint(_ f: Float) -> Int16 {
        let c = max(-1, min(1, f))
        let i = Int32(c * 32768)
        return i >= 0x7FFF ? 0x7FFF : Int16(max(-0x8000, i))
    }
}

private extension Data {
    mutating func appendBE(_ v: UInt16) { append(contentsOf: [UInt8(v >> 8), UInt8(v & 0xFF)]) }
    mutating func appendBE(_ v: UInt32) { append(contentsOf: [UInt8(v >> 24), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)]) }
    mutating func appendBE(_ v: UInt64) { appendBE(UInt32(v >> 32)); appendBE(UInt32(v & 0xFFFF_FFFF)) }
    mutating func appendPosition(x: Int, y: Int, width: Int, height: Int) {
        appendBE(UInt32(bitPattern: Int32(clamping: x)))
        appendBE(UInt32(bitPattern: Int32(clamping: y)))
        appendBE(UInt16(clamping: Swift.max(0, width)))
        appendBE(UInt16(clamping: Swift.max(0, height)))
    }
}
