import Testing
import Foundation
import JoinerProtocol
@testable import JoinerSystem

private let gib: UInt64 = 1 << 30
private let mib: UInt64 = 1 << 20

@Suite struct DeviceMemoryBudgetTests {
    let b = DeviceMemoryBudget.standard
    let mac: UInt64 = 24 * gib

    @Test func budgetShrinksWithPressure() {
        #expect(b.budget(physical: mac, pressure: .normal) == UInt64(Double(mac) * 0.35))   // 8.4 GiB
        #expect(b.budget(physical: mac, pressure: .warning) == UInt64(Double(mac) * 0.25))  // 6 GiB
        #expect(b.budget(physical: mac, pressure: .critical) == 0)
    }

    @Test func theFirstTwoAlwaysFitAsBefore() {
        #expect(b.admits(booted: [], newBytes: 4 * gib, floor: 2, physical: mac, pressure: .critical))
        #expect(b.admits(booted: [4 * gib], newBytes: 4 * gib, floor: 2, physical: mac, pressure: .critical))
        #expect(!b.admits(booted: [], newBytes: gib, floor: 0, physical: mac, pressure: .normal))   // 0: no devices
    }

    @Test func moreFitByMeasuredMemoryUpToTheHardCap() {
        // Measured on this Mac: slim 0.8 GB, stock 2.6 GB settled.
        let slim = 760 * mib, stock = 2480 * mib
        // Five slim simulators fit at normal pressure; a sixth never does.
        #expect(b.admits(booted: [slim, slim, slim, slim], newBytes: slim, floor: 2, physical: mac, pressure: .normal))
        #expect(!b.admits(booted: [slim, slim, slim, slim, slim], newBytes: slim, floor: 2, physical: mac, pressure: .normal))
        // Two stock plus one slim fit (2 x 2.4 + 0.74 + 1 margin = 6.6 of 8.4 GiB); a fourth stock does not.
        #expect(b.admits(booted: [stock, stock], newBytes: slim, floor: 2, physical: mac, pressure: .normal))
        #expect(!b.admits(booted: [stock, stock, slim], newBytes: 3 * gib, floor: 2, physical: mac, pressure: .normal))
        // At warning the same third one no longer fits next to two stock ones.
        #expect(!b.admits(booted: [stock, stock], newBytes: 3 * gib, floor: 2, physical: mac, pressure: .warning))
        // Critical: nothing past the floor.
        #expect(!b.admits(booted: [slim, slim], newBytes: slim, floor: 2, physical: mac, pressure: .critical))
        // A higher policy floor is kept even past the hard cap.
        #expect(b.admits(booted: Array(repeating: stock, count: 5), newBytes: stock, floor: 6, physical: mac, pressure: .critical))
    }

    @Test func capacityCountsHowManySlimOnesStillFit() {
        let slim = 800 * mib
        #expect(b.capacity(booted: [], floor: 2, physical: mac, pressure: .normal) == 5)
        #expect(b.capacity(booted: [3 * gib, 3 * gib], floor: 2, physical: mac, pressure: .normal) == 3)
        #expect(b.capacity(booted: [slim], floor: 2, physical: mac, pressure: .critical) == 2)
        #expect(b.capacity(booted: [], floor: 2, physical: 16 * gib, pressure: .warning) == 3)
    }

    @Test func estimatesWhenUnmeasured() {
        #expect(b.estimate(.ios) == 3 * gib)
        #expect(b.estimate(.android) == 3584 * mib)
    }
}

@Suite struct MemoryAwareAdmissionTests {
    func make(pressure: MemoryPressure = .normal) -> (AdmissionController, FakeMonitor, FakeInspector) {
        var snap = FakeMonitor.calm()
        snap.memoryPressure = pressure
        let m = FakeMonitor(snap), i = FakeInspector()
        return (AdmissionController(monitor: m, inspector: i, recheckInterval: .milliseconds(30), deviceCacheSeconds: 0), m, i)
    }

    @Test func withoutABudgetTheCapStaysAtTwo() async {
        let (c, _, i) = make()
        i.devices = [DeviceLease(id: "E1", platform: .ios, name: "e1"), DeviceLease(id: "E2", platform: .ios, name: "e2")]
        #expect(await c.acquireDevice(platform: .ios, id: "N", name: "N", sessionID: "s", timeout: .zero) == nil)
        let snap = await c.currentSnapshot()
        #expect(snap.maxDevices == 2 && snap.simslimInstalled == nil && snap.devicesMemoryBytes == nil)
    }

