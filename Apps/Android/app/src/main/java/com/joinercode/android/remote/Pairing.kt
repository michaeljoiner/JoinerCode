package com.joinercode.android.remote

import com.joinercode.android.protocol.JoinerWire
import com.joinercode.android.protocol.RemoteMessage
import kotlinx.serialization.Serializable
import java.security.MessageDigest
import java.util.Base64

/**
 * What a computer's QR code carries: "JCPAIR1:" + base64url(JSON). The secret never leaves this object's
 * owner. `os` is "mac", "windows" or "linux"; codes from before it existed leave it out, which means a Mac.
 */
class PairingPayload(
    val macName: String,
    val macPublicKey: ByteArray,
    val hosts: List<String>,
    val port: Int,
    val secret: ByteArray,
    val expiresAtEpochSeconds: Long,
    val os: String? = null,
) {
    /** The id the computer will have once paired: its key's fingerprint. */
    val computerID: String get() = PairingCode.fingerprintHex(macPublicKey)

    @Serializable
    private class Wire(val v: Int, val name: String, val key: String, val hosts: List<String>, val port: Int, val secret: String, val exp: Long,
                       val os: String? = null)

    companion object {
        const val PREFIX = "JCPAIR1:"

        fun parse(qr: String): PairingPayload? {
            val t = qr.trim()
            if (!t.startsWith(PREFIX)) return null
            return runCatching {
                val raw = Base64.getUrlDecoder().decode(t.removePrefix(PREFIX).trimEnd('='))
                val w = JoinerWire.json.decodeFromString(Wire.serializer(), String(raw, Charsets.UTF_8))
                val key = Base64.getDecoder().decode(w.key)
                val secret = Base64.getDecoder().decode(w.secret)
                if (w.v != 1 || key.size != 32 || secret.size != 32 || w.hosts.isEmpty() || w.port !in 1..65535) null
                else PairingPayload(w.name, key, w.hosts, w.port, secret, w.exp, w.os?.trim()?.lowercase()?.takeIf { it.isNotEmpty() })
            }.getOrNull()
        }
    }
}

object PairingCode {
    /** Six digits from the final handshake hash; both screens show it. */
    fun code(handshakeHash: ByteArray): String {
        val d = MessageDigest.getInstance("SHA-256").digest("JoinerCode pairing code".toByteArray() + handshakeHash)
        var v = 0L
        for (i in 0 until 4) v = (v shl 8) or (d[i].toLong() and 0xff)
        return "%06d".format(v % 1_000_000)
    }

    /** First 8 bytes of SHA-256 of the key, as hex. The paired Mac's id; grouped in fours for display. */
    fun fingerprintHex(publicKey: ByteArray): String =
        MessageDigest.getInstance("SHA-256").digest(publicKey).take(8).joinToString("") { "%02x".format(it) }

    fun fingerprint(publicKey: ByteArray): String = fingerprintHex(publicKey).chunked(4).joinToString(" ")
}

@Serializable
data class PairedMac(
    val id: String,
    val name: String,
    /** Base64 of the Mac's static X25519 key. */
    val macPublicKey: String,
    val hosts: List<String>,
    val port: Int,
    val deviceID: String,
    /** "mac", "windows" or "linux", from the pairing code. Null (older records and codes) means a Mac. */
    val platform: String? = null,
) {
    val macKey: ByteArray get() = Base64.getDecoder().decode(macPublicKey)
}

class PairingRejected(reason: String) : Exception(reason)

/**
 * Phone side of pairing (Pairing.swift): connect, run the PSK handshake with the device info as payload,
 * send the proof. [code] is then ready to show; [awaitResult] blocks until the owner confirms on the Mac.
 * Returns the paired Mac and the push key (kept for a future push path).
 */
class PairingSession private constructor(private val channel: SecureChannel, private val payload: PairingPayload) {
    val code: String = PairingCode.code(channel.handshakeHash)

