import Foundation
import ImageIO
import CoreGraphics
import JoinerProtocol
import Synchronization

/// Orientation and multi-screen devices (the iPhone Duo). simctl can't rotate; CoreDevice's
/// `devicectl` can, for simulators too since Xcode 27, except the Duo, which has its own control. A folding phone has a screen per panel and
/// simctl captures the outer one unless told otherwise, so screenshots pick the panel that's lit.
extension Simctl {
    /// Turns the device. A folding phone takes its own orientation event (devicectl leaves its
    /// open inner screen drawn sideways), the same one Device Hub's rotate button sends.
    public func setOrientation(_ udid: String, _ orientation: DeviceOrientation) async throws {
        if (try? await panels(udid))?.count ?? 0 > 1 {
            try await runDuoHelper(udid, ["orientation", DuoHelper.orientationValue(orientation)])
            return
        }
        try await runner.runChecked(CommandSpec("xcrun", ["devicectl", "device", "orientation", "set",
                                                          "--device", udid, orientation.rawValue], timeout: 30))
    }

    /// The device's built-in screens (outer then inner on a Duo; one on other phones).
    public func panels(_ udid: String) async throws -> [SimDisplay] {
        SimDisplay.parse(try await run(["io", udid, "enumerate"], timeout: 20).stdout)
    }

    /// A screenshot of one screen. `auto` is whichever is on: on a folding phone the inner screen
    /// when it is lit (open or half open), else the outer one. The outer screen can stay lit while
    /// open, so the inner one decides.
    public func litScreenshot(_ udid: String, screen: SimScreen = .auto) async throws -> Data {
        let panels = (try? await self.panels(udid)) ?? []
        guard let inner = SimFoldSupport.innerPanel(panels), let outer = SimFoldSupport.outerPanel(panels) else {
            guard screen == .auto else { throw AppDevError.invalid("Only a folding phone (the iPhone Duo) has an inner and outer screen.") }
            return try await screenshot(udid)
        }
        switch screen {
        case .inner: return try await screenshot(udid, display: inner.id)
        case .outer: return try await screenshot(udid, display: outer.id)
        case .auto:
            let shot = try await screenshot(udid, display: inner.id)
            return ImageLuma.isDark(shot) ? try await screenshot(udid, display: outer.id) : shot
        }
    }

    func moveHinge(_ udid: String, degrees: Double, panels: [SimDisplay]) async throws {
        try await runDuoHelper(udid, ["hinge", SimFoldSupport.hingeArgument(degrees)])
        // The inner screen (the bigger one; enumerate order changes between boots) takes a moment
        // to light up or switch off, and flickers on the way (live, an opening phone showed a lit
        // frame, then a dark one, then lit). Wait until two reads in a row agree, so the next
        // screenshot shows the new pose. The outer screen can stay lit while open, so it says
        // nothing either way.
        guard let inner = SimFoldSupport.innerPanel(panels) else { return }
        let wantLit = FoldPose(hingeDegrees: degrees) != .closed
        let deadline = ContinuousClock.now + .seconds(6)
        var settled = 0
        while ContinuousClock.now < deadline {
            let lit = (try? await screenshot(udid, display: inner.id)).map { !ImageLuma.isDark($0) }
            settled = lit == wantLit ? settled + 1 : 0
            if settled == 2 { return }
            try await Task.sleep(for: .milliseconds(250))
        }
    }

    private func runDuoHelper(_ udid: String, _ args: [String]) async throws {
        let helper = try await DuoHelper.path(runner: runner)
        try await run(SimFoldSupport.spawnArguments(udid: udid, helper: helper, args), timeout: 20)
    }

    public func screenshot(_ udid: String, display: String) async throws -> Data {
        try await capturePNG(["io", udid, "screenshot", "--type=png", "--display=\(display)"])
    }

