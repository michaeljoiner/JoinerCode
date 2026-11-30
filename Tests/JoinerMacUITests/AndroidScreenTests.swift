import Foundation
import CoreGraphics
import CoreMedia
import CoreVideo
import VideoToolbox
import Testing
@testable import JoinerMacUI

// Byte fixtures are built here by hand from the layout the 5.0.1 server writes (Streamer.writeSessionMeta,
// writeFrameMeta, writeVideoHeader; DesktopConnection.sendDeviceMeta) and reads (ControlMessageReader).

private func be32(_ v: UInt32) -> [UInt8] { [UInt8(v >> 24), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)] }
private func be64(_ v: UInt64) -> [UInt8] { be32(UInt32(v >> 32)) + be32(UInt32(v & 0xFFFF_FFFF)) }
private func deviceMeta(_ name: String) -> [UInt8] { Array(name.utf8) + [UInt8](repeating: 0, count: 64 - name.utf8.count) }
private func sessionMeta(_ w: UInt32, _ h: UInt32, flag: Bool = false) -> [UInt8] { be32(flag ? 0x8000_0001 : 0x8000_0000) + be32(w) + be32(h) }
private func frame(_ payload: [UInt8], pts: UInt64, config: Bool = false, key: Bool = false) -> [UInt8] {
    var head = config ? UInt64(1) << 62 : pts
    if key && !config { head |= UInt64(1) << 61 }
    return be64(head) + be32(UInt32(payload.count)) + payload
}

private let sps: [UInt8] = [0x67, 0x42, 0xC0, 0x1F, 0x8C, 0x68]
private let pps: [UInt8] = [0x68, 0xCE, 0x3C, 0x80]
private let idr: [UInt8] = [0x65, 0x88, 0x84, 0x00, 0x33]
private let slice: [UInt8] = [0x41, 0x9A, 0x00, 0x01, 0x02]

@Suite struct ScrcpyVersionTests {
    @Test func parsesVersionLine() {
        let out = "scrcpy 5.0.1 <https://github.com/Genymobile/scrcpy>\n\nDependencies (compiled / linked):\n - SDL: 3.4.18 / 3.4.18\n"
        let v = Scrcpy.parseVersionOutput(out)
        #expect(v?.text == "5.0.1")
        #expect(v?.major == 5 && v?.minor == 0 && v?.patch == 1)
        #expect(v.map(Scrcpy.isSupported) == true)
    }

    @Test func otherMajorsAreNotSupported() {
        #expect(Scrcpy.parseVersionOutput("scrcpy 3.3.4 <https://github.com/Genymobile/scrcpy>").map(Scrcpy.isSupported) == false)
        #expect(Scrcpy.parseVersionOutput("scrcpy 6.0 <x>").map(Scrcpy.isSupported) == false)
        #expect(Scrcpy.parseVersionOutput("no version here") == nil)
        #expect(Scrcpy.Version("v5") == nil)
    }

    @Test func keepsExactTextForTheServer() {
        // The server compares the whole string with its own BuildConfig.VERSION_NAME.
        #expect(Scrcpy.Version("5.1-rc2")?.text == "5.1-rc2")
        #expect(Scrcpy.Version("5.1-rc2")?.major == 5)
    }

    @Test func versionFromCellarPath() {
        #expect(AndroidTooling.versionInCellarPath("/opt/homebrew/Cellar/scrcpy/5.0.1/share/scrcpy/scrcpy-server")?.text == "5.0.1")
        #expect(AndroidTooling.versionInCellarPath("/usr/local/share/scrcpy/scrcpy-server") == nil)
    }

