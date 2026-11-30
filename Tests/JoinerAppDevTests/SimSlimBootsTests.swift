import Foundation
import Testing
@testable import JoinerAppDev

@Suite struct SimBootTrackerTests {
    @Test func firstLookCountsEveryBootedSimulatorAndNoShutdowns() {
        var t = SimBootTracker()
        let c = t.observe(booted: ["A": "Mow-Duo", "B": "iPhone 18 Pro"], busy: false, slotSessions: [])
        #expect(c.ready.map(\.udid) == ["A", "B"] && c.shutDown.isEmpty)
        // Seen again: nothing new.
        #expect(t.observe(booted: ["A": "Mow-Duo", "B": "iPhone 18 Pro"], busy: false, slotSessions: []).isEmpty)
    }

    @Test func bootsDuringHeavyWorkWaitAndRememberWhoHeldTheSlot() {
        var t = SimBootTracker()
        _ = t.observe(booted: [:], busy: false, slotSessions: [])
        let c = t.observe(booted: ["A": "Mow-iPadPro13"], busy: true, slotSessions: ["mow-worker"])
        #expect(c.ready.isEmpty)
        let ready = t.idle()
        #expect(ready == [SimBootSighting(udid: "A", name: "Mow-iPadPro13", slotSessions: ["mow-worker"])])
        #expect(t.idle().isEmpty)
    }

    @Test func aShutdownIsReportedAndDropsAWaitingBoot() {
        var t = SimBootTracker()
        _ = t.observe(booted: ["A": "a"], busy: true, slotSessions: [])
        let c = t.observe(booted: [:], busy: true, slotSessions: [])
        #expect(c.shutDown == ["A"] && t.waiting.isEmpty)
        // Booted again later: a new boot, slimmed again if needed.
        #expect(t.observe(booted: ["A": "a"], busy: false, slotSessions: []).ready.map(\.udid) == ["A"])
    }

    @Test func retryKeepsOnlyBootedOnes() {
        var t = SimBootTracker()
        _ = t.observe(booted: ["A": "a"], busy: false, slotSessions: [])
        t.retry(SimBootSighting(udid: "A", name: "a"))
        t.retry(SimBootSighting(udid: "Z", name: "z"))
        #expect(t.idle().map(\.udid) == ["A"])
    }
}

@Suite struct SimDeviceOwnersTests {
    @Test func stemsSkipDeviceWords() {
        #expect(SimDeviceOwners.stem("Mow-iPadPro13") == "mow")
        #expect(SimDeviceOwners.stem("Relay Duo") == "relay")
        #expect(SimDeviceOwners.stem("Tennis-Sim") == "tennis")
        #expect(SimDeviceOwners.stem("iPhone 18 Pro Max") == nil)
        #expect(SimDeviceOwners.stem("iPad Pro 13") == nil)
    }

    @Test func exactFolderWinsThenPrefixOrSuffixThenAppProjects() {
        let roots = ["/w/Mow", "/w/Mow-cinematic", "/w/tennis", "/w/Relay", "/w/PocketTuner", "/w/TunerDroid"]
        let apps: (String) -> Bool = { $0.hasSuffix("PocketTuner") }
        #expect(SimDeviceOwners.match(deviceName: "Mow-Duo", roots: roots, isAppProject: apps) == "/w/Mow")
        #expect(SimDeviceOwners.match(deviceName: "Tennis-Sim", roots: roots, isAppProject: apps) == "/w/tennis")
        #expect(SimDeviceOwners.match(deviceName: "Relay Duo", roots: roots, isAppProject: apps) == "/w/Relay")
        #expect(SimDeviceOwners.match(deviceName: "Tuner-Duo", roots: roots, isAppProject: apps) == "/w/PocketTuner")
        #expect(SimDeviceOwners.match(deviceName: "iPhone Duo", roots: roots, isAppProject: apps) == nil)
        #expect(SimDeviceOwners.match(deviceName: "Ember iPad mini", roots: roots, isAppProject: apps) == nil)
        // Two equal candidates: the one agents work in.
        #expect(SimDeviceOwners.match(deviceName: "Tuner-Duo", roots: roots, preferred: ["/w/TunerDroid"], isAppProject: { _ in true })
                == "/w/TunerDroid")
    }

    @Test func appProjectsHaveAnXcodeProjectNearTheTop() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "owners-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: root) }
        try FileManager.default.createDirectory(atPath: root + "/ios/App.xcodeproj", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: root + "/plain/src", withIntermediateDirectories: true)
        #expect(SimDeviceOwners.isAppProject(root))
        #expect(!SimDeviceOwners.isAppProject(root + "/plain"))
        #expect(Set(SimDeviceOwners.siblings(of: [root + "/plain"])) == [root + "/ios", root + "/plain"])
    }
}

@Suite struct SimDeviceSetWatcherTests {
    @Test func aDevicePlistRewriteFiresOnceItSettles() async throws {
        let set = FileManager.default.temporaryDirectory.appending(path: "simset-\(UUID().uuidString)").path
        let udid = UUID().uuidString
        try FileManager.default.createDirectory(atPath: set + "/" + udid, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: set) }
        let (stream, cont) = AsyncStream<Void>.makeStream()
        let w = SimDeviceSetWatcher(root: set, settle: .milliseconds(100)) { cont.yield() }
        #expect(w.start())
        defer { w.stop() }
        #expect(w.watchedPaths.contains(set + "/" + udid))
        // CoreSimulator writes device.plist atomically (a rename inside the device folder) on boot.
        try Data("<plist/>".utf8).write(to: URL(fileURLWithPath: set + "/" + udid + "/device.plist"), options: .atomic)
        let fired = await withTaskGroup(of: Bool.self) { g in
            g.addTask { for await _ in stream { return true }; return false }
            g.addTask { try? await Task.sleep(for: .seconds(5)); return false }
            let first = await g.next() ?? false
            g.cancelAll()
            return first
        }
        #expect(fired)
    }
}

@Suite struct SimDiskPlanTests {
    @Test func decodesAndCountsOnlyTheSafeCategories() throws {
        let json = #"""
        {"udid":"U","totalBytes":6743113728,"cleanableBytes":5454008320,"categories":[
         {"id":"caches","name":"System & App Caches","canClean":true,"bytes":2967298048,"targets":775},
         {"id":"logs","name":"Logs & Diagnostics","canClean":true,"bytes":2476847104,"targets":3},
         {"id":"temporary","name":"Temporary Files","canClean":true,"bytes":9863168,"targets":690},
         {"id":"linguistic-data","name":"Downloaded Language Data","canClean":true,"bytes":5000,"targets":1},
         {"id":"required-siri-assets","name":"Required Siri Assets","canClean":false,"bytes":1289105408,"targets":9}],
         "storage":[{"id":"installed-apps","name":"Installed Apps","bytes":56639488}]}
        """#
        let plan = try JSONDecoder().decode(SimDiskPlan.self, from: Data(json.utf8))
        #expect(plan.safeBytes == 2_967_298_048 + 2_476_847_104 + 9_863_168)
        #expect(plan.totalBytes == 6_743_113_728)
    }
}
