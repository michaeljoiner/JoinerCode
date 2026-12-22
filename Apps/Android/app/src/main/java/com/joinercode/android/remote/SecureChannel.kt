package com.joinercode.android.remote

import com.joinercode.android.protocol.JoinerWire
import com.joinercode.android.protocol.RemoteMessage
import kotlinx.serialization.json.JsonObject
import java.io.ByteArrayOutputStream
import java.io.DataInputStream
import java.io.EOFException
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.net.InetSocketAddress
import java.net.Socket

class RemoteException(message: String) : IOException(message)

/** Handshake modes: the first byte of the first handshake frame, also bound into the prologue. */
enum class ChannelMode(val raw: Int) {
    NORMAL(1), PAIRING(2);

    val pattern: NoisePattern get() = if (this == NORMAL) NoisePattern.IK else NoisePattern.IK_PSK2
    fun prologue(): ByteArray = "JoinerCode/1".toByteArray() + byteArrayOf(raw.toByte())
}

/** Inner frames: 0x01 JSON `RemoteMessage`, 0x02 terminal bytes, 0x03 either of those deflated. */
sealed interface RemoteFrame {
    data class Message(val message: RemoteMessage) : RemoteFrame
    data class Terminal(val sessionID: String, val bytes: ByteArray) : RemoteFrame

    companion object {
        const val JSON: Byte = 0x01
        const val TERMINAL: Byte = 0x02
        const val PACKED: Byte = 0x03

        /** The inner frame of a deflated one (the Mac sends them when the hello asked); others unchanged. */
        fun unpacked(data: ByteArray, limit: Int = 16 * 1024 * 1024): ByteArray {
            if (data.isEmpty() || data[0] != PACKED) return data
            val inflater = java.util.zip.Inflater(true)
            try {
                inflater.setInput(data, 1, data.size - 1)
                val out = ByteArrayOutputStream(data.size * 4)
                val part = ByteArray(64 * 1024)
                while (!inflater.finished()) {
                    val n = inflater.inflate(part)
                    if (n == 0 && (inflater.needsInput() || inflater.needsDictionary())) throw RemoteException("malformed frame")
                    out.write(part, 0, n)
                    if (out.size() > limit) throw RemoteException("frame too large")
                }
                val frame = out.toByteArray()
                // One level only.
                if (frame.isEmpty() || frame[0] == PACKED) throw RemoteException("malformed frame")
                return frame
            } catch (e: java.util.zip.DataFormatException) {
                throw RemoteException("malformed frame")
            } finally {
                inflater.end()
            }
        }

        fun encode(m: RemoteMessage): ByteArray =
            byteArrayOf(JSON) + JoinerWire.json.encodeToString(JsonObject.serializer(), RemoteMessage.encode(m)).toByteArray()

        fun decode(data: ByteArray): RemoteFrame {
            if (data.isEmpty()) throw RemoteException("malformed frame")
            return when (data[0]) {
                JSON -> {
                    val el = JoinerWire.json.parseToJsonElement(String(data, 1, data.size - 1, Charsets.UTF_8))
                    Message(RemoteMessage.decode(el))
                }
                TERMINAL -> {
                    val n = data.getOrNull(1)?.toInt()?.and(0xff) ?: throw RemoteException("malformed frame")
                    if (data.size < 2 + n) throw RemoteException("malformed frame")
                    Terminal(String(data, 2, n, Charsets.UTF_8), data.copyOfRange(2 + n, data.size))
                }
                else -> throw RemoteException("malformed frame")
            }
        }
    }
}

/**
 * An established Noise transport on a TCP socket: 4-byte big-endian length prefix, one ChaChaPoly record per
 * frame (at most 65535 bytes), a logical message split across records with a "more" flag byte.
 * Reads block on the socket (no polling); `send` is serialized so nonces and bytes never reorder.
 */
