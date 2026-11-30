import Testing
import Foundation
import JoinerProtocol
@testable import JoinerRemoteKit

@Suite struct PairedComputersTests {
    private func mac(_ n: UInt8, name: String = "Mac mini", device: String = "dev") -> PairedMac {
        let key = Data(repeating: n, count: 32)
        return PairedMac(id: PairingCode.computerID(publicKey: key), name: name, macPublicKey: key,
                         hosts: ["100.64.0.\(n)"], port: 7651, deviceID: "\(device)-\(n)", pushKey: Data(repeating: n &+ 1, count: 32))
    }

    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appending(path: "paired-computers-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func upsertAddsNewAtEndAndUpdatesExistingInPlace() {
        var list = PairedComputerList()
        #expect(list.upsert(mac(1), keyAccount: "k1") == nil)
        #expect(list.upsert(mac(2, name: "Studio PC"), keyAccount: "k2", platform: "windows") == nil)
        list.rename(mac(1).id, to: "Desk")
        list.setNotifications(mac(1).id, false)

        // Scanning the first computer's code again: same id, new device id and key account.
        let old = list.upsert(mac(1, device: "again"), keyAccount: "k3")
        #expect(old?.keyAccount == "k1")
        #expect(list.count == 2)
        #expect(list.ids == [mac(1).id, mac(2).id])
        let first = list[id: mac(1).id]
        #expect(first?.keyAccount == "k3")
        #expect(first?.mac.deviceID == "again-1")
        #expect(first?.name == "Desk")
        #expect(first?.notifications == false)
        #expect(list[id: mac(2).id]?.kind == .windows)
    }

    @Test func renameBlankOrSameGoesBackToOwnName() {
        var list = PairedComputerList()
        list.upsert(mac(1), keyAccount: "k")
        list.rename(mac(1).id, to: "  Office  ")
        #expect(list[id: mac(1).id]?.name == "Office")
        list.rename(mac(1).id, to: "   ")
        #expect(list[id: mac(1).id]?.displayName == nil)
        list.rename(mac(1).id, to: "Mac mini")
        #expect(list[id: mac(1).id]?.displayName == nil)
        #expect(list[id: mac(1).id]?.name == "Mac mini")
    }

    @Test func moveFollowsListOffsets() {
        var list = PairedComputerList()
        for n in 1...4 { list.upsert(mac(UInt8(n)), keyAccount: "k\(n)") }
        let ids = (1...4).map { mac(UInt8($0)).id }
        list.move(fromOffsets: [0], toOffset: 3)
        #expect(list.ids == [ids[1], ids[2], ids[0], ids[3]])
        list.move(fromOffsets: [3], toOffset: 0)
        #expect(list.ids == [ids[3], ids[1], ids[2], ids[0]])
        list.move(fromOffsets: [0, 1], toOffset: 4)
        #expect(list.ids == [ids[2], ids[0], ids[3], ids[1]])
        list.move(fromOffsets: [9], toOffset: 0)
        #expect(list.ids == [ids[2], ids[0], ids[3], ids[1]])
    }

    @Test func removeTakesOnlyThatComputer() {
        var list = PairedComputerList()
        list.upsert(mac(1), keyAccount: "k1")
        list.upsert(mac(2), keyAccount: "k2")
        #expect(list.remove(mac(1).id)?.keyAccount == "k1")
        #expect(list.ids == [mac(2).id])
        #expect(list.remove("nope") == nil)
    }

    @Test func pushCandidatesUseTheClearIDElseEveryKey() {
        var list = PairedComputerList()
        list.upsert(mac(1), keyAccount: "k1")
        list.upsert(mac(2), keyAccount: "k2")
        #expect(list.pushCandidates(computerID: mac(2).id).map(\.id) == [mac(2).id])
        #expect(list.pushCandidates(computerID: nil).map(\.id) == [mac(1).id, mac(2).id])
        #expect(list.pushCandidates(computerID: "unknown").count == 2)
        #expect(PairedComputerList.pushComputerID(["c": mac(2).id, "e": "x"]) == mac(2).id)
        #expect(PairedComputerList.pushComputerID(["e": "x"]) == nil)
        #expect(PairedComputerList.pushComputerID(["c": ""]) == nil)
    }