    @Test func serverCommandLine() {
        let v = Scrcpy.Version("5.0.1")!
        let o = Scrcpy.ServerOptions(scid: 0x1234abcd)
        let a = Scrcpy.serverShellArguments(jar: Scrcpy.devicePath(version: v), version: v, options: o)
        #expect(Array(a.prefix(6)) == ["shell", "CLASSPATH=/data/local/tmp/joiner-scrcpy-5.0.1.jar", "app_process", "/",
                                        "com.genymobile.scrcpy.Server", "5.0.1"])
        #expect(a.contains("scid=1234abcd"))
        #expect(a.contains("tunnel_forward=true") && a.contains("audio=false") && a.contains("video_codec=h264"))
        #expect(a.contains("send_stream_meta=true") && a.contains("send_frame_meta=true") && a.contains("send_dummy_byte=true"))
        #expect(a.contains("power_on=false"))
        #expect(Scrcpy.socketName(scid: 0x1234abcd) == "scrcpy_1234abcd")
        #expect(Scrcpy.socketName(scid: 0xab) == "scrcpy_000000ab")
        for _ in 0..<50 { #expect(Scrcpy.randomSCID() < 0x8000_0000) }
    }
}

@Suite struct ScrcpyStreamTests {
    @Test func parsesHeaderSessionAndFrames() throws {
        var bytes: [UInt8] = [0] + deviceMeta("sdk_gphone64_arm64") + be32(Scrcpy.codecH264)
        bytes += sessionMeta(1080, 2400)
        bytes += frame([0, 0, 0, 1] + sps + [0, 0, 0, 1] + pps, pts: 0, config: true)
        bytes += frame([0, 0, 0, 1] + idr, pts: 16_666, key: true)
        bytes += frame([0, 0, 1] + slice, pts: 33_333)
        var p = ScrcpyVideoParser(expectDummyByte: true)
        let events = try p.feed(Data(bytes))
        #expect(events.count == 6)
        #expect(events[0] == .deviceName("sdk_gphone64_arm64"))
        #expect(events[1] == .codec(Scrcpy.codecH264))
        #expect(events[2] == .session(width: 1080, height: 2400))
        guard case .packet(let config) = events[3], case .packet(let key) = events[4], case .packet(let delta) = events[5] else {
            Issue.record("expected packets"); return
        }
        #expect(config.config && config.pts == nil && !config.keyFrame)
        #expect(key.keyFrame && !key.config && key.pts == 16_666)
        #expect(!delta.keyFrame && delta.pts == 33_333 && delta.data == Data([0, 0, 1] + slice))
        #expect(p.pending == 0)
    }

    @Test func handlesBytesArrivingOneAtATime() throws {
        let bytes: [UInt8] = deviceMeta("Pixel") + be32(Scrcpy.codecH264) + sessionMeta(720, 1280)
            + frame([1, 2, 3, 4, 5, 6, 7], pts: 99, key: true) + sessionMeta(1280, 720, flag: true)
        var p = ScrcpyVideoParser()
        var events: [ScrcpyVideoParser.Event] = []
        for b in bytes { events += try p.feed(Data([b])) }
        #expect(events == [.deviceName("Pixel"), .codec(Scrcpy.codecH264), .session(width: 720, height: 1280),
                           .packet(.init(config: false, keyFrame: true, pts: 99, data: Data([1, 2, 3, 4, 5, 6, 7]))),
                           .session(width: 1280, height: 720)])
    }

    @Test func foldStartsANewSession() throws {
        // Closing a foldable: the server restarts capture at the outer display's size.
        var p = ScrcpyVideoParser(expectDeviceMeta: false)
        _ = try p.feed(Data(be32(Scrcpy.codecH264) + sessionMeta(1768, 2208)))
        let e = try p.feed(Data(sessionMeta(1080, 2092) + frame([0, 0, 0, 1] + sps + [0, 0, 0, 1] + pps, pts: 0, config: true)))
        #expect(e.first == .session(width: 1080, height: 2092))
        #expect(e.count == 2)
    }

    @Test func disabledAndErrorStreams() {
        var a = ScrcpyVideoParser(expectDeviceMeta: false)
        #expect(throws: ScrcpyStreamError.streamDisabled(error: false)) { try a.feed(Data(be32(0))) }
        var b = ScrcpyVideoParser(expectDeviceMeta: false)
        #expect(throws: ScrcpyStreamError.streamDisabled(error: true)) { try b.feed(Data(be32(1))) }
    }

    @Test func rejectsHugePackets() {
        var p = ScrcpyVideoParser(expectDeviceMeta: false)
        let bytes = be32(Scrcpy.codecH264) + be64(5) + be32(UInt32(ScrcpyVideoParser.maxPacket + 1))
        #expect(throws: ScrcpyStreamError.packetTooLarge(ScrcpyVideoParser.maxPacket + 1)) { try p.feed(Data(bytes)) }
    }

    @Test func waitsForTheWholePayload() throws {
        var p = ScrcpyVideoParser(expectDeviceMeta: false)
        _ = try p.feed(Data(be32(Scrcpy.codecH264)))
        let whole = frame([9, 9, 9, 9], pts: 1)
        #expect(try p.feed(Data(whole.prefix(14))).isEmpty)
        #expect(try p.feed(Data(whole.dropFirst(14))).count == 1)
    }
}

