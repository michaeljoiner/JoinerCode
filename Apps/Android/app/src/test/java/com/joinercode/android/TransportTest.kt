package com.joinercode.android

import com.joinercode.android.protocol.Command
import com.joinercode.android.protocol.RemoteMessage
import com.joinercode.android.remote.PushRegistration
import com.joinercode.android.remote.ChannelMode
import com.joinercode.android.remote.NoiseCipherState
import com.joinercode.android.remote.NoiseHandshake
import com.joinercode.android.remote.PairedMac
import com.joinercode.android.remote.PairingCode
import com.joinercode.android.remote.PairingPayload
import com.joinercode.android.remote.PairingSession
import com.joinercode.android.remote.RemoteTransport
import com.joinercode.android.remote.X25519
import com.joinercode.android.store.ClientStore
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.ByteArrayOutputStream
import java.io.DataInputStream
import java.io.OutputStream
import java.net.ServerSocket
import java.net.Socket
import java.util.Base64
import kotlin.concurrent.thread

/**
 * A stand-in for the Mac's gateway on loopback: the responder half of the handshake and the record framing,
 * written from Gateway.swift and SecureChannel.swift. Checks the whole client path without a daemon.
 */
private class FakeMac(private val pairingSecret: ByteArray? = null) {
    val key = X25519.generatePrivateKey()
    val publicKey = X25519.publicKey(key)
    private val server = ServerSocket(0, 4, java.net.InetAddress.getLoopbackAddress())
    val port get() = server.localPort
    val received = java.util.concurrent.LinkedBlockingQueue<JsonObject>()
    @Volatile var handshakeHash = ByteArray(0)

    private class Link(val input: DataInputStream, val out: OutputStream, val send: NoiseCipherState, val recv: NoiseCipherState) {
        fun write(json: String) = writeFrame(byteArrayOf(0x01) + json.toByteArray())
        fun writeTerminal(sessionID: String, bytes: ByteArray) =
            writeFrame(byteArrayOf(0x02, sessionID.length.toByte()) + sessionID.toByteArray() + bytes)
        private fun writeFrame(frame: ByteArray) {
            val record = byteArrayOf(0) + frame
            val ct = send.encrypt(ByteArray(0), record)
            out.write(be(ct.size) + ct); out.flush()
        }
        fun read(): JsonObject {
            val buf = ByteArrayOutputStream()
            while (true) {
                val n = input.readInt(); val ct = ByteArray(n); input.readFully(ct)
                val r = recv.decrypt(ByteArray(0), ct)
                buf.write(r, 1, r.size - 1)
                if (r[0].toInt() == 0) break
            }
            val bytes = buf.toByteArray()
            return Json.parseToJsonElement(String(bytes, 1, bytes.size - 1)).jsonObject
        }
        private fun be(n: Int) = byteArrayOf((n ushr 24).toByte(), (n ushr 16).toByte(), (n ushr 8).toByte(), n.toByte())
    }

    private fun accept(): Pair<Link, ByteArray> {
        val s: Socket = server.accept()
        val input = DataInputStream(s.getInputStream())
        val n = input.readInt(); val first = ByteArray(n); input.readFully(first)
        val mode = if (first[0].toInt() == 2) ChannelMode.PAIRING else ChannelMode.NORMAL
        val hs = NoiseHandshake(mode.pattern, false, mode.prologue(), key, null, if (mode == ChannelMode.PAIRING) pairingSecret else null)
        val payload = hs.readMessage(first.copyOfRange(1, first.size))
        val m2 = hs.writeMessage()
        s.getOutputStream().write(byteArrayOf(0, 0, (m2.size ushr 8).toByte(), m2.size.toByte()) + m2)
        val split = hs.split()
        handshakeHash = split.handshakeHash
        return Link(input, s.getOutputStream(), split.send, split.receive) to payload
    }

    /**
     * Welcomes the phone, sends a snapshot, answers its commands and records what it sent. With [flipReadOnly],
     * each reply is followed by a second welcome that makes the phone read-only, as the gateway sends when the
     * Mac flips the switch on an open link.
     */
    fun serveOnce(flipReadOnly: Boolean = false) = thread(isDaemon = true) {
        val (link, _) = accept()
        received.put(link.read()) // hello
        link.write("""{"welcome":{"_0":{"wireVersion":1,"runID":"run1","resumed":false,"readOnly":false}}}""")
        link.write("""{"event":{"seq":1,"event":${Fixtures["event.snapshot"]}}}""")
        while (true) {
            val m = runCatching { link.read() }.getOrNull() ?: break
            received.put(m)
            m["attach"]?.jsonObject?.get("sessionID")?.jsonPrimitive?.content?.let { sid ->
                link.writeTerminal(sid, "\u001b[31mhi".toByteArray())
                link.write("""{"attachFailed":{"sessionID":"$sid","reason":"ended"}}""")
            }
            val env = m["command"]?.jsonObject?.get("_0")?.jsonObject ?: continue
            val rid = env["requestID"]!!.jsonPrimitive.content
            link.write("""{"event":{"seq":0,"event":{"reply":{"requestID":"$rid","ok":true,"payloadJSON":"{\"delivery\":\"queued\"}"}}}}""")
            if (flipReadOnly) link.write(Fixtures["remote.welcomeReadOnly"])
        }
    }

