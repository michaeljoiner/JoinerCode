package com.joinercode.android

import com.joinercode.android.protocol.RemoteMessage
import com.joinercode.android.remote.ChannelMode
import com.joinercode.android.remote.NoiseException
import com.joinercode.android.remote.NoiseHandshake
import com.joinercode.android.remote.NoisePattern
import com.joinercode.android.remote.PairingCode
import com.joinercode.android.remote.PairingPayload
import com.joinercode.android.remote.PushContent
import com.joinercode.android.remote.RemoteFrame
import com.joinercode.android.remote.X25519
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

/** Noise vectors from Tests/JoinerRemoteKitTests/NoiseVectorTests.swift (Python noiseprotocol 0.3.1). */
class CryptoTest {
    private class Vector(
        val name: String, val prologue: String, val iS: String, val rS: String, val iE: String, val rE: String, val psk: String?,
        val p1: String, val m1: String, val p2: String, val m2: String, val hh: String, val transport: List<List<String>>,
    )

    private val vectors = listOf(
        Vector(
            "Noise_IK_25519_ChaChaPoly_SHA256", "4a6f696e6572436f64652f3101",
            "0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20", "292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f404142434445464748",
            "5152535455565758595a5b5c5d5e5f606162636465666768696a6b6c6d6e6f70", "797a7b7c7d7e7f808182838485868788898a8b8c8d8e8f909192939495969798",
            null,
            "68656c6c6f2066726f6d2070686f6e65", "0233f006ef4bed144ea0a5bb46c7067c7c2acec5f8cc811f3df59fdcd5ac7614e3cf8d0909778bda4d5aa386bc50b4ce040731e65c78bc6264adcf8915ecc1f72d45677ec8cf793f805ffa533716d0f218ebd4723949ab2d2ae8d50ad22b20e6708318d0a130562e2786052b42a8ed22",
            "68656c6c6f2066726f6d206d6163", "ff32c150195988671fcfd84fac64903190b70cad38eb2a730106a2069d5fde7bdd8b3780e4c99d518e4e7d5b025ea966bc5414692675eacd2987da0a2b75",
            "4d5f6a01dbf16dd4cd133a4dd065c592c39a789bdbb1b15f9524246fd035109f",
            listOf(
                listOf("70686f6e652d3e6d61632030", "4023f27ec8800e93df140f1e6b3369d16aa865b0fdbc296b112db112", "6d61632d3e70686f6e652030", "e4f8c5dd73a897224aa0cf327a4bced69d16b2a971905d811124e6fd"),
                listOf("70686f6e652d3e6d61632031", "7f0523cfe3f8133bb7c6789228c2c7b559bc1ce786a91e771b3ad215", "6d61632d3e70686f6e652031", "962df2f02e6fc5345a303a7ead1f684432b90903dbf3daa4da7139e9"),
            ),
        ),
        Vector(
            "Noise_IKpsk2_25519_ChaChaPoly_SHA256", "4a6f696e6572436f64652f3102",
            "0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20", "292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f404142434445464748",
            "5152535455565758595a5b5c5d5e5f606162636465666768696a6b6c6d6e6f70", "797a7b7c7d7e7f808182838485868788898a8b8c8d8e8f909192939495969798",
            "a1a2a3a4a5a6a7a8a9aaabacadaeafb0b1b2b3b4b5b6b7b8b9babbbcbdbebfc0",
            "68656c6c6f2066726f6d2070686f6e65", "0233f006ef4bed144ea0a5bb46c7067c7c2acec5f8cc811f3df59fdcd5ac7614e4308ee01b4c3de2c344d14524cd21bdf27d9288ea7da797b7e2de47469ac1d3615060c26e810bcb5afa85841827d33c0505d4ebbe599fb31c1d514994e843f0ac30dc6a5a8b7f31bc3ef47a64c25956",
            "68656c6c6f2066726f6d206d6163", "ff32c150195988671fcfd84fac64903190b70cad38eb2a730106a2069d5fde7bbdc401064692b34e69ed9aa7bf3bf0522b61155dc26c914b51e87411c357",
            "f1a0b39f105f798e88175c03660623a2d013381bf557bfff17880ed5631138c5",
            listOf(
                listOf("70686f6e652d3e6d61632030", "5ce489d628f613f0fa67033eaef8c80df31b6e857a70d8691e881f68", "6d61632d3e70686f6e652030", "c2059639b789ff929b1b9e5c9e926e90a9901b8d7f9c75429f7a40d7"),
                listOf("70686f6e652d3e6d61632031", "b7a6581faa9dbe24f9075c45ea0f125e08ffda154fc2d6e3aa0a6a5a", "6d61632d3e70686f6e652031", "23fe25954730f118f197e8a201d3f67a721fe761794b250f159ea842"),
            ),
        ),
    )