@Suite struct ScrcpyControlTests {
    @Test func touchIs32BytesBigEndian() {
        let d = [UInt8](ScrcpyControl.touch(.down, x: 100, y: 2000, width: 1080, height: 2400))
        #expect(d.count == 32)
        #expect(d[0] == 2 && d[1] == 0)                                     // type, ACTION_DOWN
        #expect(Array(d[2..<10]) == be64(0xFFFF_FFFF_FFFF_FFFE))           // finger pointer (-2)
        #expect(Array(d[10..<14]) == be32(100) && Array(d[14..<18]) == be32(2000))
        #expect(Array(d[18..<20]) == [0x04, 0x38] && Array(d[20..<22]) == [0x09, 0x60])   // 1080, 2400
        #expect(Array(d[22..<24]) == [0xFF, 0xFF])                         // pressure 1.0
        #expect(Array(d[24..<32]) == [UInt8](repeating: 0, count: 8))      // no buttons
        let up = [UInt8](ScrcpyControl.touch(.up, x: 1, y: 2, width: 3, height: 4))
        #expect(up[1] == 1 && Array(up[22..<24]) == [0, 0])
        #expect([UInt8](ScrcpyControl.touch(.move, x: 0, y: 0, width: 1, height: 1))[1] == 2)
    }

    @Test func scrollIs21BytesWithFixedPoint() {
        let d = [UInt8](ScrcpyControl.scroll(x: 5, y: 6, width: 720, height: 1280, h: 0, v: 1))
        #expect(d.count == 21 && d[0] == 3)
        #expect(Array(d[1..<5]) == be32(5) && Array(d[5..<9]) == be32(6))
        #expect(Array(d[13..<15]) == [0, 0])
        // 1 notch is 1/16: 0x0800 in signed 1.15 fixed point.
        #expect(Array(d[15..<17]) == [0x08, 0x00])
        let down = [UInt8](ScrcpyControl.scroll(x: 0, y: 0, width: 1, height: 1, h: 0, v: -100))
        #expect(Array(down[15..<17]) == [0x80, 0x00])   // clamped to -1
    }

    @Test func keysAndText() {
        let k = [UInt8](ScrcpyControl.key(.down, keycode: AndroidKey.back.rawValue))
        #expect(k == [0, 0] + be32(4) + be32(0) + be32(0))
        #expect(ScrcpyControl.press(keycode: 3).count == 28)
        let t = [UInt8](ScrcpyControl.text("hé"))
        #expect(t == [1] + be32(3) + [0x68, 0xC3, 0xA9])
        #expect([UInt8](ScrcpyControl.rotateDevice()) == [11])
        #expect([UInt8](ScrcpyControl.resetVideo()) == [17])
        #expect([UInt8](ScrcpyControl.backOrScreenOn(.up)) == [4, 1])
    }

