import Testing
import Foundation
import JoinerProtocol
import JoinerCore

private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
    try JoinerWire.decoder.decode(type, from: Data(json.utf8))
}

private func encode<T: Encodable>(_ value: T) throws -> String {
    String(decoding: try JoinerWire.encoder.encode(value), as: UTF8.self)
}

/// The chat-first wire additions: `HarnessLaunchDefaults.startIn`, `HarnessInfo.chatDriver` and
/// `.startsInChat`, `Attention.failure`, the three optional capability flags and `DaemonFeature.chatFirst`.
@Suite struct ChatFirstWireTests {
    // MARK: Old daemons leave the keys out

    @Test func oldLinesDecodeWithNilFields() throws {
        let d = try decode(HarnessLaunchDefaults.self, #"{"worker":{"model":"sonnet"}}"#)
        #expect(d.startIn == nil)
        let h = try decode(HarnessInfo.self, ##"{"id":"claude","displayName":"Claude Code","glyph":"sparkle","colorHex":"#D97757","installed":true,"statusStrategy":"hooks","supportsAccounts":true}"##)
        #expect(h.chatDriver == nil && h.startsInChat == nil)
        let a = try decode(Attention.self, #"{"id":"a","sessionID":"s1","kind":"error","title":"t","options":[],"acceptsText":false,"createdAt":"2026-11-06T21:20:00Z","version":1}"#)
        #expect(a.failure == nil && !a.isFailure)
        let c = try decode(SessionDriverCapabilities.self, #"{"streaming":true}"#)
        #expect(c.compact == nil && c.liveModel == nil && c.images == nil)
    }

    // MARK: New daemons send them

    @Test func newFieldsDecode() throws {
        let d = try decode(HarnessLaunchDefaults.self, #"{"startIn":"terminal"}"#)
        #expect(d.startIn == "terminal" && !d.isEmpty)
        let h = try decode(HarnessInfo.self, ##"{"id":"agy","displayName":"Antigravity","glyph":"a","colorHex":"#000000","installed":true,"statusStrategy":"hooks","supportsAccounts":false,"chatDriver":"acp","startsInChat":true}"##)
        #expect(h.chatDriver == "acp" && h.startsInChat == true)
        let a = try decode(Attention.self, #"{"id":"auth-a1","sessionID":"s1","kind":"error","title":"Seat 4 is not logged in","options":[{"id":"retry","label":"Retry","keystrokes":"","isPrimary":false,"role":"other"}],"acceptsText":false,"createdAt":"2026-11-06T21:20:00Z","version":1,"failure":{"kind":"auth","accountID":"a1","detail":"3 agents are waiting"}}"#)
        #expect(a.failure == ChatFailure(kind: ChatFailure.auth, accountID: "a1", detail: "3 agents are waiting"))
        #expect(a.isFailure && a.options.first?.id == ChatFailure.retryOption)
        let c = try decode(SessionDriverCapabilities.self, #"{"compact":true,"liveModel":true,"images":true}"#)
        #expect(c.compact == true && c.liveModel == true && c.images == true)
    }

    @Test func unknownFailureKindStillDecodes() throws {
        let f = try decode(ChatFailure.self, #"{"kind":"somethingNew"}"#)
        #expect(f.kind == "somethingNew" && !ChatFailure.kinds.contains(f.kind) && f.accountID == nil)
    }

    @Test func falseCapabilityReadsAsAbsent() throws {
        let c = try decode(SessionDriverCapabilities.self, #"{"compact":false,"images":"yes"}"#)
        #expect(c.compact == nil && c.images == nil)
        #expect(try !encode(c).contains("compact"))
    }

    // MARK: Encoding leaves the new keys out when nil

    @Test func capabilityFlagsAbsentWhenNil() throws {
        let json = try encode(SessionDriverCapabilities(streaming: true, canHandoffToTerminal: true))
        for key in ["compact", "liveModel", "images"] { #expect(!json.contains("\"\(key)\""), "\(key) in \(json)") }
        // False is never written.
        let alsoFalse = try encode(SessionDriverCapabilities(compact: false, liveModel: false, images: false))
        for key in ["compact", "liveModel", "images"] { #expect(!alsoFalse.contains("\"\(key)\"")) }
        let on = try encode(SessionDriverCapabilities(compact: true, liveModel: true, images: true))
        for key in ["compact", "liveModel", "images"] { #expect(on.contains("\"\(key)\":true")) }
    }

    @Test func otherNewKeysAbsentWhenNil() throws {
        #expect(try !encode(HarnessLaunchDefaults()).contains("startIn"))
        let h = HarnessInfo(id: "pi", displayName: "Pi", glyph: "p", colorHex: "#000000", statusStrategy: .heuristic, supportsAccounts: false)
        let hj = try encode(h)
        #expect(!hj.contains("chatDriver") && !hj.contains("startsInChat"))
        #expect(try !encode(Attention(id: "a", sessionID: "s", kind: .error, title: "t")).contains("failure"))
        #expect(try !encode(NewSessionRequest(projectID: "p", harnessID: "claude")).contains("chatMode"))
        #expect(try encode(NewSessionRequest(projectID: "p", harnessID: "claude", chatMode: false)).contains("\"chatMode\":false"))
    }

    @Test func featureFlag() {
        #expect(DaemonFeature.chatFirst == "chatFirst")
    }

    // MARK: startIn

    @Test func startInResolvesProjectThenGlobal() {
        let chat = HarnessLaunchDefaults(startIn: "chat")
        let terminal = HarnessLaunchDefaults(startIn: "terminal")
        #expect(LaunchDefaultsResolver.startIn(project: terminal, global: chat) == "terminal")
        #expect(LaunchDefaultsResolver.startIn(project: nil, global: chat) == "chat")
        #expect(LaunchDefaultsResolver.startIn(project: HarnessLaunchDefaults(), global: terminal) == "terminal")
        #expect(LaunchDefaultsResolver.startIn(project: nil, global: nil) == nil)
        #expect(LaunchDefaultsResolver.startIn(project: HarnessLaunchDefaults(), global: HarnessLaunchDefaults()) == nil)
        // An explicit empty choice on the project means "use the policy" and stops inheritance.
        #expect(LaunchDefaultsResolver.startIn(project: HarnessLaunchDefaults(startIn: ""), global: chat) == nil)
    }

    @Test func problemRejectsBadStartIn() {
        #expect(HarnessLaunchDefaults(startIn: "chat").problem(effortLevels: []) == nil)
        #expect(HarnessLaunchDefaults(startIn: "terminal").problem(effortLevels: []) == nil)
        #expect(HarnessLaunchDefaults(startIn: "").problem(effortLevels: []) == nil)
        #expect(HarnessLaunchDefaults(startIn: "tui").problem(effortLevels: []) == "start in must be chat or terminal")
        #expect(HarnessLaunchDefaults(startIn: "Chat").problem(effortLevels: []) == "start in must be chat or terminal")
    }

    @Test func startInCountsTowardIsEmpty() {
        #expect(HarnessLaunchDefaults().isEmpty)
        #expect(!HarnessLaunchDefaults(startIn: "chat").isEmpty)
    }
}