    /** Welcomes the phone, records the hello and the next message, then drops the link so the phone redials. */
    fun serveAndDrop() = thread(isDaemon = true) {
        val (link, _) = accept()
        received.put(link.read()) // hello
        link.write("""{"welcome":{"_0":{"wireVersion":1,"runID":"run1","resumed":false,"readOnly":false}}}""")
        runCatching { received.put(link.read()) }
        link.out.close()
    }

    /** Takes a pairing: reads the proof, accepts. */
    fun pairOnce() = thread(isDaemon = true) {
        val (link, payload) = accept()
        received.put(Json.parseToJsonElement(String(payload)).jsonObject)
        received.put(link.read()) // pairingProof
        link.write("""{"pairingAccepted":{"deviceID":"dev1","pushKey":"${Base64.getEncoder().encodeToString(ByteArray(32) { 7 })}"}}""")
    }

    fun close() = server.close()
}

class TransportTest {
    private val pushOff = Json.parseToJsonElement("""{"registerPush":{"environment":"production","token":""}}""")

    private fun FakeMac.next(): JsonObject = received.poll(10, java.util.concurrent.TimeUnit.SECONDS) ?: error("nothing arrived")

    @Test fun pushOffEncodesAsAnEmptyToken() {
        assertEquals(pushOff, RemoteMessage.encode(PushRegistration.off))
        assertEquals(PushRegistration.off.environment, PushRegistration.forComputer(false)?.environment)
        assertTrue(PushRegistration.forComputer(false)!!.token.isEmpty())
        assertNull(PushRegistration.forComputer(true))
        val on = PushRegistration.forComputer(true, byteArrayOf(1, 2), "sandbox")!!
        assertEquals("sandbox", on.environment); assertTrue(on.token.contentEquals(byteArrayOf(1, 2)))
        // An empty token still means off, never "register nothing".
        assertNull(PushRegistration.forComputer(true, ByteArray(0)))
    }

    @Test fun notificationsOffIsSentAgainOnEveryReconnect() = runBlocking {
        val mac = FakeMac()
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        val transport = RemoteTransport(
            PairedMac("id", "Mac", Base64.getEncoder().encodeToString(mac.publicKey), listOf("127.0.0.1"), mac.port, "dev1"),
            X25519.generatePrivateKey(), "1.1.0", scope, onEvent = {},
        )
        transport.pushRegistration = PushRegistration.off
        val first = mac.serveAndDrop()
        try {
            transport.start()
            assertTrue("hello" in mac.next())
            assertEquals(pushOff, mac.next())
            first.join(10_000)
            // The link dropped; the phone redials and says it again right after the welcome.
            mac.serveOnce()
            assertTrue("hello" in mac.next())
            assertEquals(pushOff, mac.next())
            withTimeout(10_000) { transport.connected.first { it } }
            // Back on (no token on Android): nothing more is sent. Off again while connected: sent at once.
            transport.pushRegistration = PushRegistration.forComputer(true)
            transport.pushRegistration = PushRegistration.off
            assertEquals(pushOff, mac.next())
        } finally {
            transport.stop(); scope.cancel(); mac.close()
        }
    }

    @Test fun connectsReceivesSnapshotAndAnswersRequests() = runBlocking {
        val mac = FakeMac()
        mac.serveOnce()
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        lateinit var transport: RemoteTransport
        val store = ClientStore { transport.send(it) }
        transport = RemoteTransport(
            PairedMac("id", "Mac", Base64.getEncoder().encodeToString(mac.publicKey), listOf("127.0.0.1"), mac.port, "dev1"),
            X25519.generatePrivateKey(), "1.1.0", scope, onEvent = store::apply,
        )
        try {
            transport.start()
            withTimeout(10_000) { transport.connected.first { it } }
            val hello = mac.received.take()["hello"]!!.jsonObject["_0"]!!.jsonObject
            assertEquals("1.1.0", hello["appVersion"]!!.jsonPrimitive.content)
            withTimeout(10_000) { store.state.first { it.hasSnapshot } }
            assertEquals("JoinerCode", store.state.value.projects.single().name)
            val reply = withTimeout(10_000) { store.request(Command.Message("s1", "hi")) }
            assertEquals("""{"delivery":"queued"}""", reply)
            val sent = mac.received.take()["command"]!!.jsonObject["_0"]!!.jsonObject["command"]!!.jsonObject
            assertEquals("hi", sent["message"]!!.jsonObject["text"]!!.jsonPrimitive.content)
        } finally {
            transport.stop(); scope.cancel(); mac.close()
        }
    }

