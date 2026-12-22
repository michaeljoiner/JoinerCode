import Testing
import Foundation
import JoinerProtocol
@testable import JoinerGateway

/// Commands a phone could send, other than the ones that need a full model value.
private let commands: [Command] = [
    .removeProject(id: "p"), .listFolders(path: nil), .addProject(path: "x", create: true), .backgroundWork,
    .removeAccount(id: "a"), .stopSession(id: "s"), .removeSession(id: "s"), .renameSession(id: "s", title: "t"),
    .setSessionAutoTitle(id: "s", enabled: true),
    .resumeSession(id: "s"), .restartSession(id: "s", whenIdle: false), .setSessionModel(id: "s", model: nil, effort: nil),
    .createPairingOffer, .confirmPairing(requestID: "r", accept: true), .listDevices, .revokeDevice(id: "other"),
    .revokeDevice(id: nil), .setDeviceReadOnly(id: "me", readOnly: false), .remoteNetworkStatus,
    .setVisibility(visible: true), .sendInput(sessionID: "s", text: "x"),
    .answer(attentionID: "a", version: 1, optionID: "1", text: nil), .resize(sessionID: "s", cols: 80, rows: 24),
    .checkHarnessUpdates, .updateHarness(id: "h"), .harnessReleaseNotes(id: "h"), .setHarnessAutoUpdate(id: "h", enabled: true),
    .callTool(sessionID: nil, name: "x", argumentsJSON: "{}"), .toolResponse(requestID: "r", ok: true, contentJSON: "{}"),
    .removeTask(id: "t"), .resolveProposal(id: "p", approve: true), .listChanges(sessionID: "s"),
    .fileDiff(sessionID: "s", path: "a"), .sendReview(sessionID: "s", comments: [], note: nil),
    .sessionAction(sessionID: "s", action: .compact), .sessionAction(sessionID: "s", action: .clear),
    .sessionAction(sessionID: "s", action: .fork), .sessionAction(sessionID: "s", action: .handOff),
    .message(sessionID: "s", text: "hi"), .instructionStack(projectID: "p", harnessID: "h", accountID: nil),
    .lintInstructions(projectID: "p"), .applyLintFix(projectID: "p", fixID: "f"), .sideQuestion(sessionID: "s", text: "q"),
    .writeInstructionFile(projectID: "p", path: "CLAUDE.md", content: "x"), .instructionHistory(projectID: "p", path: "CLAUDE.md"),
    .readableTurns(sessionID: "s", after: nil), .subagentTurns(sessionID: "s", subagentID: "a", after: nil),
    .readableImage(sessionID: "s", subagentID: nil, imageID: "i"), .readFile(sessionID: "s", path: "a.md"),
    .listPages, .readPage(id: "p"), .removePage(id: "p"),
    .resolveLink(sessionID: "s", tap: LinkTap(address: "a.html")), .listLinks(sessionID: "s"),
    .listLinkedFolder(sessionID: "s", path: "/a"), .readLinked(sessionID: "s", request: LinkedRequest(address: "file:///a.html")),
    .uploadAttachment(name: "a.jpg", base64: "AA=="),
    .listTranscripts(projectID: "p", query: nil), .transcriptTurns(projectID: "p", transcriptID: "t", after: nil),
    .openTranscript(projectID: "p", transcriptID: "t", fork: false), .transcriptCheckpoints(projectID: "p", transcriptID: "t"),
    .rewindTranscript(projectID: "p", transcriptID: "t", checkpointID: "c", restoreFiles: true),
]

private func passes(_ v: AllowList.Verdict) -> Bool {
    if case .refuse = v { return false }
    return true
}