    @Test func longTextIsSplitOnCharacterBoundaries() {
        let s = String(repeating: "é", count: 200)   // 400 bytes
        let chunks = ScrcpyControl.textChunks(s)
        #expect(chunks.count == 2)
        let bodies = chunks.map { String(decoding: $0.dropFirst(5), as: UTF8.self) }
        #expect(bodies.joined() == s)
        #expect(chunks.allSatisfy { $0.count - 5 <= ScrcpyControl.maxTextBytes })
    }

    @Test func fixedPointEdges() {
        #expect(ScrcpyControl.u16FixedPoint(1) == 0xFFFF)
        #expect(ScrcpyControl.u16FixedPoint(0.5) == 0x8000)
        #expect(ScrcpyControl.u16FixedPoint(-3) == 0)
        #expect(ScrcpyControl.i16FixedPoint(1) == 0x7FFF)
        #expect(ScrcpyControl.i16FixedPoint(-1) == -0x8000)
    }
}

@Suite struct AnnexBTests {
    @Test func splitsOnBothStartCodes() {
        let d = Data([0, 0, 0, 1] + sps + [0, 0, 1] + pps + [0, 0, 0, 1] + idr)
        let u = AnnexB.units(d)
        #expect(u == [Data(sps), Data(pps), Data(idr)])
        #expect(AnnexB.parameterSets(d)?.sps == Data(sps))
        #expect(AnnexB.parameterSets(Data([0, 0, 0, 1] + idr)) == nil)
    }

    @Test func avccDropsParameterSetsAndPrefixesLengths() {
        let d = Data([0, 0, 0, 1] + sps + [0, 0, 0, 1] + pps + [0, 0, 0, 1, 0x09, 0xF0] + [0, 0, 0, 1] + idr)
        #expect([UInt8](AnnexB.avcc(d)) == be32(UInt32(idr.count)) + idr)
    }

    @Test func decodesAFrameEncodedHere() throws {
        // A real stream without a device: VideoToolbox encodes one frame, it goes through Annex B the way
        // MediaCodec sends it, and the decoder must give the picture back at its size.
        let encoded = try #require(TestEncoder.encodeOneFrame(width: 160, height: 96))
        let decoder = H264Decoder()
        #expect(decoder.configure(encoded.config))
        // Before any key frame a delta frame is skipped, not decoded into garbage.
        #expect(decoder.decode(Data([0, 0, 0, 1] + slice), keyFrame: false, pts: 1) == nil)
        let image = try #require(decoder.decode(encoded.frame, keyFrame: true, pts: 0))
        #expect(CVPixelBufferGetWidth(image) == 160 && CVPixelBufferGetHeight(image) == 96)
        #expect(CVPixelBufferGetIOSurface(image) != nil)
        // The same config again keeps the session.
        #expect(decoder.configure(encoded.config))
        #expect(decoder.decodedFrames == 1)
    }
}