class SecureChannel private constructor(
    private val socket: Socket,
    private val input: DataInputStream,
    private val output: OutputStream,
    split: NoiseSplit,
) {
    private val sendState = split.send
    private val receiveState = split.receive
    val handshakeHash: ByteArray = split.handshakeHash
    val remoteStatic: ByteArray = split.remoteStatic
    private val sendLock = Any()
    @Volatile var closed = false
        private set

    /**
     * When the last record arrived (ms), whole message or not. A big reply on a slow link takes many seconds
     * to finish; its records still prove the link is alive.
     */
    @Volatile var lastRecordAt = 0L
        private set

    fun send(message: ByteArray) {
        if (message.size > MAX_MESSAGE) throw RemoteException("frame too large")
        val out = ByteArrayOutputStream(message.size + (message.size / MAX_CHUNK + 1) * 24)
        synchronized(sendLock) {
            var offset = 0
            do {
                val end = minOf(offset + MAX_CHUNK, message.size)
                val more = end < message.size
                val record = ByteArray(1 + end - offset)
                record[0] = if (more) 1 else 0
                System.arraycopy(message, offset, record, 1, end - offset)
                val ct = sendState.encrypt(ByteArray(0), record)
                out.write(be32(ct.size)); out.write(ct)
                offset = end
            } while (offset < message.size)
            output.write(out.toByteArray())
            output.flush()
        }
    }

    fun send(m: RemoteMessage) = send(RemoteFrame.encode(m))

    /** Blocks until the next whole message arrives. */
    fun receive(): ByteArray {
        val assembled = ByteArrayOutputStream()
        while (true) {
            val ct = readRaw(input)
            val record = receiveState.decrypt(ByteArray(0), ct)
            lastRecordAt = System.currentTimeMillis()
            if (record.isEmpty()) throw RemoteException("malformed frame")
            assembled.write(record, 1, record.size - 1)
            if (assembled.size() > MAX_MESSAGE) throw RemoteException("frame too large")
            if (record[0].toInt() == 0) return assembled.toByteArray()
        }
    }

    fun receiveFrame(): RemoteFrame = RemoteFrame.decode(receive())

    /** 0 blocks until data or close. */
    fun setReadTimeout(ms: Int) { runCatching { socket.soTimeout = ms } }

    val remoteHost: String? get() = socket.inetAddress?.hostAddress

    fun close() {
        closed = true
        runCatching { socket.close() }
    }

    companion object {
        const val MAX_RECORD = 65535
        const val MAX_CHUNK = 65000
        const val MAX_MESSAGE = 16 * 1024 * 1024

        private fun be32(n: Int) = byteArrayOf((n ushr 24).toByte(), (n ushr 16).toByte(), (n ushr 8).toByte(), n.toByte())

        internal fun writeRaw(out: OutputStream, body: ByteArray) {
            if (body.size > MAX_RECORD) throw RemoteException("frame too large")
            out.write(be32(body.size) + body)
            out.flush()
        }

        internal fun readRaw(input: DataInputStream): ByteArray {
            val n = try { input.readInt() } catch (e: EOFException) { throw RemoteException("the computer closed the connection") }
            if (n < 0 || n > MAX_RECORD) throw RemoteException("frame too large")
            val b = ByteArray(n)
            input.readFully(b)
            return b
        }

        /** Opens TCP to `host:port` (Tailscale on the phone routes the 100.x address and MagicDNS name). */
        fun dial(host: String, port: Int, timeoutMs: Int): Socket {
            val s = Socket()
            s.tcpNoDelay = true
            s.keepAlive = true
            s.connect(InetSocketAddress(host, port), timeoutMs)
            return s
        }

        /**
         * Initiator side: sends the mode byte and message 1, reads message 2. `soTimeoutMs` bounds the wait
         * for the Mac's answer; it is cleared once the channel is up (reads then block until data or close).
         */
        fun connect(
            socket: Socket,
            mode: ChannelMode,
            staticKey: ByteArray,
            macPublicKey: ByteArray,
            psk: ByteArray? = null,
            payload: ByteArray = ByteArray(0),
            ephemeral: ByteArray? = null,
            soTimeoutMs: Int = 10_000,
        ): SecureChannel {
            val input = DataInputStream(socket.getInputStream().buffered(64 * 1024) as InputStream)
            val output = socket.getOutputStream()
            socket.soTimeout = soTimeoutMs
            val hs = NoiseHandshake(mode.pattern, true, mode.prologue(), staticKey, macPublicKey, psk, ephemeral)
            val m1 = hs.writeMessage(payload)
            writeRaw(output, byteArrayOf(mode.raw.toByte()) + m1)
            val m2 = try { readRaw(input) } catch (e: Exception) { throw RemoteException("secure handshake failed") }
            try { hs.readMessage(m2) } catch (e: Exception) { throw RemoteException("secure handshake failed") }
            socket.soTimeout = 0
            return SecureChannel(socket, input, output, hs.split())
        }
    }
}
