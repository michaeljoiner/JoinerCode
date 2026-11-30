import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import Testing
import JoinerProtocol
@testable import JoinerAppDev

// Trimmed from `simctl io <iPhone Duo> enumerate`: two built-in panels (outer, inner), an
// external 8K port, a 720x480 port and the capture service, which must all be left out.
private let duoEnumerate = """
Port:
    UUID: 148DB9BD-E35A-48F8-A07E-488CE2C9929B
    Class: Unknown
    Port Identifier: com.apple.display.captureservice
Port:
    UUID: 1BC2AA36-368F-4A23-908A-C04E10434EB4
    Class: Display
    Port Identifier: com.apple.framebuffer.display
        Pixel size casting = Yes
    Default width: 1398
    Default height: 2034
Port:
    UUID: 625A3939-F85A-4FA2-9D78-A22DC4BEE642
    Class: Display
    Port Identifier: com.apple.framebuffer.display
    Default width: 7680
    Default height: 4320
Port:
    UUID: 9581689F-3DD7-4885-A2E5-467A7151DC06
    Class: Display
    Port Identifier: com.apple.framebuffer.display
        Pixel size casting = Yes
    Default width: 2007
    Default height: 2853
Port:
    UUID: 84333B7E-951E-4E1E-BC7A-5EA5D22C955B
    Class: Display
    Port Identifier: com.apple.framebuffer.display
    Default width: 720
    Default height: 480
"""

@Test func duoEnumerateListsItsTwoPanels() {
    let panels = SimDisplay.parse(Data(duoEnumerate.utf8))
    #expect(panels.map(\.id) == ["1BC2AA36-368F-4A23-908A-C04E10434EB4", "9581689F-3DD7-4885-A2E5-467A7151DC06"])
    #expect(panels.map(\.width) == [1398, 2007])
    #expect(panels.map(\.height) == [2034, 2853])
}

@Test func emptyEnumerateHasNoPanels() {
    #expect(SimDisplay.parse(Data()).isEmpty)
}

private func png(gray: CGFloat, width: Int = 40, height: Int = 60) -> Data {
    let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setFillColor(CGColor(red: gray, green: gray, blue: gray, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let out = NSMutableData()
    let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
    CGImageDestinationFinalize(dest)
    return out as Data
}

@Test func darkScreensAreTold() {
    #expect(ImageLuma.isDark(png(gray: 0)))
    #expect(ImageLuma.isDark(png(gray: 0.01)))
    #expect(!ImageLuma.isDark(png(gray: 0.3)))
    #expect(!ImageLuma.isDark(Data("not an image".utf8)))   // unreadable: never treated as off
}

@Test func quarterTurnsGoRoundBothWays() {
    #expect(DeviceOrientation.portrait.rotated(clockwise: true) == .landscapeLeft)
    #expect(DeviceOrientation.landscapeLeft.rotated(clockwise: true) == .portraitUpsideDown)
    #expect(DeviceOrientation.portrait.rotated(clockwise: false) == .landscapeRight)
    var o = DeviceOrientation.portrait
    for _ in 0..<4 { o = o.rotated(clockwise: true) }
    #expect(o == .portrait)
}

@Test func foldPosesMapToHingeAngles() {
    #expect(FoldPose.closed.hingeDegrees == 0 && FoldPose.open.hingeDegrees == 180)
    #expect(FoldPose(hingeDegrees: 0) == .closed)
    #expect(FoldPose(hingeDegrees: 95) == .partiallyOpen)
    #expect(FoldPose(hingeDegrees: 180) == .open)
    for p in FoldPose.allCases { #expect(FoldPose(hingeDegrees: p.hingeDegrees) == p) }
}

@Test func duoHelperCacheKeyFollowsTheSource() {
    #expect(DuoHelper.stableHash(DuoHelper.source) == DuoHelper.stableHash(DuoHelper.source))
    #expect(DuoHelper.stableHash("a") != DuoHelper.stableHash("b"))
    #expect(DuoHelper.source.contains("0xFF61, 0x5B"))
}

@Test func duoOrientationsUseDeviceHubNames() {
    #expect(DeviceOrientation.allCases.map(DuoHelper.orientationValue) == ["portrait", "landscape-left", "landscape-right", "pud"])
}
