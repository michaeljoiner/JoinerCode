import Testing
import Foundation
import CoreGraphics
import JoinerProtocol
@testable import JoinerMacUI

// Device-free checks for the simulator screens in the Devices panel (SimScreenLogic.swift).

private func close(_ a: CGPoint, _ b: CGPoint, _ eps: CGFloat = 1e-9) -> Bool { abs(a.x - b.x) < eps && abs(a.y - b.y) < eps }

/// Lets queued main-actor work (stream terminations, cancellation handlers) run.
@MainActor
private func eventually(_ condition: @MainActor () -> Bool) async {
    for _ in 0..<400 {
        if condition() { return }
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(2))
    }
}

// The iPhone Duo on this Mac: outer "LCD" 1398 x 2034 and inner "LCD-1" 2007 x 2853, both @3x;
// the inner panel reports UI orientation 3 and draws its home screen turned a quarter.
private var duoCapabilities: [String: Any] { ["capabilities": [
    "displays": [
        ["displayName": "LCD", "displayType": "integrated", "screenID": 1, "scale": 3, "width": 1398, "height": 2034],
        ["displayName": "LCD-1", "displayType": "integrated", "screenID": 3, "scale": 3, "width": 2007, "height": 2853],
        ["displayName": "TVOut", "displayType": "tvOut", "screenID": 2, "scale": 1, "width": 720, "height": 480],
    ],
]] }

@Suite struct SimGeometryTests {
    @Test func orientationTurnsMatchTheOldLayerAngles() {
        // The old SurfaceHostView turned landscapeLeft +pi/2, landscapeRight -pi/2, upside down pi.
        #expect(SimGeometry.angle(turns: SimGeometry.quarterTurns(.portrait)) == 0)
        #expect(SimGeometry.angle(turns: SimGeometry.quarterTurns(.landscapeLeft)) == .pi / 2)
        #expect(SimGeometry.angle(turns: SimGeometry.quarterTurns(.landscapeRight)) == -.pi / 2)
        #expect(SimGeometry.angle(turns: SimGeometry.quarterTurns(.portraitUpsideDown)) == .pi)
    }

    @Test func simulatorOrientationWinsOverTheLease() {
        let inner = SimScreenInfo(screenID: 3, name: "LCD-1", pixelSize: CGSize(width: 2007, height: 2853), scale: 3, uiOrientation: 3)
        #expect(SimGeometry.quarterTurns(screen: inner, fallback: .portrait) == 1)
        let unknown = SimScreenInfo(screenID: 1, name: "LCD", pixelSize: CGSize(width: 1179, height: 2556), uiOrientation: 0)
        #expect(SimGeometry.quarterTurns(screen: unknown, fallback: .landscapeLeft) == 3)
        #expect(SimGeometry.quarterTurns(screen: nil, fallback: nil) == 0)
        #expect(SimGeometry.quarterTurns(uiOrientation: 4) == 3)
        #expect(SimGeometry.quarterTurns(uiOrientation: 2) == 2)
    }

    @Test func uprightAndSurfaceMappingAreInverses() {
        let samples = [CGPoint(x: 0, y: 0), CGPoint(x: 1, y: 0), CGPoint(x: 0.25, y: 0.75), CGPoint(x: 0.5, y: 0.5), CGPoint(x: 1, y: 1)]
        for turns in -1...5 {
            for p in samples {
                let s = SimGeometry.surfaceUnit(fromUpright: p, turns: turns)
                #expect(close(SimGeometry.uprightUnit(fromSurface: s, turns: turns), p))
            }
        }
    }

    @Test func aQuarterTurnMovesCornersClockwise() {
        // Turned a quarter clockwise, the surface's top-left shows at the upright top-right and its
        // bottom-left at the upright top-left.
        #expect(close(SimGeometry.uprightUnit(fromSurface: CGPoint(x: 0, y: 0), turns: 1), CGPoint(x: 1, y: 0)))
        #expect(close(SimGeometry.uprightUnit(fromSurface: CGPoint(x: 0, y: 1), turns: 1), CGPoint(x: 0, y: 0)))
        #expect(close(SimGeometry.uprightUnit(fromSurface: CGPoint(x: 0, y: 0), turns: 3), CGPoint(x: 0, y: 1)))
        #expect(close(SimGeometry.uprightUnit(fromSurface: CGPoint(x: 0.2, y: 0.1), turns: 2), CGPoint(x: 0.8, y: 0.9)))
    }

