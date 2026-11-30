import Testing
import Foundation
import CryptoKit
@testable import JoinerRemoteKit

// Vectors generated with the Python noiseprotocol 0.3.1 library (an independent implementation that
// passes the cacophony suite), with fixed static and ephemeral keys. Each carries both handshake
// messages with payloads, the final handshake hash and two transport messages per direction.
struct Vector {
    var name: String
    var prologue: String
    var initiatorStatic: String, responderStatic: String, initiatorEphemeral: String, responderEphemeral: String
    var psk: String?
    var payload1: String, message1: String
    var payload2: String, message2: String
    var handshakeHash: String
    /// (phone plaintext, phone ciphertext, mac plaintext, mac ciphertext)
    var transport: [(String, String, String, String)]
}

func unhex(_ s: String) -> Data {
    var d = Data(); var i = s.startIndex
    while i < s.endIndex { let j = s.index(i, offsetBy: 2); d.append(UInt8(s[i..<j], radix: 16)!); i = j }
    return d
}

func key(_ hex: String) throws -> Curve25519.KeyAgreement.PrivateKey {
    try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: unhex(hex))
}

let vectors: [Vector] = [
    Vector(
        name: "Noise_IK_25519_ChaChaPoly_SHA256",
        prologue: "4a6f696e6572436f64652f3101",
        initiatorStatic: "0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20", responderStatic: "292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f404142434445464748", initiatorEphemeral: "5152535455565758595a5b5c5d5e5f606162636465666768696a6b6c6d6e6f70", responderEphemeral: "797a7b7c7d7e7f808182838485868788898a8b8c8d8e8f909192939495969798",
        psk: nil,
        payload1: "68656c6c6f2066726f6d2070686f6e65", message1: "0233f006ef4bed144ea0a5bb46c7067c7c2acec5f8cc811f3df59fdcd5ac7614e3cf8d0909778bda4d5aa386bc50b4ce040731e65c78bc6264adcf8915ecc1f72d45677ec8cf793f805ffa533716d0f218ebd4723949ab2d2ae8d50ad22b20e6708318d0a130562e2786052b42a8ed22",
        payload2: "68656c6c6f2066726f6d206d6163", message2: "ff32c150195988671fcfd84fac64903190b70cad38eb2a730106a2069d5fde7bdd8b3780e4c99d518e4e7d5b025ea966bc5414692675eacd2987da0a2b75",
        handshakeHash: "4d5f6a01dbf16dd4cd133a4dd065c592c39a789bdbb1b15f9524246fd035109f",
        transport: [
            ("70686f6e652d3e6d61632030", "4023f27ec8800e93df140f1e6b3369d16aa865b0fdbc296b112db112", "6d61632d3e70686f6e652030", "e4f8c5dd73a897224aa0cf327a4bced69d16b2a971905d811124e6fd"),
            ("70686f6e652d3e6d61632031", "7f0523cfe3f8133bb7c6789228c2c7b559bc1ce786a91e771b3ad215", "6d61632d3e70686f6e652031", "962df2f02e6fc5345a303a7ead1f684432b90903dbf3daa4da7139e9")
        ]
    ),
    Vector(
        name: "Noise_IKpsk2_25519_ChaChaPoly_SHA256",
        prologue: "4a6f696e6572436f64652f3102",
        initiatorStatic: "0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20", responderStatic: "292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f404142434445464748", initiatorEphemeral: "5152535455565758595a5b5c5d5e5f606162636465666768696a6b6c6d6e6f70", responderEphemeral: "797a7b7c7d7e7f808182838485868788898a8b8c8d8e8f909192939495969798",
        psk: "a1a2a3a4a5a6a7a8a9aaabacadaeafb0b1b2b3b4b5b6b7b8b9babbbcbdbebfc0",
        payload1: "68656c6c6f2066726f6d2070686f6e65", message1: "0233f006ef4bed144ea0a5bb46c7067c7c2acec5f8cc811f3df59fdcd5ac7614e4308ee01b4c3de2c344d14524cd21bdf27d9288ea7da797b7e2de47469ac1d3615060c26e810bcb5afa85841827d33c0505d4ebbe599fb31c1d514994e843f0ac30dc6a5a8b7f31bc3ef47a64c25956",
        payload2: "68656c6c6f2066726f6d206d6163", message2: "ff32c150195988671fcfd84fac64903190b70cad38eb2a730106a2069d5fde7bbdc401064692b34e69ed9aa7bf3bf0522b61155dc26c914b51e87411c357",
        handshakeHash: "f1a0b39f105f798e88175c03660623a2d013381bf557bfff17880ed5631138c5",
        transport: [
            ("70686f6e652d3e6d61632030", "5ce489d628f613f0fa67033eaef8c80df31b6e857a70d8691e881f68", "6d61632d3e70686f6e652030", "c2059639b789ff929b1b9e5c9e926e90a9901b8d7f9c75429f7a40d7"),
            ("70686f6e652d3e6d61632031", "b7a6581faa9dbe24f9075c45ea0f125e08ffda154fc2d6e3aa0a6a5a", "6d61632d3e70686f6e652031", "23fe25954730f118f197e8a201d3f67a721fe761794b250f159ea842")
        ]
    )
]