    @Test func measuredSlimSimulatorsLetAThirdAndFourthIn() async {
        let (c, _, i) = make()
        await c.setDeviceMemoryBudget(.standard, simslimInstalled: true)
        await c.setFootprintProvider { ids in
            Dictionary(uniqueKeysWithValues: ids.map { ($0, DeviceFootprint(bytes: 800 * mib, mode: "slim", kept: ["store"])) })
        }
        i.devices = [DeviceLease(id: "E1", platform: .ios, name: "e1"), DeviceLease(id: "E2", platform: .ios, name: "e2")]
        // A new simulator counts as stock (3 GiB) until something says it boots slim; 2 x 0.8 + 3 + 1 fits.
        #expect(await c.acquireDevice(platform: .ios, id: "N3", name: "n3", sessionID: "s", timeout: .zero) != nil)
        i.devices.append(DeviceLease(id: "N3", platform: .ios, name: "n3"))
        await c.expectDeviceFootprint(id: "N4", bytes: 800 * mib)
        #expect(await c.acquireDevice(platform: .ios, id: "N4", name: "n4", sessionID: "s", timeout: .zero) != nil)

        let snap = await c.currentSnapshot()
        #expect(snap.simslimInstalled == true)
        #expect(snap.maxDevices == 5)
        #expect(snap.deviceMemoryBudgetBytes == UInt64(Double(24 * gib) * 0.35))
        let e1 = snap.devices.first { $0.id == "E1" }
        #expect(e1?.simMode == "slim" && e1?.keptCategories == ["store"] && e1?.memoryBytes == 800 * mib)
    }

    @Test func stockSimulatorsAndPressureHoldTheThirdBack() async {
        let (c, m, i) = make()
        await c.setDeviceMemoryBudget(.standard, simslimInstalled: true)
        await c.setFootprintProvider { ids in
            Dictionary(uniqueKeysWithValues: ids.map { ($0, DeviceFootprint(bytes: 3200 * mib, mode: "stock")) })
        }
        i.devices = [DeviceLease(id: "E1", platform: .ios, name: "e1"), DeviceLease(id: "E2", platform: .ios, name: "e2")]
        // 2 x 3.1 + 3 (unmeasured: stock) + 1 > 8.4 GiB.
        #expect(await c.acquireDevice(platform: .ios, id: "N", name: "n", sessionID: "s", timeout: .zero) == nil)
        // Expected slim: 6.25 + 0.8 + 1 fits.
        await c.expectDeviceFootprint(id: "N", bytes: 800 * mib)
        #expect(await c.acquireDevice(platform: .ios, id: "N", name: "n", sessionID: "s", timeout: .zero) != nil)
        await c.releaseDevice(id: "N")
        // At warning pressure the budget is 6 GiB: no third.
        var snap = m.snap
        snap.memoryPressure = .warning
        m.snap = snap
        #expect(await c.acquireDevice(platform: .ios, id: "N", name: "n", sessionID: "s", timeout: .zero) == nil)
    }

    @Test func anEmulatorCountsAtItsEstimate() async {
        let (c, _, i) = make()
        await c.setDeviceMemoryBudget(.standard, simslimInstalled: true)
        await c.setFootprintProvider { _ in [:] }
        i.devices = [DeviceLease(id: "emulator-5554", platform: .android, name: "Pixel"),
                     DeviceLease(id: "emulator-5556", platform: .android, name: "Pixel 2")]
        // 2 x 3.5 + 0.8 + 1 > 8.4 GiB.
        await c.expectDeviceFootprint(id: "N", bytes: 800 * mib)
        #expect(await c.acquireDevice(platform: .ios, id: "N", name: "n", sessionID: "s", timeout: .zero) == nil)
    }

    @Test func turningTheBudgetOffRestoresTwo() async {
        let (c, _, i) = make()
        await c.setDeviceMemoryBudget(.standard, simslimInstalled: true)
        await c.setDeviceMemoryBudget(nil, simslimInstalled: false)
        i.devices = [DeviceLease(id: "E1", platform: .ios, name: "e1"), DeviceLease(id: "E2", platform: .ios, name: "e2")]
        await c.expectDeviceFootprint(id: "N", bytes: 100 * mib)
        #expect(await c.acquireDevice(platform: .ios, id: "N", name: "n", sessionID: "s", timeout: .zero) == nil)
        #expect(await c.currentSnapshot().simslimInstalled == false)
    }
}