    @Test func duoInnerPanelOpenMapsToItsLandscapePicture() {
        let surface = CGSize(width: 2007, height: 2853)
        let turns = SimGeometry.quarterTurns(uiOrientation: 3) ?? -1
        let upright = SimGeometry.uprightSize(surface, turns: turns)
        #expect(upright == CGSize(width: 2853, height: 2007))
        #expect(SimGeometry.points(upright, scale: 3) == CGSize(width: 951, height: 669))
        // A frame box of the same shape: the top-right corner of the picture is the surface's top-left.
        let box = CGSize(width: 340, height: (340 / (2853.0 / 2007.0)).rounded())
        let u = SimGeometry.unitPoint(CGPoint(x: box.width, y: 0), inBox: box, content: upright)
        #expect(u != nil)
        if let u {
            let s = SimGeometry.surfaceUnit(fromUpright: u, turns: turns)
            #expect(s.x < 0.01 && s.y < 0.01)
        }
        let center = SimGeometry.unitPoint(CGPoint(x: box.width / 2, y: box.height / 2), inBox: box, content: upright)
        #expect(center.map { close(SimGeometry.surfaceUnit(fromUpright: $0, turns: turns), CGPoint(x: 0.5, y: 0.5), 1e-3) } == true)
    }

    @Test func duoOuterPanelClosedIsPortraitPoints() {
        let surface = CGSize(width: 1398, height: 2034)
        let upright = SimGeometry.uprightSize(surface, turns: 0)
        #expect(SimGeometry.points(upright, scale: 3) == CGSize(width: 466, height: 678))
        let box = CGSize(width: 174, height: (174 / (1398.0 / 2034.0)).rounded())
        let p = SimGeometry.unitPoint(CGPoint(x: 87, y: box.height / 4), inBox: box, content: upright)
        #expect(p.map { abs($0.x - 0.5) < 1e-3 && abs($0.y - 0.25) < 0.01 } == true)
        for turns in 1...3 {
            // Rotated outer panel: the upright center is always the surface center.
            let c = SimGeometry.surfaceUnit(fromUpright: CGPoint(x: 0.5, y: 0.5), turns: turns)
            #expect(close(c, CGPoint(x: 0.5, y: 0.5)))
        }
    }

    @Test func theWholePictureShowsAndBarsAreLeftOut() {
        // A 2:1 box over a square picture: bars on the left and right quarters.
        let box = CGSize(width: 200, height: 100), content = CGSize(width: 10, height: 10)
        #expect(SimGeometry.unitPoint(CGPoint(x: 100, y: 50), inBox: box, content: content).map { close($0, CGPoint(x: 0.5, y: 0.5)) } == true)
        #expect(SimGeometry.unitPoint(CGPoint(x: 100, y: 0), inBox: box, content: content).map { close($0, CGPoint(x: 0.5, y: 0)) } == true)
        #expect(SimGeometry.unitPoint(CGPoint(x: 30, y: 50), inBox: box, content: content) == nil)
        #expect(SimGeometry.unitPoint(CGPoint(x: 201, y: 50), inBox: box, content: content) == nil)
        // The last point beside the picture is its edge, so swipes from the edge work.
        #expect(SimGeometry.unitPoint(CGPoint(x: 49.5, y: 50), inBox: box, content: content).map { close($0, CGPoint(x: 0, y: 0.5)) } == true)
        // Off to the right and above: pulled to the corner.
        #expect(SimGeometry.clampedUnitPoint(CGPoint(x: 260, y: -40), inBox: box, content: content).map { close($0, CGPoint(x: 1, y: 0)) } == true)
        #expect(SimGeometry.clampedUnitPoint(CGPoint(x: -5, y: -400), inBox: box, content: content).map { close($0, CGPoint(x: 0, y: 0)) } == true)
    }
}

@Suite struct SimScaleTests {
    @Test func scaleComesFromTheDeviceTypePerScreen() {
        #expect(SimScale.scale(capabilities: duoCapabilities, screenID: 3) == 3)
        #expect(SimScale.scale(capabilities: duoCapabilities, screenID: 1) == 3)
        #expect(SimScale.scale(capabilities: duoCapabilities, screenID: 2) == 1)
        let panels = SimScale.panels(capabilities: duoCapabilities)
        #expect(panels.filter(\.integrated).map(\.screenID) == [1, 3])
        #expect(panels.first { $0.screenID == 3 }?.pixelSize == CGSize(width: 2007, height: 2853))
    }

