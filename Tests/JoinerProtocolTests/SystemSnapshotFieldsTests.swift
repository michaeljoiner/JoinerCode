import Testing
import Foundation
@testable import JoinerProtocol

@Suite struct SystemSnapshotFieldsTests {
    private func snapshot(booted: Date?, total: UInt64?) -> SystemSnapshot {
        SystemSnapshot(memoryTotalBytes: 24, memoryUsedBytes: 12, memoryPressure: .normal, swapUsedBytes: 0, cpuUsage: 0.2,
                       loadAverage1m: 1, thermal: .nominal, diskFreeBytes: 400, devices: [], maxDevices: 2, heavyJobs: [],
                       verdict: AdmissionVerdict(level: .go), bootedAt: booted, diskTotalBytes: total)
    }

    @Test func uptimeAndDiskTotalRoundTrip() throws {
        let booted = Date(timeIntervalSince1970: 1_700_000_000)
        let data = try JoinerWire.encoder.encode(snapshot(booted: booted, total: 1000))
        let back = try JoinerWire.decoder.decode(SystemSnapshot.self, from: data)
        #expect(back.bootedAt == booted && back.diskTotalBytes == 1000)
    }

    @Test func snapshotsFromOlderDaemonsStillDecode() throws {
        let data = try JoinerWire.encoder.encode(snapshot(booted: nil, total: nil))
        var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object["bootedAt"] = nil; object["diskTotalBytes"] = nil
        let old = try JSONSerialization.data(withJSONObject: object)
        let back = try JoinerWire.decoder.decode(SystemSnapshot.self, from: old)
        #expect(back.bootedAt == nil && back.diskTotalBytes == nil && back.diskFreeBytes == 400)
    }

    @Test func simslimFieldsRoundTripAndOldShapesDecode() throws {
        var snap = snapshot(booted: nil, total: nil)
        snap.simslimInstalled = true; snap.devicesMemoryBytes = 800; snap.deviceMemoryBudgetBytes = 9000
        snap.devices = [DeviceLease(id: "U", platform: .ios, name: "iPhone", simMode: "slim", keptCategories: ["store"],
                                    memoryBytes: 800, memoryMeasuredAt: Date(timeIntervalSince1970: 1_700_000_000))]
        let data = try JoinerWire.encoder.encode(snap)
        let back = try JoinerWire.decoder.decode(SystemSnapshot.self, from: data)
        #expect(back.simslimInstalled == true && back.devicesMemoryBytes == 800 && back.deviceMemoryBudgetBytes == 9000)
        #expect(back.devices.first?.simMode == "slim" && back.devices.first?.keptCategories == ["store"] && back.devices.first?.memoryBytes == 800)

        // What an older daemon sends (and an older devices.json holds): no simslim fields at all.
        let oldLease = #"{"id":"U","platform":"ios","name":"iPhone","since":"2026-11-14T00:00:00Z"}"#
        let lease = try JoinerWire.decoder.decode(DeviceLease.self, from: Data(oldLease.utf8))
        #expect(lease.simMode == nil && lease.memoryBytes == nil && lease.keptCategories == nil)
        var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        for k in ["simslimInstalled", "devicesMemoryBytes", "deviceMemoryBudgetBytes"] { object[k] = nil }
        let old = try JoinerWire.decoder.decode(SystemSnapshot.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(old.simslimInstalled == nil && old.devices.count == 1)

        // What an older client decodes from the new shape: the fields it knows, the rest ignored.
        struct OldLease: Decodable { var id: String; var platform: DevicePlatform; var name: String; var since: Date }
        let devices = try #require(object["devices"] as? [[String: Any]])
        let first = try JoinerWire.decoder.decode(OldLease.self, from: JSONSerialization.data(withJSONObject: devices[0]))
        #expect(first.id == "U" && first.name == "iPhone")
    }

    @Test func buildPoolFieldsRoundTripAndOldShapesDecode() throws {
        var snap = snapshot(booted: nil, total: nil)
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        snap.heavyJobs = [HeavyJob(id: "q", kind: .swiftBuild, command: "swift build --target A", sessionID: "s", phase: .queued,
                                   startedAt: start, weight: .light, reservedBytes: 2_000, typicalSeconds: 40,
                                   estimatedStartAt: start.addingTimeInterval(120), estimateUnknownJobs: 1,
                                   waitReason: "Waiting for memory", rodeAlong: nil)]
        snap.recentHeavyJobs = [FinishedHeavyJob(id: "f", kind: .xcodebuild, command: "xcodebuild build", startedAt: start,
                                                 endedAt: start.addingTimeInterval(90), waitedSeconds: 30, weight: .standard)]
        let data = try JoinerWire.encoder.encode(snap)
        let back = try JoinerWire.decoder.decode(SystemSnapshot.self, from: data)
        #expect(back.heavyJobs == snap.heavyJobs && back.recentHeavyJobs == snap.recentHeavyJobs)
        #expect(back.recentHeavyJobs?.first?.seconds == 90)

        // An older daemon: no pool fields on jobs, no recent list.
        let oldJob = #"{"id":"j","kind":"gradle","command":"gradle","phase":"running","startedAt":"2026-11-14T00:00:00Z"}"#
        let job = try JoinerWire.decoder.decode(HeavyJob.self, from: Data(oldJob.utf8))
        #expect(job.weight == nil && job.reservedBytes == nil && job.waitReason == nil && job.estimatedStartAt == nil)
        var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object["recentHeavyJobs"] = nil
        let old = try JoinerWire.decoder.decode(SystemSnapshot.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(old.recentHeavyJobs == nil && old.heavyJobs.count == 1)
    }

    @Test func policiesFromBeforeThePoolDecodeAndMigrate() throws {
        let old = #"{"maxBootedDevices":2,"maxConcurrentHeavyJobs":1,"holdAtMemoryUsedFraction":0.85,"minFreeDiskBytes":1}"#
        let p = try JoinerWire.decoder.decode(AdmissionPolicy.self, from: Data(old.utf8))
        #expect(p.heavyJobMode == nil && p.heavyJobLimit == 1)
        let m = p.migratedToSharedPool()
        #expect(m.heavyJobMode == .shared && m.heavyJobLimit == 2)
        let back = try JoinerWire.decoder.decode(AdmissionPolicy.self, from: JoinerWire.encoder.encode(m))
        #expect(back == m)
    }
}