/// Encodes one solid frame with VideoToolbox and returns it as Annex B: config (SPS and PPS) and frame.
enum TestEncoder {
    static func encodeOneFrame(width: Int, height: Int) -> (config: Data, frame: Data)? {
        var session: VTCompressionSession?
        guard VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_H264,
                                         encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil,
                                         outputCallback: nil, refcon: nil, compressionSessionOut: &session) == noErr, let session else { return nil }
        defer { VTCompressionSessionInvalidate(session) }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_Baseline_AutoLevel)
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &pb)
        guard let pb else { return nil }
        CVPixelBufferLockBaseAddress(pb, [])
        if let base = CVPixelBufferGetBaseAddress(pb) { memset(base, 0x80, CVPixelBufferGetDataSize(pb)) }
        CVPixelBufferUnlockBaseAddress(pb, [])
        final class Box: @unchecked Sendable { var sample: CMSampleBuffer? }
        let box = Box()
        let props = [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
        VTCompressionSessionEncodeFrame(session, imageBuffer: pb, presentationTimeStamp: CMTime(value: 0, timescale: 30),
                                        duration: .invalid, frameProperties: props, infoFlagsOut: nil) { status, _, sample in
            if status == noErr { box.sample = sample }
        }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        guard let sample = box.sample, let fmt = CMSampleBufferGetFormatDescription(sample),
              let block = CMSampleBufferGetDataBuffer(sample) else { return nil }
        var config = Data()
        for i in 0..<2 {
            var ptr: UnsafePointer<UInt8>?
            var size = 0
            guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: i, parameterSetPointerOut: &ptr,
                                                                     parameterSetSizeOut: &size, parameterSetCountOut: nil,
                                                                     nalUnitHeaderLengthOut: nil) == noErr, let ptr else { return nil }
            config += Data([0, 0, 0, 1]) + Data(bytes: ptr, count: size)
        }
        var length = 0
        var raw: UnsafeMutablePointer<CChar>?
        guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &raw) == noErr,
              let raw else { return nil }
        let avcc = Data(bytes: raw, count: length)
        var frame = Data(), i = avcc.startIndex
        while i + 4 <= avcc.endIndex {
            let n = Int(avcc[i]) << 24 | Int(avcc[i + 1]) << 16 | Int(avcc[i + 2]) << 8 | Int(avcc[i + 3])
            guard i + 4 + n <= avcc.endIndex else { return nil }
            frame += Data([0, 0, 0, 1]) + avcc[(i + 4)..<(i + 4 + n)]
            i += 4 + n
        }
        return (config, frame)
    }
}

@Suite struct AndroidPointMapperTests {
    @Test func fitsAndFills() {
        // A 1080x2400 phone in a 174x380 frame, filled: the sides are cropped a little.
        let view = CGSize(width: 174, height: 380), video = CGSize(width: 1080, height: 2400)
        let center = AndroidPointMapper.videoPoint(CGPoint(x: 87, y: 190), view: view, video: video, fill: true)
        #expect(center == CGPoint(x: 540, y: 1200))
        let top = AndroidPointMapper.videoPoint(CGPoint(x: 87, y: 0), view: view, video: video, fill: true)
        // The fill crops about 3 points off the top and bottom, so the frame's top edge is ~20 px down.
        #expect(top?.x == 540)
        #expect((top?.y ?? -1) > 15 && (top?.y ?? 99) < 25)
        // Fitted: the picture is narrower than the view; a click in the bar is outside.
        let wide = CGSize(width: 400, height: 380)
        #expect(AndroidPointMapper.videoPoint(CGPoint(x: 5, y: 190), view: wide, video: video, fill: false) == nil)
        #expect(AndroidPointMapper.videoPoint(CGPoint(x: 5, y: 190), view: wide, video: video, fill: false, clamp: true)?.x == 0)
    }

    @Test func farEdgeIsTheLastPixel() {
        let p = AndroidPointMapper.videoPoint(CGPoint(x: 100, y: 200), view: CGSize(width: 100, height: 200),
                                              video: CGSize(width: 1000, height: 2000), fill: true)
        #expect(p == CGPoint(x: 999, y: 1999))
    }

    @Test func rotationSwapsTheVideoSize() {
        // Turned to landscape the stream becomes 2400x1080 and the frame goes wide.
        let view = CGSize(width: 340, height: 153)
        let land = CGSize(width: 2400, height: 1080)
        let p = AndroidPointMapper.videoPoint(CGPoint(x: 340, y: 0), view: view, video: land, fill: true, clamp: true)
        #expect(p?.x == 2399)
        #expect(p?.y ?? -1 < 20)
        let portrait = AndroidPointMapper.videoPoint(CGPoint(x: 340, y: 0), view: view, video: CGSize(width: 1080, height: 2400), fill: false, clamp: true)
        #expect(portrait != p)
    }

    @Test func postureChangeFollowsTheNewDisplay() {
        // Mow_Fold open (1768x2208, scaled by max_size to 1152x1440) then closed (outer display).
        let view = CGSize(width: 174, height: 217)
        let open = AndroidPointMapper.videoPoint(CGPoint(x: 87, y: 108), view: view, video: CGSize(width: 1152, height: 1440), fill: true)
        let closed = AndroidPointMapper.videoPoint(CGPoint(x: 87, y: 108), view: view, video: CGSize(width: 704, height: 1440), fill: true)
        #expect(open?.x == 576)
        #expect((open?.y ?? 0) >= 715 && (open?.y ?? 0) <= 718)
        #expect(closed?.x == 352)
    }