    @Test func platformDefaultsToMac() {
        #expect(ComputerPlatform(nil) == .mac)
        #expect(ComputerPlatform("Windows") == .windows)
        #expect(ComputerPlatform("beos") == .mac)
        #expect(PairedComputer(mac: mac(1), keyAccount: "k").kind == .mac)
    }

    @Test func platformComesFromThePairingRecordUnlessGiven() {
        var list = PairedComputerList()
        var pc = mac(3, name: "Studio PC")
        pc.platform = "windows"
        list.upsert(pc, keyAccount: "k")
        #expect(list[id: pc.id]?.kind == .windows)
        // A later record without a platform (an older code) keeps what was learned.
        list.upsert(mac(3, name: "Studio PC"), keyAccount: "k2")
        #expect(list[id: pc.id]?.kind == .windows)
        let changed = list.setPlatform(pc.id, "linux")
        let again = list.setPlatform(pc.id, "linux")
        #expect(changed && !again)
        #expect(list[id: pc.id]?.kind == .linux)
    }

    @Test func migratesTheSingleRecordKeepingItsKey() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let legacy = mac(5)
        try JSONEncoder().encode(legacy).write(to: dir.appending(path: PairedComputerStore.legacyFileName))

        let loaded = PairedComputerStore.load(in: dir)
        #expect(loaded.migrated)
        #expect(loaded.list.count == 1)
        let c = try #require(loaded.list.computers.first)
        #expect(c.id == legacy.id)
        #expect(c.mac == legacy)
        #expect(c.keyAccount == PairedComputerStore.legacyKeyAccount)
        #expect(c.notifications)

        try PairedComputerStore.save(loaded.list, in: dir)
        #expect(!FileManager.default.fileExists(atPath: dir.appending(path: PairedComputerStore.legacyFileName).path))
        let again = PairedComputerStore.load(in: dir)
        #expect(!again.migrated)
        #expect(again.list == loaded.list)
    }

    @Test func emptyDirectoryLoadsEmptyAndForgettingAllStaysEmpty() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let none = PairedComputerStore.load(in: dir)
        #expect(none.list.isEmpty && !none.migrated)

        try JSONEncoder().encode(mac(5)).write(to: dir.appending(path: PairedComputerStore.legacyFileName))
        var list = PairedComputerStore.load(in: dir).list
        list.remove(mac(5).id)
        try PairedComputerStore.save(list, in: dir)
        #expect(PairedComputerStore.load(in: dir).list.isEmpty)
    }

    @Test func savedListRoundTripsSettingsAndOrder() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        var list = PairedComputerList()
        list.upsert(mac(1), keyAccount: "k1")
        list.upsert(mac(2, name: "Studio PC"), keyAccount: PairedComputerStore.newKeyAccount(), platform: "windows")
        list.move(fromOffsets: [1], toOffset: 0)
        list.rename(mac(1).id, to: "Desk")
        list.setNotifications(mac(2).id, false)
        try PairedComputerStore.save(list, in: dir)
        #expect(PairedComputerStore.load(in: dir).list == list)
    }

    @Test func olderRecordsWithoutSettingsDecodeWithDefaults() throws {
        let json = try JSONEncoder().encode(["mac": mac(1)])
        var object = try #require(try JSONSerialization.jsonObject(with: json) as? [String: Any])
        object["keyAccount"] = "k"
        let c = try JSONDecoder().decode(PairedComputer.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(c.notifications)
        #expect(c.displayName == nil)
        #expect(c.platform == nil)
    }

    @Test func newKeyAccountsDiffer() {
        let a = PairedComputerStore.newKeyAccount(), b = PairedComputerStore.newKeyAccount()
        #expect(a != b)
        #expect(a != PairedComputerStore.legacyKeyAccount)
    }
}