    @Test func twoXPhonesAreTwoX() {
        // iPhone 11: 828 x 1792 at 2x. The old name guess called it 3x.
        let iPhone11: [String: Any] = ["main-screen-scale": 2, "displays": [["displayType": "integrated", "screenID": 1, "scale": 2]]]
        #expect(SimScale.scale(capabilities: iPhone11, screenID: nil) == 2)
        #expect(SimScale.scale(capabilities: iPhone11, screenID: 1) == 2)
        let mainOnly: [String: Any] = ["main-screen-scale": 2]
        #expect(SimScale.scale(capabilities: mainOnly, screenID: 7) == 2)
        #expect(SimScale.scale(capabilities: [:], screenID: 1) == nil)
    }

    @Test func pixelGuessIsOnlyALastResort() {
        #expect(SimScale.guess(pixels: CGSize(width: 828, height: 1792)) == 2)
        #expect(SimScale.guess(pixels: CGSize(width: 1179, height: 2556)) == 3)
        #expect(SimScale.guess(pixels: CGSize(width: 2064, height: 2752)) == 2)
    }

    @Test func touchTargetFollowsTheScreen() {
        #expect(IndigoHID.touchTarget(SimScreenInfo(screenID: 1, name: "LCD", pixelSize: .zero, screenType: 0)) == 0x4000_0001)
        #expect(IndigoHID.touchTarget(SimScreenInfo(screenID: 3, name: "LCD-1", pixelSize: .zero, screenType: 0)) == 0x4000_0003)
        #expect(IndigoHID.touchTarget(SimScreenInfo(screenID: nil, name: "", pixelSize: .zero)) == 0x32)
    }
}

@Suite struct SimPanelChoiceTests {
    let areas: [CGFloat] = [1398 * 2034, 2007 * 2853]   // outer, inner

    @Test func theUsersPickWins() {
        #expect(SimPanelChoice.choose(areas: areas, lit: [true, false], pose: .open, manual: 1, current: 0) == 1)
        #expect(SimPanelChoice.choose(areas: areas, lit: [false, true], pose: nil, manual: 0, current: 1) == 0)
    }

    @Test func theLitPanelIsShown() {
        #expect(SimPanelChoice.choose(areas: areas, lit: [false, true], pose: .closed, manual: nil, current: 0) == 1)
        #expect(SimPanelChoice.choose(areas: areas, lit: [true, false], pose: .open, manual: nil, current: 1) == 0)
    }

    @Test func bothLitFollowsThePose() {
        #expect(SimPanelChoice.choose(areas: areas, lit: [true, true], pose: .open, manual: nil, current: 0) == 1)
        #expect(SimPanelChoice.choose(areas: areas, lit: [true, true], pose: .partiallyOpen, manual: nil, current: 0) == 1)
        #expect(SimPanelChoice.choose(areas: areas, lit: [true, true], pose: .closed, manual: nil, current: 1) == 0)
        #expect(SimPanelChoice.choose(areas: areas, lit: [true, true], pose: nil, manual: nil, current: 1) == 1)
    }

    @Test func unknownStateKeepsTheCurrentPanel() {
        #expect(SimPanelChoice.choose(areas: areas, lit: [nil, nil], pose: nil, manual: nil, current: 1) == 1)
        #expect(SimPanelChoice.choose(areas: areas, lit: [nil, nil], pose: .closed, manual: nil, current: 1) == 0)
        #expect(SimPanelChoice.choose(areas: [100], lit: [false], pose: .open, manual: nil, current: 0) == 0)
    }

    @Test func switchOnlyWhenTheShownPanelWentDark() {
        #expect(SimPanelChoice.shouldSwitch(activeDark: true, otherDark: false))
        #expect(!SimPanelChoice.shouldSwitch(activeDark: false, otherDark: false))
        #expect(!SimPanelChoice.shouldSwitch(activeDark: true, otherDark: true))
        #expect(!SimPanelChoice.shouldSwitch(activeDark: nil, otherDark: false))
    }
}