    @Test func degenerateSizes() {
        #expect(AndroidPointMapper.videoPoint(.zero, view: .zero, video: CGSize(width: 1, height: 1), fill: true) == nil)
        #expect(AndroidPointMapper.videoPoint(.zero, view: CGSize(width: 1, height: 1), video: .zero, fill: true) == nil)
    }

    @Test func keys() {
        #expect(AndroidKey.forMacKey(53) == .back)
        #expect(AndroidKey.forMacKey(51) == .del)
        #expect(AndroidKey.forMacKey(36) == .enter)
        #expect(AndroidKey.forMacKey(0) == nil)            // "a" types text instead
        #expect(AndroidKey(name: "recents") == .appSwitch)
        #expect(AndroidKey(name: "volume_down") == .volumeDown)
        #expect(AndroidKey.typedText("a") == "a")
        #expect(AndroidKey.typedText("\u{7F}") == nil)
        #expect(AndroidKey.typedText("\u{F700}") == nil)  // arrow key's private-use character
        #expect(AndroidPointMapper.notches(-20, precise: true) == -2)
    }
}

@Suite struct AndroidAVDTests {
    private let foldConfig = """
    avd.ini.displayname=Mow Fold
    hw.lcd.height=2208
    hw.lcd.width=1768
    hw.sensor.hinge=yes
    hw.sensor.hinge.count=1
    hw.sensor.hinge.defaults=180
    hw.sensor.hinge.ranges=0-180
    hw.sensor.hinge_angles_posture_definitions=0-30, 30-150, 150-180
    hw.sensor.posture_list=1, 2, 3
    """

    @Test func foldableFromConfig() {
        let avd = AndroidAVD(name: "Mow_Fold", path: "/x/Mow_Fold.avd", config: AndroidAVDCatalog.parseIni(foldConfig))
        #expect(avd.displayName == "Mow Fold")
        #expect(avd.foldable)
        #expect(avd.postures == [.closed, .halfOpen, .open])
        #expect(avd.bootPosture == .open)
        #expect(avd.screen == CGSize(width: 1768, height: 2208))
    }

    @Test func plainPhone() {
        let avd = AndroidAVD(name: "Pixel_9", path: nil, config: AndroidAVDCatalog.parseIni("hw.lcd.width=1080\nhw.lcd.height=2424\n"))
        #expect(!avd.foldable && avd.postures.isEmpty && avd.bootPosture == nil)
        #expect(avd.displayName == "Pixel 9")
    }

    @Test func postureForAngle() {
        let list: [AndroidPosture] = [.closed, .halfOpen, .open]
        let defs = "0-30, 30-150, 150-180"
        #expect(AndroidAVDCatalog.posture(forAngle: 0, definitions: defs, postures: list) == .closed)
        #expect(AndroidAVDCatalog.posture(forAngle: 30, definitions: defs, postures: list) == .halfOpen)
        #expect(AndroidAVDCatalog.posture(forAngle: 90, definitions: defs, postures: list) == .halfOpen)
        #expect(AndroidAVDCatalog.posture(forAngle: 180, definitions: defs, postures: list) == .open)
        #expect(AndroidAVDCatalog.posture(forAngle: 10, definitions: "", postures: []) == .closed)
        #expect(AndroidPosture.halfOpen.consoleArguments == ["emu", "posture", "2"])
    }

    @Test func listAVDsOutput() {
        let out = "INFO    | Storing crashdata in: /tmp/x\nMow_Fold\nPixel_9\nWARNING | something odd\n\n"
        #expect(AndroidAVDCatalog.parseListAVDs(out) == ["Mow_Fold", "Pixel_9"])
    }