@Suite struct AuditAllowListTests {
    /// A watch-only phone sends nothing that changes state: everything it may still send is a read,
    /// apart from unpairing itself.
    @Test func readOnlyDeviceMayOnlyRead() {
        for c in commands {
            let v = AllowList.evaluate(c, readOnly: true, deviceID: "me")
            if passes(v) { #expect(AllowList.isRead(c), "read-only device may send \(AllowList.name(c))") }
        }
        #expect(AllowList.evaluate(.revokeDevice(id: "me"), readOnly: true, deviceID: "me") == .revokeSelf)
        #expect(AllowList.evaluate(.renameSession(id: "s", title: "t"), readOnly: true, deviceID: "me") == .refuse("this device is read-only"))
        #expect(AllowList.evaluate(.writeInstructionFile(projectID: "p", path: "CLAUDE.md", content: ""), readOnly: true, deviceID: "me")
                == .refuse("this device is read-only"))
    }

    /// The only file writes a phone may ask for are instruction files; the Mac's own controls stay on the Mac.
    @Test func phoneMayWriteOnlyInstructionFiles() {
        #expect(AllowList.evaluate(.writeInstructionFile(projectID: "p", path: "CLAUDE.md", content: ""), readOnly: false, deviceID: "me") == .forward)
        let macOnly: [Command] = [
            .createPairingOffer, .confirmPairing(requestID: "r", accept: true), .listDevices,
            .setDeviceReadOnly(id: "me", readOnly: false), .revokeDevice(id: "other"), .revokeDevice(id: nil),
            .callTool(sessionID: nil, name: "x", argumentsJSON: "{}"),
            .toolResponse(requestID: "r", ok: true, contentJSON: "{}"), .applyLintFix(projectID: "p", fixID: "f"),
            .rewindTranscript(projectID: "p", transcriptID: "t", checkpointID: "c", restoreFiles: true),
            .removeProject(id: "p"), .removeAccount(id: "a"), .updateHarness(id: "h"), .fileDiff(sessionID: "s", path: "a"),
            .sessionAction(sessionID: "s", action: .clear),
        ]
        for c in macOnly {
            #expect(!passes(AllowList.evaluate(c, readOnly: false, deviceID: "me")), "phone may send \(AllowList.name(c))")
        }
    }

    /// An attachment from the phone's attach button: forwarded (the daemon picks the name and folder),
    /// refused from a watch-only device, and never a read.
    @Test func attachmentUploadsAreForwardedUnlessReadOnly() {
        let upload = Command.uploadAttachment(name: "photo.jpg", base64: "AA==")
        #expect(AllowList.evaluate(upload, readOnly: false, deviceID: "me") == .forward)
        #expect(AllowList.evaluate(upload, readOnly: true, deviceID: "me") == .refuse("this device is read-only"))
        #expect(!AllowList.isRead(upload))
    }

    /// Terminal keys from a phone: forwarded like an answer or a message, refused from a watch-only
    /// device, and never a read (a repeated request id must not type the keys again).
    @Test func terminalKeysAreForwardedUnlessReadOnlyAndAreNeverARead() {
        let keys = Command.sendInput(sessionID: "s", text: "\u{1b}[A")
        #expect(AllowList.evaluate(keys, readOnly: false, deviceID: "me") == .forward)
        #expect(AllowList.evaluate(keys, readOnly: true, deviceID: "me") == .refuse("this device is read-only"))
        #expect(!AllowList.isRead(keys))
        #expect(AllowList.name(keys) == "sendInput")
        #expect(Gateway.quietCommands.contains(AllowList.name(keys)), "a key burst must not write a log line per key")
        // The same verdict as the other ways a phone acts on an agent.
        for acting in [Command.answer(attentionID: "a", version: 1, optionID: "1", text: nil), .message(sessionID: "s", text: "hi")] {
            #expect(AllowList.evaluate(acting, readOnly: false, deviceID: "me") == AllowList.evaluate(keys, readOnly: false, deviceID: "me"))
            #expect(AllowList.evaluate(acting, readOnly: true, deviceID: "me") == AllowList.evaluate(keys, readOnly: true, deviceID: "me"))
        }
    }

    @Test func everyReadIsForwardedEvenWhenReadOnly() {
        for c in commands where AllowList.isRead(c) {
            #expect(passes(AllowList.evaluate(c, readOnly: true, deviceID: "me")))
        }
    }