@Suite struct CapturePacingTests {
    @Test func backsOffWhileTheScreenIsStill() {
        #expect(CapturePacing.interval(unchangedFrames: 0) == .milliseconds(500))
        #expect(CapturePacing.interval(unchangedFrames: 1) == .milliseconds(750))
        #expect(CapturePacing.interval(unchangedFrames: 50) == .seconds(3))
        var last: Duration = .zero
        for n in 0..<20 {
            let d = CapturePacing.interval(unchangedFrames: n)
            #expect(d >= last)
            last = d
        }
    }

    @Test func failuresBackOffToThirtySeconds() {
        #expect(CapturePacing.failureInterval(failures: 1) == .seconds(1))
        #expect(CapturePacing.failureInterval(failures: 2) == .seconds(2))
        #expect(CapturePacing.failureInterval(failures: 5) == .seconds(16))
        #expect(CapturePacing.failureInterval(failures: 6) == .seconds(30))
        #expect(CapturePacing.failureInterval(failures: 100) == .seconds(30))
    }

    @Test func parksAfterARunOfUnchangedFrames() {
        #expect(CapturePacing.next(unchanged: CapturePacing.parkAfter - 1, failures: 0) != .park)
        #expect(CapturePacing.next(unchanged: CapturePacing.parkAfter, failures: 0) == .park)
        #expect(CapturePacing.next(unchanged: 0, failures: 3) == .wait(.seconds(4)))
        #expect(CapturePacing.next(unchanged: 40, failures: 1) == .wait(.seconds(1)))
    }
}

/// A producer whose values the test sends by hand.
@MainActor
private final class Producer {
    var starts = 0
    var stops: [String] = []
    var emit: [String: (Int) -> Void] = [:]
    var running: [String: Task<Void, Never>] = [:]

    func makeFanOut() -> FanOut<String, Int> {
        FanOut(start: { [unowned self] key, emit in
            self.starts += 1
            self.emit[key] = emit
            let t = Task { while !Task.isCancelled { try? await Task.sleep(for: .seconds(60)) } }
            self.running[key] = t
            return t
        }, stopped: { [unowned self] key in self.stops.append(key) })
    }
}

@MainActor
private final class Collected { var values: [Int] = [] }

@Suite @MainActor struct FanOutTests {
    @Test func oneProducerServesEveryViewerUntilTheLastLeaves() async {
        let p = Producer()
        let fan = p.makeFanOut()
        let a = Collected(), b = Collected()
        let sa = fan.subscribe("sim"), sb = fan.subscribe("sim")
        #expect(p.starts == 1)
        #expect(fan.subscriberCount("sim") == 2)
        let ta = Task { for await v in sa { a.values.append(v) } }
        let tb = Task { for await v in sb { b.values.append(v) } }
        p.emit["sim"]?(1)
        await eventually { a.values == [1] && b.values == [1] }
        #expect(a.values == [1] && b.values == [1])

        // The first viewer goes away: the other keeps its pictures and the producer keeps running.
        ta.cancel()
        await eventually { fan.subscriberCount("sim") == 1 }
        #expect(fan.isRunning("sim"))
        #expect(p.running["sim"]?.isCancelled == false)
        #expect(p.stops.isEmpty)
        p.emit["sim"]?(2)
        await eventually { b.values == [1, 2] }
        #expect(b.values == [1, 2])

        // The last viewer goes: the producer is cancelled and dropped.
        tb.cancel()
        await eventually { !fan.isRunning("sim") }
        #expect(!fan.isRunning("sim"))
        #expect(p.running["sim"]?.isCancelled == true)
        #expect(p.stops == ["sim"])
        #expect(fan.latest("sim") == nil)

        // A new viewer starts a new producer.
        let sc = fan.subscribe("sim")
        #expect(p.starts == 2)
        let tc = Task { for await _ in sc {} }
        tc.cancel()
        await eventually { !fan.isRunning("sim") }
    }

    @Test func aLateViewerGetsTheLatestPictureAndWakesTheProducer() async {
        let p = Producer()
        let fan = p.makeFanOut()
        var joined: [String] = []
        fan.joined = { joined.append($0) }
        let sa = fan.subscribe("sim")
        p.emit["sim"]?(7)
        let late = Collected()
        let sb = fan.subscribe("sim")
        #expect(joined == ["sim"])
        let tb = Task { for await v in sb { late.values.append(v) } }
        await eventually { late.values == [7] }
        #expect(late.values == [7])
        tb.cancel()
        let ta = Task { for await _ in sa {} }
        ta.cancel()
        await eventually { !fan.isRunning("sim") }
    }