    @Test func readsAVDsFromDisk() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "avd-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: home) }
        try FileManager.default.createDirectory(atPath: home + "/Fold.avd", withIntermediateDirectories: true)
        try "path=\(home)/Fold.avd\n".write(toFile: home + "/Fold.ini", atomically: true, encoding: .utf8)
        try foldConfig.write(toFile: home + "/Fold.avd/config.ini", atomically: true, encoding: .utf8)
        let all = AndroidAVDCatalog.all(home: home)
        #expect(all.map(\.name) == ["Fold"])
        #expect(all.first?.foldable == true)
        #expect(AndroidAVDCatalog.avdHome(environment: ["ANDROID_AVD_HOME": "/a"], home: "/h") == "/a")
        #expect(AndroidAVDCatalog.avdHome(environment: [:], home: "/h") == "/h/.android/avd")
    }

    @Test func serialHelpers() {
        #expect(AndroidTooling.parseOnlineSerials("List of devices attached\nemulator-5554\tdevice\nR58M\tunauthorized\nemulator-5556\toffline\n") == ["emulator-5554"])
        #expect(AndroidTooling.parseAVDName("Mow_Fold\r\nOK\r\n") == "Mow_Fold")
        #expect(AndroidTooling.parseAVDName("KO: unknown\n") == nil)
        let c = AndroidTooling.adbCandidates(environment: ["ANDROID_HOME": "/sdk"], home: "/h")
        #expect(c.first == "/sdk/platform-tools/adb")
        #expect(AndroidTooling.scrcpyCandidates(environment: ["SCRCPY_SERVER_PATH": "/s"]).servers.first == "/s")
    }
}

/// The live check. Off unless JOINER_ANDROID_PROBE_SERIAL names a device: then it connects, saves a few
/// frames as PNG (into JOINER_ANDROID_PROBE_DIR) and prints frame size, codec and timing. Sends no input.
@Suite struct AndroidLiveProbeTests {
    @Test(.enabled(if: AndroidLiveProbe.requestedSerial != nil))
    func liveFrames() async {
        guard let serial = AndroidLiveProbe.requestedSerial else { return }
        let report = await AndroidLiveProbe.run(serial: serial)
        print(report)
        #expect(report.error == nil)
        #expect(report.frames > 0)
        #expect(!report.saved.isEmpty)
    }
}

/// The input check. Off unless JOINER_ANDROID_INPUT_SERIAL names a device of your own: it sends Home,
/// swipes, scrolls, types, Recents, rotates and (on a foldable AVD) changes posture through the panel's
/// code, saving 01-start.png, 02-after-home.png, ... into JOINER_ANDROID_PROBE_DIR.
@Suite(.serialized) struct AndroidInputProbeTests {
    @Test(.enabled(if: AndroidInputProbe.requestedSerial != nil), .timeLimit(.minutes(3)))
    @MainActor func liveInput() async {
        guard let serial = AndroidInputProbe.requestedSerial else { return }
        let result = await AndroidInputProbe.run(serial: serial)
        for f in result.failures { Issue.record(Comment(rawValue: f)) }
    }

    @Test func findsTheSearchFieldInADump() {
        let dump = """
        <?xml version='1.0' encoding='UTF-8' standalone='yes' ?><hierarchy rotation="0"><node index="0" text="" resource-id="" class="android.widget.FrameLayout" bounds="[0,0][1080,2400]"><node index="1" text="" resource-id="com.google.android.apps.nexuslauncher:id/search_container_hotseat" content-desc="Search" bounds="[66,2100][1014,2232]" /></node></hierarchy>
        """
        let p = AndroidInputProbe.searchField(inDump: dump, video: CGSize(width: 540, height: 1200))
        #expect(p == CGPoint(x: 270, y: 1083))
        #expect(AndroidInputProbe.searchField(inDump: "<hierarchy></hierarchy>", video: CGSize(width: 1, height: 1)) == nil)
    }
}