    @Test fun x25519MatchesRfc7748() {
        // RFC 7748 section 6.1.
        val alice = unhex("77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a")
        val bob = unhex("5dab087e624a8a4b79e17f8b83800ee66f3bb1292618b6fd1c2f8b27ff88e0eb")
        assertEquals("8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a", X25519.publicKey(alice).hex())
        assertEquals("de9edb7d7b7dc1b4d35b61c2ece435373f8343c85b78674dadfc7e146f882b4f", X25519.publicKey(bob).hex())
        val shared = "4a5d9d5ba4ce2de1728e3bf480350f25e07e21c947d19e3376f09b3c1e161742"
        assertEquals(shared, X25519.sharedSecret(alice, X25519.publicKey(bob)).hex())
        assertEquals(shared, X25519.sharedSecret(bob, X25519.publicKey(alice)).hex())
    }

    @Test fun noiseMatchesPublishedVectors() {
        for (v in vectors) {
            val pattern = if (v.psk == null) NoisePattern.IK else NoisePattern.IK_PSK2
            assertEquals(v.name, pattern.protocolName)
            val rs = unhex(v.rS)
            val ini = NoiseHandshake(pattern, true, unhex(v.prologue), unhex(v.iS), X25519.publicKey(rs), v.psk?.let(::unhex), unhex(v.iE))
            val res = NoiseHandshake(pattern, false, unhex(v.prologue), rs, null, v.psk?.let(::unhex), unhex(v.rE))
            val m1 = ini.writeMessage(unhex(v.p1))
            assertEquals(v.m1, m1.hex())
            assertEquals(v.p1, res.readMessage(m1).hex())
            val m2 = res.writeMessage(unhex(v.p2))
            assertEquals(v.m2, m2.hex())
            assertEquals(v.p2, ini.readMessage(m2).hex())
            assertEquals(v.hh, ini.handshakeHash.hex())
            assertEquals(v.hh, res.handshakeHash.hex())
            val a = ini.split(); val b = res.split()
            assertArrayEquals(X25519.publicKey(rs), a.remoteStatic)
            for (t in v.transport) {
                val c1 = a.send.encrypt(ByteArray(0), unhex(t[0]))
                assertEquals(t[1], c1.hex())
                assertEquals(t[0], b.receive.decrypt(ByteArray(0), c1).hex())
                val c2 = b.send.encrypt(ByteArray(0), unhex(t[2]))
                assertEquals(t[3], c2.hex())
                assertEquals(t[2], a.receive.decrypt(ByteArray(0), c2).hex())
            }
        }
    }

    @Test fun wrongPskFails() {
        val v = vectors[1]
        val rs = unhex(v.rS)
        val ini = NoiseHandshake(NoisePattern.IK_PSK2, true, unhex(v.prologue), unhex(v.iS), X25519.publicKey(rs), ByteArray(32) { 9 })
        val res = NoiseHandshake(NoisePattern.IK_PSK2, false, unhex(v.prologue), rs, null, unhex(v.psk!!))
        res.readMessage(ini.writeMessage())
        try { ini.readMessage(res.writeMessage()); fail("decrypted with the wrong psk") } catch (_: NoiseException) {}
    }