    @Test func finishEndsEveryViewersStream() async {
        let p = Producer()
        let fan = p.makeFanOut()
        let s1 = fan.subscribe("sim"), s2 = fan.subscribe("sim")
        let t1 = Task { for await _ in s1 {}; return true }
        let t2 = Task { for await _ in s2 {}; return true }
        fan.finish("sim")
        #expect(await t1.value)
        #expect(await t2.value)
        #expect(p.stops == ["sim"])
        #expect(!fan.isRunning("sim"))
    }

    @Test func keysAreIndependent() async {
        let p = Producer()
        let fan = p.makeFanOut()
        let s1 = fan.subscribe("a"), s2 = fan.subscribe("b")
        #expect(p.starts == 2)
        let t1 = Task { for await _ in s1 {} }
        t1.cancel()
        await eventually { !fan.isRunning("a") }
        #expect(fan.isRunning("b"))
        let t2 = Task { for await _ in s2 {} }
        t2.cancel()
        await eventually { !fan.isRunning("b") }
    }
}

/// Opens connections when the test lets it.
@MainActor
private final class Gate {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false
    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() {
        isOpen = true
        for w in waiters { w.resume() }
        waiters = []
    }
}

@MainActor
private final class FakeConnection {}

@MainActor
private final class ConnectionLog {
    var opened = 0
    var closed: [ObjectIdentifier] = []
}

@Suite @MainActor struct SharedConnectionTests {
    private func hub(_ gate: Gate, _ log: ConnectionLog, fail: Bool = false) -> SharedConnections<FakeConnection> {
        SharedConnections(connect: { _ in
            await gate.wait()
            if fail { return nil }
            log.opened += 1
            return FakeConnection()
        }, close: { log.closed.append(ObjectIdentifier($0)) })
    }

    @Test func aCancelledAttachNeverClosesAConnectionAnotherHolderWaitsFor() async {
        let gate = Gate(), log = ConnectionLog()
        let hub = hub(gate, log)
        let first = UUID(), second = UUID()
        let a = Task { await hub.attach("sim", holder: first) }
        await eventually { hub.holderCount("sim") == 1 }
        let b = Task { await hub.attach("sim", holder: second) }
        await eventually { hub.holderCount("sim") == 2 }
        a.cancel()
        await eventually { hub.holderCount("sim") == 1 }
        #expect(hub.holderCount("sim") == 1)
        gate.open()
        let ra = await a.value, rb = await b.value
        #expect(ra == nil)
        #expect(rb != nil)
        #expect(log.opened == 1)
        #expect(log.closed.isEmpty)
        #expect(hub.connection("sim") === rb)

        // The last holder leaves: closed once.
        hub.detach("sim", holder: second)
        #expect(log.closed.count == 1)
        #expect(hub.connection("sim") == nil)
    }

    @Test func holdersShareOneConnectionAndTheLastClosesIt() async {
        let gate = Gate(), log = ConnectionLog()
        gate.open()
        let hub = hub(gate, log)
        let h1 = UUID(), h2 = UUID()
        let c1 = await hub.attach("sim", holder: h1)
        let c2 = await hub.attach("sim", holder: h2)
        #expect(c1 != nil && c1 === c2)
        #expect(log.opened == 1)
        hub.detach("sim", holder: h1)
        #expect(log.closed.isEmpty)
        hub.detach("sim", holder: h1)   // twice is harmless
        #expect(log.closed.isEmpty)
        hub.detach("sim", holder: h2)
        #expect(log.closed.count == 1)
    }

    @Test func everyoneLeavingWhileItOpensClosesTheLateConnection() async {
        let gate = Gate(), log = ConnectionLog()
        let hub = hub(gate, log)
        let only = UUID()
        let a = Task { await hub.attach("sim", holder: only) }
        await eventually { hub.holderCount("sim") == 1 }
        a.cancel()
        await eventually { hub.holderCount("sim") == 0 }
        gate.open()
        #expect(await a.value == nil)
        await eventually { log.closed.count == 1 }
        #expect(log.opened == 1)
        #expect(log.closed.count == 1)
        #expect(hub.connection("sim") == nil)
    }

