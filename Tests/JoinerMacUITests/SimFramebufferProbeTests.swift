import Testing
import Foundation
import CoreGraphics
import CoreImage
import ImageIO
import IOSurface
import UniformTypeIdentifiers
@testable import JoinerMacUI

// A debug check of the private frame path against a real, already booted simulator. Off unless
// JOINER_SIM_PROBE_UDID names one. It only reads: it attaches to the device's screens, writes one PNG
// per built-in display (turned upright) into JOINER_SIM_PROBE_OUT (default: a temp folder) and prints
// what it found. It never sends input and never boots, installs or shuts anything down.
//
//   JOINER_SIM_PROBE_UDID=<booted udid> JOINER_SIM_PROBE_OUT=/some/dir \
//     scripts/with-build-lock.sh xcrun swift test --filter SimFramebufferProbe

private let probeUDID = ProcessInfo.processInfo.environment["JOINER_SIM_PROBE_UDID"]

@Suite struct SimFramebufferProbe {
    @Test(.enabled(if: probeUDID != nil, "Set JOINER_SIM_PROBE_UDID to a booted simulator's UDID"))
    func attachesAndWritesEveryDisplay() async throws {
        let udid = try #require(probeUDID)
        let out = URL(fileURLWithPath: ProcessInfo.processInfo.environment["JOINER_SIM_PROBE_OUT"]
                      ?? NSTemporaryDirectory() + "joiner-sim-probe")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

        guard case .found(_, let screens) = await CoreSim.screens(udid: udid) else {
            Issue.record("No framebuffer for \(udid): CoreSimulator didn't give its screens")
            return
        }
        print("[sim-probe] \(udid): \(screens.count) built-in screen(s); main scale \(await CoreSim.mainScale(udid: udid).map { "\($0)" } ?? "unknown")")
        #expect(!screens.isEmpty)
        for (i, screen) in screens.enumerated() {
            let info = screen.info
            let turns = SimGeometry.quarterTurns(screen: info, fallback: nil)
            guard let surface = screen.surface?.ref else {
                print("[sim-probe] screen \(i) \(info.name) id \(info.screenID.map(String.init) ?? "?"): no surface (panel off)")
                continue
            }
            let w = IOSurfaceGetWidth(surface), h = IOSurfaceGetHeight(surface)
            let dark = SurfaceProbe.isDark(surface).map { $0 ? "dark" : "lit" } ?? "unreadable"
            let upright = SimGeometry.uprightSize(CGSize(width: w, height: h), turns: turns)
            let points = SimGeometry.points(upright, scale: info.scale ?? SimScale.guess(pixels: upright))
            print("[sim-probe] screen \(i) \(info.name) id \(info.screenID.map(String.init) ?? "?") surface \(w)x\(h)"
                  + " scale \(info.scale.map { "\($0)" } ?? "unknown") uiOrientation \(info.uiOrientation.map(String.init) ?? "?")"
                  + " turns \(turns) upright points \(Int(points.width))x\(Int(points.height)) \(dark)"
                  + " touch target 0x\(String(IndigoHID.touchTarget(info), radix: 16))")
            #expect(w > 0 && h > 0)
            #expect(info.scale != nil)

            let orientation: CGImagePropertyOrientation = [.up, .right, .down, .left][SimGeometry.normalized(turns)]
            let image = CIImage(ioSurface: surface).oriented(orientation)
            let cg = try #require(CIContext().createCGImage(image, from: image.extent))
            let name = info.name.isEmpty ? "screen" : info.name
            let file = out.appending(path: "\(udid.prefix(8))-display\(i)-\(name).png")
            let dest = try #require(CGImageDestinationCreateWithURL(file as CFURL, UTType.png.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(dest, cg, nil)
            #expect(CGImageDestinationFinalize(dest))
            print("[sim-probe] wrote \(file.path) (\(cg.width)x\(cg.height))")
        }
    }
}