    fun awaitResult(): Pair<PairedMac, ByteArray> {
        try {
            while (true) {
                val f = channel.receiveFrame() as? RemoteFrame.Message ?: continue
                when (val m = f.message) {
                    is RemoteMessage.PairingAccepted -> {
                        val mac = PairedMac(
                            id = payload.computerID,
                            name = payload.macName,
                            macPublicKey = Base64.getEncoder().encodeToString(payload.macPublicKey),
                            hosts = payload.hosts, port = payload.port, deviceID = m.deviceID, platform = payload.os,
                        )
                        return mac to m.pushKey
                    }
                    is RemoteMessage.PairingRejected -> throw PairingRejected(m.reason)
                    else -> continue
                }
            }
        } finally {
            channel.close()
        }
    }

    fun cancel() = channel.close()

    companion object {
        @Serializable
        private class DeviceInfo(val name: String, val model: String?)

        /** Tailscale addresses (100.64.0.0/10) and MagicDNS names: only reachable with a tailnet on this phone. */
        fun isTailnetHost(host: String): Boolean {
            if (host.endsWith(".ts.net") || host.endsWith(".ts.net.")) return true
            val p = host.split(".").mapNotNull { it.toIntOrNull() }
            return p.size == 4 && p[0] == 100 && p[1] in 64..127
        }

        /** Literal addresses first: a name needs Tailscale's DNS as well as its routes. Otherwise the Mac's order. */
        fun dialOrder(hosts: List<String>): List<String> =
            hosts.sortedBy { h -> if (h.split(".").let { it.size == 4 && it.all { p -> p.toIntOrNull() != null } }) 0 else 1 }

        /**
         * Blocking. Tries each host; `onAttempt` hears which. When none answers, throws [PairingUnreachable]
         * with every host and its error, so the screen can say exactly what failed.
         */
        fun start(payload: PairingPayload, deviceName: String, model: String?, deviceKey: ByteArray, nowEpochSeconds: Long,
                  onAttempt: (String) -> Unit = {}, log: (String) -> Unit = {}): PairingSession {
            if (payload.expiresAtEpochSeconds <= nowEpochSeconds) throw PairingRejected("This pairing code expired. Make a new one on the computer (codes last two minutes).")
            val info = JoinerWire.json.encodeToString(DeviceInfo.serializer(), DeviceInfo(deviceName, model)).toByteArray()
            val attempts = ArrayList<Pair<String, String>>()
            for (host in dialOrder(payload.hosts)) {
                onAttempt(host)
                log("pairing: dialing $host:${payload.port}")
                val socket = try {
                    SecureChannel.dial(host, payload.port, 8_000)
                } catch (e: Exception) {
                    val why = describe(e)
                    log("pairing: $host failed: $why")
                    attempts += host to why
                    continue
                }
                try {
                    val ch = SecureChannel.connect(socket, ChannelMode.PAIRING, deviceKey, payload.macPublicKey, payload.secret, info)
                    ch.send(RemoteMessage.PairingProof)
                    log("pairing: handshake done with $host")
                    return PairingSession(ch, payload)
                } catch (e: Exception) {
                    runCatching { socket.close() }
                    log("pairing: handshake with $host failed: ${e.message}")
                    // The Mac answered but the handshake failed: an expired or used code, or another Tailscale user.
                    throw PairingRejected("Reached the computer at $host, but it refused the pairing. The code may have expired or been used, " +
                        "or this phone's Tailscale is signed in to a different account than the computer. Make a new code and try again.")
                }
            }
            throw PairingUnreachable(attempts, payload.port)
        }

        fun describe(e: Exception): String = when (e) {
            is java.net.UnknownHostException -> "name not found"
            is java.net.SocketTimeoutException -> "no answer in 8 s"
            is java.net.NoRouteToHostException -> "no route to host"
            is java.net.ConnectException -> e.message?.substringAfterLast(": ")?.ifBlank { null } ?: "connection refused"
            else -> e.message ?: e.javaClass.simpleName
        }
    }
}

/** No host in the offer answered. `attempts`: each host and why it failed. */
class PairingUnreachable(val attempts: List<Pair<String, String>>, val port: Int) :
    Exception("Couldn't reach the computer: " + attempts.joinToString("; ") { "${it.first}:$port ${it.second}" })