@Suite struct AndroidFoldCropTests {
    private let config: [String: String] = [
        "hw.lcd.width": "1768", "hw.lcd.height": "2208", "hw.sensor.hinge": "yes", "hw.sensor.posture_list": "1, 2, 3",
        "hw.displayRegion.0.1.xOffset": "0", "hw.displayRegion.0.1.yOffset": "0",
        "hw.displayRegion.0.1.width": "884", "hw.displayRegion.0.1.height": "2208",
        "hw.displayRegion.0.2.xOffset": "-1", "hw.displayRegion.0.2.width": "0",
        "hw.sensor.hinge.fold_to_displayRegion.0.1_at_posture": "1",
    ]

    @Test func readsTheFoldedRegion() {
        let avd = AndroidAVD(name: "Mow_Fold", path: nil, config: config)
        #expect(avd.foldedRegion == CGRect(x: 0, y: 0, width: 884, height: 2208))
        #expect(avd.foldedPostures == [.closed])
        var unset = config; unset["hw.displayRegion.0.1.width"] = "0"
        #expect(AndroidAVDCatalog.foldRegion(config: unset) == nil)
        var noPosture = config; noPosture["hw.sensor.hinge.fold_to_displayRegion.0.1_at_posture"] = nil
        #expect(AndroidAVDCatalog.foldRegion(config: noPosture)?.postures == [.closed])
    }

    @Test func cropsTheScaledVideo() {
        // max_size 1440 scales 1768x2208 to 1152x1440; the left half folds.
        let crop = AndroidFoldCrop.visibleRect(video: CGSize(width: 1152, height: 1440), lcd: CGSize(width: 1768, height: 2208),
                                               region: CGRect(x: 0, y: 0, width: 884, height: 2208))
        #expect(crop == CGRect(x: 0, y: 0, width: 576, height: 1440))
        // Turned to landscape the region no longer applies: whole picture.
        #expect(AndroidFoldCrop.visibleRect(video: CGSize(width: 1440, height: 1152), lcd: CGSize(width: 1768, height: 2208),
                                            region: CGRect(x: 0, y: 0, width: 884, height: 2208)) == nil)
        let unit = AndroidFoldCrop.contentsRect(CGRect(x: 576, y: 0, width: 576, height: 720), video: CGSize(width: 1152, height: 1440))
        #expect(unit == CGRect(x: 0.5, y: 0.5, width: 0.5, height: 0.5))
    }

    @Test func mapsClicksThroughTheCrop() {
        // A right-hand region: clicks land offset by its x.
        let crop = CGRect(x: 576, y: 0, width: 576, height: 1440)
        let view = CGSize(width: 174, height: 435)
        let p = AndroidPointMapper.videoPoint(CGPoint(x: 0, y: 0), view: view, video: CGSize(width: 1152, height: 1440), crop: crop, fill: true)
        #expect(p == CGPoint(x: 576, y: 0))
        let q = AndroidPointMapper.videoPoint(CGPoint(x: 174, y: 435), view: view, video: CGSize(width: 1152, height: 1440), crop: crop, fill: true)
        #expect(q == CGPoint(x: 1151, y: 1439))
    }

    @Test func deviceStates() {
        let out = """
        Supported states: [
          DeviceState{identifier=1, name='CLOSED', app_accessible=true, cancel_when_requester_not_on_top=false},
          DeviceState{identifier=2, name='HALF_OPENED', app_accessible=true, cancel_when_requester_not_on_top=false},
          DeviceState{identifier=3, name='OPENED', app_accessible=true, cancel_when_requester_not_on_top=false},
        ]
        """
        let s = AndroidTooling.parseDeviceStates(out)
        #expect(s == [1: "CLOSED", 2: "HALF_OPENED", 3: "OPENED"])
        #expect(s.values.compactMap(AndroidTooling.posture(stateName:)).sorted { $0.rawValue < $1.rawValue } == [.closed, .halfOpen, .open])
        #expect(AndroidTooling.posture(stateName: "REAR_DISPLAY") == nil)
    }
}