    @Test fun aSecondWelcomeFlipsReadOnlyOnTheOpenLink() = runBlocking {
        val mac = FakeMac()
        mac.serveOnce(flipReadOnly = true)
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        lateinit var transport: RemoteTransport
        val store = ClientStore { transport.send(it) }
        transport = RemoteTransport(
            PairedMac("id", "Mac", Base64.getEncoder().encodeToString(mac.publicKey), listOf("127.0.0.1"), mac.port, "dev1"),
            X25519.generatePrivateKey(), "1.1.0", scope, onEvent = store::apply,
        )
        try {
            transport.start()
            withTimeout(10_000) { transport.connected.first { it } }
            assertFalse(transport.readOnly.value)
            withTimeout(10_000) { store.request(Command.Message("s1", "hi")) }
            withTimeout(10_000) { transport.readOnly.first { it } }
            // Same link: no reconnect, and later events still arrive.
            assertTrue(transport.connected.value)
            assertEquals("""{"delivery":"queued"}""", withTimeout(10_000) { store.request(Command.Message("s1", "again")) })
        } finally {
            transport.stop(); scope.cancel(); mac.close()
        }
    }

    @Test fun terminalStreamsUntilTheMacEndsIt() = runBlocking {
        val mac = FakeMac()
        mac.serveOnce()
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        val transport = RemoteTransport(
            PairedMac("id", "Mac", Base64.getEncoder().encodeToString(mac.publicKey), listOf("127.0.0.1"), mac.port, "dev1"),
            X25519.generatePrivateKey(), "1.1.0", scope, onEvent = {},
        )
        try {
            transport.start()
            withTimeout(10_000) { transport.connected.first { it } }
            val got = java.io.ByteArrayOutputStream()
            var reason: String? = null
            withTimeout(10_000) {
                try { transport.attach("s1").collect { got.write(it) } } catch (e: RemoteTransport.TerminalEnded) { reason = e.reason }
            }
            assertEquals("ended", reason)
            // A reset first (the replay paints from a clean screen), then the Mac's bytes.
            assertEquals("\u001bc\u001b[31mhi", String(got.toByteArray()))
            mac.received.take() // hello
            assertEquals("s1", mac.received.take()["attach"]!!.jsonObject["sessionID"]!!.jsonPrimitive.content)
        } finally {
            transport.stop(); scope.cancel(); mac.close()
        }
    }

    @Test fun pairsWithThePskHandshake() {
        val secret = ByteArray(32) { 5 }
        val mac = FakeMac(secret)
        mac.pairOnce()
        try {
            val payload = PairingPayload("Mac mini", mac.publicKey, listOf("127.0.0.1"), mac.port, secret, Long.MAX_VALUE)
            val session = PairingSession.start(payload, "Pixel", "Pixel 10 Pro XL", X25519.generatePrivateKey(), 0)
            val (paired, pushKey) = session.awaitResult()
            assertEquals(PairingCode.code(mac.handshakeHash), session.code)
            assertEquals("dev1", paired.deviceID)
            assertEquals(PairingCode.fingerprintHex(mac.publicKey), paired.id)
            assertTrue(pushKey.all { it == 7.toByte() })
            val info = mac.received.take()
            assertEquals("Pixel", info["name"]!!.jsonPrimitive.content)
            assertTrue(mac.received.take().containsKey("pairingProof"))
        } finally {
            mac.close()
        }
    }

    @Test fun unreachableHostsAreReportedOneByOne() {
        // Not a port just freed: the system may give that to another program before the dial.
        val closed = 1
        val payload = PairingPayload("Mac", ByteArray(32) { 1 }, listOf("no-such-host.invalid", "127.0.0.1"), closed, ByteArray(32), Long.MAX_VALUE)
        try {
            PairingSession.start(payload, "Pixel", null, X25519.generatePrivateKey(), 0)
            org.junit.Assert.fail("paired with nothing")
        } catch (e: com.joinercode.android.remote.PairingUnreachable) {
            assertEquals(listOf("127.0.0.1", "no-such-host.invalid"), e.attempts.map { it.first })
            assertEquals("name not found", e.attempts[1].second)
        }
    }

    @Test fun tailnetHostsAndDialOrder() {
        assertTrue(PairingSession.isTailnetHost("100.101.2.3"))
        assertTrue(PairingSession.isTailnetHost("joinercode-mac.tail1234.ts.net"))
        assertTrue(!PairingSession.isTailnetHost("192.168.1.2") && !PairingSession.isTailnetHost("127.0.0.1"))
        assertEquals(listOf("100.64.0.1", "mac.tail1.ts.net"), PairingSession.dialOrder(listOf("mac.tail1.ts.net", "100.64.0.1")))
    }
}