    /// Runs `simctl <args> <file>` for a screenshot and returns the PNG as soon as the file is whole.
    /// simctl writes it within a second, then tags it with Spotlight metadata, which blocks for about
    /// 40 s while the Mac's metadata server is slow; the picture doesn't need to wait for that.
    func capturePNG(_ args: [String], timeout: TimeInterval = 30) async throws -> Data {
        let file = FileManager.default.temporaryDirectory.appending(path: "joiner-sim-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: file) }
        let spec = spec(args + [file.path], timeout: timeout)
        guard let handle = try? await runner.start(spec) else {
            // A runner that can't keep a process running: run it to the end.
            let r = try await runner.runChecked(spec)
            return try PNGFile.check((try? Data(contentsOf: file)) ?? r.stdout)
        }
        let exit = Mutex<CommandResult?>(nil)
        let watcher = Task { let r = await handle.wait(); exit.withLock { $0 = r } }
        defer { watcher.cancel() }
        let deadline = ContinuousClock.now + .seconds(timeout)
        while true {
            let ended = exit.withLock { $0 }   // read before the file, so a finished run's file is final
            if let png = PNGFile.whole(at: file) {
                if ended == nil { handle.terminate() }
                return png
            }
            if let r = ended {
                if r.exitCode == 0 { return try PNGFile.check(r.stdout) }
                throw AppDevError.commandFailed(command: spec.display, exitCode: r.exitCode, stderr: r.err)
            }
            guard ContinuousClock.now < deadline else {
                handle.terminate()
                throw AppDevError.timedOut(command: spec.display)
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }
}

/// Which screen of a folding phone to capture.
public enum SimScreen: String, Sendable, CaseIterable {
    case auto, inner, outer
}

/// Checks on screenshot files.
enum PNGFile {
    static let signature: [UInt8] = [0x89, 0x50, 0x4E, 0x47]
    /// The IEND chunk that ends every PNG: length 0, type, CRC.
    static let end: [UInt8] = [0, 0, 0, 0, 0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82]

    static func check(_ data: Data) throws -> Data {
        guard data.starts(with: signature) else { throw AppDevError.parse("screenshot output is not a PNG (\(data.count) bytes)") }
        return data
    }

    /// The file's bytes once they form a whole PNG.
    static func whole(at url: URL) -> Data? {
        guard let data = try? Data(contentsOf: url), isWhole(data) else { return nil }
        return data
    }

    static func isWhole(_ data: Data) -> Bool {
        data.starts(with: signature) && data.suffix(end.count).elementsEqual(end)
    }
}

/// One built-in screen from `simctl io enumerate`.
public struct SimDisplay: Sendable, Hashable {
    public var id: String
    public var width: Int
    public var height: Int

    /// Built-in panels are the framebuffer displays with pixel size casting; external, CarPlay and
    /// capture ports are left out.
    public static func parse(_ data: Data) -> [SimDisplay] {
        let text = String(decoding: data, as: UTF8.self)
        var out: [SimDisplay] = []
        for block in text.components(separatedBy: "Port:").dropFirst() {
            guard block.contains("Class: Display"), block.contains("Pixel size casting = Yes"),
                  let id = value("UUID:", in: block) else { continue }
            let w = value("Default width:", in: block).flatMap(Int.init) ?? 0
            let h = value("Default height:", in: block).flatMap(Int.init) ?? 0
            out.append(SimDisplay(id: id, width: w, height: h))
        }
        return out
    }

    private static func value(_ key: String, in block: String) -> String? {
        guard let r = block.range(of: key) else { return nil }
        let rest = block[r.upperBound...]
        return rest.prefix { $0 != "\n" }.trimmingCharacters(in: .whitespaces)
    }
}

/// A cheap "is this screen off" check on a tiny thumbnail.
public enum ImageLuma {
    public static func isDark(_ data: Data, threshold: Double = 0.02) -> Bool {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let thumb = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceThumbnailMaxPixelSize: 24,
              ] as CFDictionary) else { return false }
        let w = thumb.width, h = thumb.height
        var px = [UInt8](repeating: 0, count: w * h * 4)
        let drew = px.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.draw(thumb, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drew, w * h > 0 else { return false }
        var sum = 0.0
        for i in stride(from: 0, to: px.count, by: 4) {
            sum += 0.2126 * Double(px[i]) + 0.7152 * Double(px[i + 1]) + 0.0722 * Double(px[i + 2])
        }
        return sum / Double(w * h) / 255 < threshold
    }
}

/// Builds, once per source version, the simulator executable that posts iPhone Duo controls. It's
/// C compiled with the iOS simulator SDK, since only a process inside the simulator can reach its
/// HID event system.
enum DuoHelper {
    /// The events Device Hub's pose and rotate controls send: page 0xFF61, usage 0x5B, carrying a
    /// binary IOCFSerialize dictionary. The hinge is a "range" in degrees; orientation an "enum".
    /// Event system client type 4 (simple) may dispatch them; type 0 (admin) is silently dropped.
    static let source = #"""
    #include <CoreFoundation/CoreFoundation.h>
    #include <dlfcn.h>
    #include <mach/mach_time.h>
    #include <stdio.h>
    #include <stdlib.h>
    #include <string.h>

    int main(int argc, char **argv) {
        if (argc < 3) { fprintf(stderr, "usage: joiner-duo hinge <degrees> | orientation <portrait|landscape-left|landscape-right|pud>\n"); return 2; }
        void *h = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW);
        if (!h) { fprintf(stderr, "IOKit not found\n"); return 1; }
        CFDataRef (*serialize)(CFTypeRef, CFOptionFlags) = dlsym(h, "IOCFSerialize");
        void *(*vendorEvent)(CFAllocatorRef, uint64_t, uint32_t, uint32_t, uint32_t, const uint8_t *, CFIndex, uint32_t) =
            dlsym(h, "IOHIDEventCreateVendorDefinedEvent");
        void *(*client)(CFAllocatorRef, int, CFDictionaryRef) = dlsym(h, "IOHIDEventSystemClientCreateWithType");
        void (*dispatch)(void *, void *) = dlsym(h, "IOHIDEventSystemClientDispatchEvent");
        if (!serialize || !vendorEvent || !client || !dispatch) { fprintf(stderr, "HID functions not found\n"); return 1; }

        CFTypeRef type, value, source;
        if (strcmp(argv[1], "hinge") == 0) {
            double deg = atof(argv[2]);
            type = CFSTR("range"); source = CFSTR("hinge-slider-control");
            value = CFNumberCreate(NULL, kCFNumberDoubleType, &deg);
        } else if (strcmp(argv[1], "orientation") == 0) {
            type = CFSTR("enum"); source = CFSTR("orientation-picker-control");
            value = CFStringCreateWithCString(NULL, argv[2], kCFStringEncodingUTF8);
        } else {
            fprintf(stderr, "unknown control %s\n", argv[1]); return 2;
        }
        const void *keys[] = { CFSTR("type"), CFSTR("value"), CFSTR("source"), CFSTR("provider") };
        const void *vals[] = { type, value, source, CFSTR("com.apple.Virtualization.VirtualMachines") };
        CFDictionaryRef dict = CFDictionaryCreate(NULL, keys, vals, 4, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
        CFDataRef data = serialize(dict, 1);
        if (!data) { fprintf(stderr, "could not serialize the payload\n"); return 1; }
        void *event = vendorEvent(NULL, mach_absolute_time(), 0xFF61, 0x5B, 0, CFDataGetBytePtr(data), CFDataGetLength(data), 0);
        void *c = client(NULL, 4, NULL);
        if (!event || !c) { fprintf(stderr, "could not create the HID event\n"); return 1; }
        dispatch(c, event);
        return 0;
    }
    """#

    /// Device Hub's names for the four ways to hold the phone.
    static func orientationValue(_ o: DeviceOrientation) -> String {
        switch o {
        case .portrait: "portrait"
        case .landscapeLeft: "landscape-left"
        case .landscapeRight: "landscape-right"
        case .portraitUpsideDown: "pud"
        }
    }

    static func path(runner: any CommandRunner) async throws -> String {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appending(path: "JoinerCode/sim-helpers")
        let binary = dir.appending(path: "joiner-duo-\(stableHash(source))")
        if FileManager.default.isExecutableFile(atPath: binary.path) { return binary.path }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let src = dir.appending(path: "joiner-duo-\(UUID().uuidString).c")
        defer { try? FileManager.default.removeItem(at: src) }
        try Data(source.utf8).write(to: src)
        let tmp = binary.path + ".tmp-\(UUID().uuidString)"
        try await runner.runChecked(CommandSpec("xcrun", ["-sdk", "iphonesimulator", "clang", "-target", "arm64-apple-ios17.0-simulator",
                                                          "-framework", "CoreFoundation", "-O2", "-o", tmp, src.path], timeout: 120))
        try await runner.runChecked(CommandSpec("/usr/bin/codesign", ["-s", "-", "-f", tmp], timeout: 30))
        _ = try? FileManager.default.removeItem(atPath: binary.path)
        try FileManager.default.moveItem(atPath: tmp, toPath: binary.path)
        return binary.path
    }

    /// FNV-1a, so the cached build changes when the source does (Swift's hashValue is seeded per run).
    static func stableHash(_ s: String) -> String {
        var h: UInt64 = 0xcbf29ce484222325
        for b in s.utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        return String(h, radix: 16)
    }
}