    /// Self-revoke needs the caller's own id: nil (revoke all), another id, or an unknown caller are refused.
    @Test func selfRevokeNeedsTheCallersOwnID() {
        #expect(AllowList.evaluate(.revokeDevice(id: "me"), readOnly: false, deviceID: "me") == .revokeSelf)
        #expect(AllowList.evaluate(.revokeDevice(id: "ME"), readOnly: false, deviceID: "me") == .refuse("not allowed from a phone"))
        #expect(AllowList.evaluate(.revokeDevice(id: ""), readOnly: false, deviceID: "me") == .refuse("not allowed from a phone"))
        #expect(AllowList.evaluate(.revokeDevice(id: nil), readOnly: true, deviceID: "me") == .refuse("not allowed from a phone"))
        #expect(AllowList.evaluate(.revokeDevice(id: "me"), readOnly: false, deviceID: nil) == .refuse("not allowed from a phone"))
    }
}

@Suite struct AuditStorePermissionTests {
    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appending(path: "jcperm\(UInt32.random(in: 0..<10_000_000))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func mode(_ url: URL) throws -> Int {
        try #require((try FileManager.default.attributesOfItem(atPath: url.path))[.posixPermissions] as? Int) & 0o777
    }

    @Test func deviceTableIsWrittenOwnerOnlyAndAtomically() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sub = dir.appending(path: "remote")
        var store = DeviceStore(directory: sub)
        store.upsert(StoredDevice(id: "a", name: "A", publicKey: Data([1]), pairedAt: Date(timeIntervalSince1970: 0), pushKey: Data([9, 9])))
        try store.save()
        let file = sub.appending(path: "devices.json")
        #expect(try mode(file) == 0o600)
        #expect(try mode(sub) == 0o700)
        // A file that was too open is put back to 0600 by the next save; no temp file is left behind.
        chmod(file.path, 0o644)
        store.upsert(StoredDevice(id: "b", name: "B", publicKey: Data([2]), pairedAt: Date(timeIntervalSince1970: 0), pushKey: Data([8])))
        try store.save()
        #expect(try mode(file) == 0o600)
        #expect(try FileManager.default.contentsOfDirectory(atPath: sub.path).sorted() == ["devices.json"])
        #expect(DeviceStore(directory: sub).devices.map(\.id) == ["a", "b"])
    }

    @Test func macKeyIsOwnerOnlyAndLeavesNoTempFile() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "remote/mac-static.key")
        _ = try FileDeviceKeyStore(url: url).loadOrCreateDeviceKey()
        #expect(try mode(url) == 0o600)
        #expect(try mode(url.deletingLastPathComponent()) == 0o700)
        #expect(try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path) == ["mac-static.key"])
    }

    /// When a damaged table can't be copied aside, saving is refused rather than losing the rows that didn't decode.
    @Test func damagedTableWithNoRoomForACopyIsNotSavedOver() throws {
        let dir = try tempDir()
        defer { chmod(dir.path, 0o700); try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "devices.json")
        let original = Data("not json".utf8)
        try original.write(to: file)
        chmod(dir.path, 0o500)   // the copy can't be created
        let store = DeviceStore(directory: dir)
        chmod(dir.path, 0o700)
        #expect(store.setAside == nil)
        #expect(store.loadError != nil)
        #expect(throws: DeviceStoreError.self) { try store.save() }
        #expect(try Data(contentsOf: file) == original)
    }

    @Test func storeErrorsCarryNoSecrets() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "mac-static.key")
        let secret = Data(repeating: 0xAB, count: 31)   // one byte short of a key
        try secret.write(to: url)
        do {
            _ = try FileDeviceKeyStore(url: url).loadOrCreateDeviceKey()
            Issue.record("a short key loaded")
        } catch {
            let text = "\(error)"
            #expect(!text.lowercased().contains("abab"))
            #expect(!text.contains(secret.base64EncodedString()))
        }
    }
}