    @Test func aFailedConnectionIsRememberedUntilForgotten() async {
        let gate = Gate(), log = ConnectionLog()
        gate.open()
        let hub = hub(gate, log, fail: true)
        #expect(await hub.attach("sim", holder: UUID()) == nil)
        #expect(hub.unsupported.contains("sim"))
        #expect(await hub.attach("sim", holder: UUID()) == nil)
        hub.forget("sim")
        #expect(!hub.unsupported.contains("sim"))
    }

    @Test func forgetClosesALiveConnection() async {
        let gate = Gate(), log = ConnectionLog()
        gate.open()
        let hub = hub(gate, log)
        _ = await hub.attach("sim", holder: UUID())
        hub.forget("sim")
        #expect(log.closed.count == 1)
        #expect(hub.connection("sim") == nil)
    }
}

@Suite struct SimInputLogicTests {
    @Test func macKeyCodesMapToHIDUsages() {
        #expect(SimKeys.usage(keyCode: 0x00) == 0x04)   // A
        #expect(SimKeys.usage(keyCode: 0x06) == 0x1D)   // Z
        #expect(SimKeys.usage(keyCode: 0x1D) == 0x27)   // 0
        #expect(SimKeys.usage(keyCode: 0x24) == 0x28)   // Return
        #expect(SimKeys.usage(keyCode: 0x33) == 0x2A)   // Delete
        #expect(SimKeys.usage(keyCode: 0x7E) == 0x52)   // Up arrow
        #expect(SimKeys.usage(keyCode: 0x38) == 0xE1)   // Shift
        #expect(SimKeys.usage(keyCode: 0x3F) == nil)    // fn
        // Every usage is a distinct key.
        #expect(Set(SimKeys.usages.values).count == SimKeys.usages.count)
    }

    @Test func modifierKeysReadTheirFlag() {
        let shift: UInt = 1 << 17, command: UInt = 1 << 20
        #expect(SimKeys.modifierDown(keyCode: 0x38, flags: shift) == true)
        #expect(SimKeys.modifierDown(keyCode: 0x38, flags: command) == false)
        #expect(SimKeys.modifierDown(keyCode: 0x37, flags: command | shift) == true)
        #expect(SimKeys.modifierDown(keyCode: 0x00, flags: shift) == nil)
    }

    @Test func aSmallScrollIsNeverATap() {
        var swipe = ScrollSwipe()
        #expect(swipe.step(at: CGPoint(x: 50, y: 50), dx: 0, dy: 2).isEmpty)
        #expect(swipe.end() == nil)
    }

    @Test func aScrollBecomesOneSwipeFromWhereItStarted() {
        var swipe = ScrollSwipe()
        #expect(swipe.step(at: CGPoint(x: 50, y: 50), dx: 0, dy: 4).isEmpty)
        let touches = swipe.step(at: CGPoint(x: 55, y: 55), dx: 0, dy: 4)
        #expect(touches.count == 2)
        #expect(touches.first?.0 == .began && touches.first?.1 == CGPoint(x: 50, y: 50))
        #expect(touches.last?.0 == .moved && touches.last?.1 == CGPoint(x: 50, y: 58))
        let more = swipe.step(at: CGPoint(x: 99, y: 99), dx: -3, dy: 10)
        #expect(more.count == 1 && more[0].0 == .moved && more[0].1 == CGPoint(x: 47, y: 68))
        #expect(swipe.end() == CGPoint(x: 47, y: 68))
        #expect(swipe.end() == nil)
    }

    @MainActor @Test func toolFallbackTapsOnlyWhenTheClickDidNotMove() {
        var taps: [CGPoint] = []
        var homes = 0
        let route = ToolTapInput(tap: { taps.append($0) }, home: { homes += 1 })
        func at(_ x: CGFloat, _ y: CGFloat) -> SimTouchPoint {
            SimTouchPoint(surfaceUnit: .zero, target: 0x32, points: CGPoint(x: x, y: y))
        }
        route.touch(.began, at: at(10, 20))
        route.touch(.moved, at: at(12, 21))
        route.touch(.ended, at: at(12, 21))
        #expect(taps == [CGPoint(x: 10, y: 20)])
        route.touch(.began, at: at(10, 20))
        route.touch(.moved, at: at(10, 80))
        route.touch(.ended, at: at(10, 80))
        #expect(taps.count == 1)
        #expect(route.press(.home))
        #expect(!route.press(.lock))
        #expect(homes == 1)
        #expect(!route.isDirect)
    }
}