    @Test fun prologueIsModeBound() {
        assertEquals("4a6f696e6572436f64652f3101", ChannelMode.NORMAL.prologue().hex())
        assertEquals("4a6f696e6572436f64652f3102", ChannelMode.PAIRING.prologue().hex())
    }

    @Test fun pairingQrCodeAndFingerprintMatchSwift() {
        val p = PairingPayload.parse(Fixtures["pairing.qr"])!!
        assertEquals("Mac mini", p.macName)
        assertEquals(listOf("mac.tail1.ts.net", "100.64.0.1"), p.hosts)
        assertEquals(7651, p.port)
        assertArrayEquals(ByteArray(32) { it.toByte() }, p.macPublicKey)
        assertArrayEquals(ByteArray(32) { (255 - it).toByte() }, p.secret)
        assertEquals(1_794_000_120L, p.expiresAtEpochSeconds)
        assertNull(PairingPayload.parse("JCPAIR1:abc"))
        assertNull(PairingPayload.parse("https://example.com"))
        assertEquals(Fixtures["pairing.code"], PairingCode.code(ByteArray(32) { (it * 3 % 256).toByte() }))
        assertEquals(Fixtures["pairing.fingerprint"], PairingCode.fingerprintHex(ByteArray(32) { it.toByte() }))
        assertEquals(19, PairingCode.fingerprint(ByteArray(32)).length)
    }

    @Test fun pushPayloadOpensWithThePushKey() {
        val c = PushContent.open(Fixtures["push.sealed"], ByteArray(32) { 7 })!!
        assertEquals("kernel", c.title); assertEquals("at1", c.attentionID); assertEquals(3, c.attentionVersion)
        assertEquals("low", c.risk); assertEquals("yes", c.allowOptionID); assertEquals("no", c.denyOptionID)
        assertNull(PushContent.open(Fixtures["push.sealed"], ByteArray(32) { 8 }))
    }

    @Test fun framesRoundTrip() {
        val f = RemoteFrame.decode(RemoteFrame.encode(RemoteMessage.Ping(3)))
        assertTrue(f is RemoteFrame.Message)
        val term = RemoteFrame.decode(byteArrayOf(0x02, 2) + "s1".toByteArray() + byteArrayOf(1, 2, 3)) as RemoteFrame.Terminal
        assertEquals("s1", term.sessionID); assertArrayEquals(byteArrayOf(1, 2, 3), term.bytes)
    }

    /** Deflated frames (0x03 + raw deflate of the inner frame), as the Mac sends them after `accepts: ["deflate"]`. */
    @Test fun packedFramesUnpack() {
        val inner = byteArrayOf(0x01) + ("{\"pong\":{\"id\":7}}" + " ".repeat(200_000)).toByteArray()
        val d = java.util.zip.Deflater(5, true).apply { setInput(inner); finish() }
        val buf = ByteArray(inner.size)
        val packed = byteArrayOf(0x03) + buf.copyOf(d.deflate(buf))
        org.junit.Assert.assertArrayEquals(inner, com.joinercode.android.remote.RemoteFrame.unpacked(packed))
        org.junit.Assert.assertArrayEquals(inner, com.joinercode.android.remote.RemoteFrame.unpacked(inner))
        for (bad in listOf(byteArrayOf(0x03), byteArrayOf(0x03, -1, -1), packed.copyOf(packed.size / 2))) {
            org.junit.Assert.assertTrue(runCatching { com.joinercode.android.remote.RemoteFrame.unpacked(bad) }.isFailure)
        }
        org.junit.Assert.assertTrue(runCatching { com.joinercode.android.remote.RemoteFrame.unpacked(packed, limit = 1000) }.isFailure)
    }
}