@Suite struct NoiseVectorTests {
    @Test(arguments: vectors.indices)
    func matchesPublishedVector(_ i: Int) throws {
        let v = vectors[i]
        let pattern: NoisePattern = v.psk == nil ? .ik : .ikPsk2
        #expect(pattern.protocolName == v.name)
        let sr = try key(v.responderStatic)
        var ini = try NoiseHandshake(pattern: pattern, initiator: true, prologue: unhex(v.prologue), staticKey: key(v.initiatorStatic),
                                     remoteStatic: sr.publicKey.rawRepresentation, psk: v.psk.map(unhex), ephemeral: key(v.initiatorEphemeral))
        var res = try NoiseHandshake(pattern: pattern, initiator: false, prologue: unhex(v.prologue), staticKey: sr,
                                     psk: v.psk.map(unhex), ephemeral: key(v.responderEphemeral))
        let m1 = try ini.writeMessage(payload: unhex(v.payload1))
        #expect(m1 == unhex(v.message1))
        #expect(try res.readMessage(m1) == unhex(v.payload1))
        let m2 = try res.writeMessage(payload: unhex(v.payload2))
        #expect(m2 == unhex(v.message2))
        #expect(try ini.readMessage(m2) == unhex(v.payload2))
        #expect(ini.handshakeHash == unhex(v.handshakeHash))
        #expect(res.handshakeHash == unhex(v.handshakeHash))
        var a = try ini.split(), b = try res.split()
        #expect(a.remoteStatic == sr.publicKey.rawRepresentation)
        for t in v.transport {
            let c1 = try a.send.encrypt(ad: Data(), unhex(t.0))
            #expect(c1 == unhex(t.1))
            #expect(try b.receive.decrypt(ad: Data(), c1) == unhex(t.0))
            let c2 = try b.send.encrypt(ad: Data(), unhex(t.2))
            #expect(c2 == unhex(t.3))
            #expect(try a.receive.decrypt(ad: Data(), c2) == unhex(t.2))
        }
    }

    @Test func wrongPSKFailsToDecrypt() throws {
        let v = vectors[1]
        let sr = try key(v.responderStatic)
        var ini = try NoiseHandshake(pattern: .ikPsk2, initiator: true, prologue: unhex(v.prologue), staticKey: key(v.initiatorStatic),
                                     remoteStatic: sr.publicKey.rawRepresentation, psk: Data(repeating: 9, count: 32))
        var res = try NoiseHandshake(pattern: .ikPsk2, initiator: false, prologue: unhex(v.prologue), staticKey: sr, psk: v.psk.map(unhex))
        let m1 = try ini.writeMessage()
        _ = try res.readMessage(m1)
        let m2 = try res.writeMessage()
        #expect(throws: NoiseError.self) { _ = try ini.readMessage(m2) }
    }

    @Test func tamperedMessageIsRejected() throws {
        let sr = Curve25519.KeyAgreement.PrivateKey()
        var ini = try NoiseHandshake(pattern: .ik, initiator: true, prologue: Data(), staticKey: .init(), remoteStatic: sr.publicKey.rawRepresentation)
        var res = try NoiseHandshake(pattern: .ik, initiator: false, prologue: Data(), staticKey: sr)
        var m1 = try ini.writeMessage(payload: Data("x".utf8))
        m1[m1.count - 1] ^= 1
        #expect(throws: NoiseError.self) { _ = try res.readMessage(m1) }
    }

    @Test func differentPrologueBreaksHandshake() throws {
        let sr = Curve25519.KeyAgreement.PrivateKey()
        var ini = try NoiseHandshake(pattern: .ik, initiator: true, prologue: Data("a".utf8), staticKey: .init(), remoteStatic: sr.publicKey.rawRepresentation)
        var res = try NoiseHandshake(pattern: .ik, initiator: false, prologue: Data("b".utf8), staticKey: sr)
        #expect(throws: NoiseError.self) { _ = try res.readMessage(try ini.writeMessage()) }
    }
}
