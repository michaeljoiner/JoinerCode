package com.joinercode.android.remote

import java.security.MessageDigest
import javax.crypto.Cipher
import javax.crypto.Mac
import javax.crypto.spec.IvParameterSpec
import javax.crypto.spec.SecretKeySpec

// Noise (revision 34), the two handshakes JoinerRemoteKit/Noise.swift uses:
//   Noise_IK_25519_ChaChaPoly_SHA256       normal connections (the phone knows the Mac's static key)
//   Noise_IKpsk2_25519_ChaChaPoly_SHA256   pairing, with the 32-byte pairing secret as the PSK

class NoiseException(message: String) : Exception(message)

enum class NoisePattern(val protocolName: String, val usesPSK: Boolean) {
    IK("Noise_IK_25519_ChaChaPoly_SHA256", false),
    IK_PSK2("Noise_IKpsk2_25519_ChaChaPoly_SHA256", true);

    internal enum class Token { E, S, EE, ES, SE, SS, PSK }

    /** After the pre-message `<- s`. Even indexes are written by the initiator. */
    internal val messages: List<List<Token>> get() = when (this) {
        IK -> listOf(listOf(Token.E, Token.ES, Token.S, Token.SS), listOf(Token.E, Token.EE, Token.SE))
        IK_PSK2 -> listOf(listOf(Token.E, Token.ES, Token.S, Token.SS), listOf(Token.E, Token.EE, Token.SE, Token.PSK))
    }
}

/** ChaCha20-Poly1305 through the platform provider (Conscrypt on Android, SunJCE on the JVM). */
internal object ChaChaPoly {
    private val transformation: String by lazy {
        listOf("ChaCha20/Poly1305/NoPadding", "ChaCha20-Poly1305").first { name ->
            runCatching { Cipher.getInstance(name) }.isSuccess
        }
    }

    fun seal(key: ByteArray, nonce: ByteArray, ad: ByteArray, plaintext: ByteArray): ByteArray {
        val c = Cipher.getInstance(transformation)
        c.init(Cipher.ENCRYPT_MODE, SecretKeySpec(key, "ChaCha20"), IvParameterSpec(nonce))
        if (ad.isNotEmpty()) c.updateAAD(ad)
        return c.doFinal(plaintext)
    }

    fun open(key: ByteArray, nonce: ByteArray, ad: ByteArray, ciphertext: ByteArray): ByteArray {
        val c = Cipher.getInstance(transformation)
        c.init(Cipher.DECRYPT_MODE, SecretKeySpec(key, "ChaCha20"), IvParameterSpec(nonce))
        if (ad.isNotEmpty()) c.updateAAD(ad)
        return try { c.doFinal(ciphertext) } catch (e: Exception) { throw NoiseException("decrypt failed") }
    }
}

class NoiseCipherState(private var key: ByteArray? = null) {
    var nonce: Long = 0
        private set
    val hasKey: Boolean get() = key != null

    fun setKey(k: ByteArray) { key = k; nonce = 0 }

    /** 4 zero bytes, then the counter little-endian. */
    private fun nonceBytes(): ByteArray {
        val b = ByteArray(12)
        var n = nonce
        for (i in 4 until 12) { b[i] = (n and 0xff).toByte(); n = n ushr 8 }
        return b
    }

    fun encrypt(ad: ByteArray, plaintext: ByteArray): ByteArray {
        val k = key ?: return plaintext
        if (nonce == -1L) throw NoiseException("nonce exhausted")
        val out = ChaChaPoly.seal(k, nonceBytes(), ad, plaintext)
        nonce++
        return out
    }

    fun decrypt(ad: ByteArray, ciphertext: ByteArray): ByteArray {
        val k = key ?: return ciphertext
        if (nonce == -1L) throw NoiseException("nonce exhausted")
        if (ciphertext.size < 16) throw NoiseException("decrypt failed")
        val out = ChaChaPoly.open(k, nonceBytes(), ad, ciphertext)
        nonce++
        return out
    }
}

internal class NoiseSymmetricState(protocolName: String) {
    var ck: ByteArray
    var h: ByteArray
    val cipher = NoiseCipherState()

    init {
        val name = protocolName.toByteArray()
        h = if (name.size <= 32) name.copyOf(32) else sha256(name)
        ck = h.copyOf()
    }

    fun mixHash(data: ByteArray) { h = sha256(h + data) }

    fun mixKey(ikm: ByteArray) {
        val (c, k, _) = hkdf(ck, ikm)
        ck = c
        cipher.setKey(k)
    }

    fun mixKeyAndHash(ikm: ByteArray) {
        val (c, t, k) = hkdf(ck, ikm)
        ck = c
        mixHash(t)
        cipher.setKey(k)
    }

    fun encryptAndHash(plaintext: ByteArray): ByteArray {
        val ct = cipher.encrypt(h, plaintext)
        mixHash(ct)
        return ct
    }

    fun decryptAndHash(ciphertext: ByteArray): ByteArray {
        val pt = cipher.decrypt(h, ciphertext)
        mixHash(ciphertext)
        return pt
    }

    fun split(): Pair<NoiseCipherState, NoiseCipherState> {
        val (k1, k2, _) = hkdf(ck, ByteArray(0))
        return NoiseCipherState(k1) to NoiseCipherState(k2)
    }

    companion object {
        fun sha256(d: ByteArray): ByteArray = MessageDigest.getInstance("SHA-256").digest(d)
        fun hmac(key: ByteArray, data: ByteArray): ByteArray =
            Mac.getInstance("HmacSHA256").apply { init(SecretKeySpec(key, "HmacSHA256")) }.doFinal(data)

        fun hkdf(ck: ByteArray, ikm: ByteArray): Triple<ByteArray, ByteArray, ByteArray> {
            val temp = hmac(ck, ikm)
            val o1 = hmac(temp, byteArrayOf(1))
            val o2 = hmac(temp, o1 + byteArrayOf(2))
            val o3 = hmac(temp, o2 + byteArrayOf(3))
            return Triple(o1, o2, o3)
        }
    }
}

class NoiseSplit(val send: NoiseCipherState, val receive: NoiseCipherState, val handshakeHash: ByteArray, val remoteStatic: ByteArray)

/** One handshake. Not thread safe: drive it from one coroutine. */
class NoiseHandshake(
    val pattern: NoisePattern,
    val isInitiator: Boolean,
    prologue: ByteArray,
    private val staticKey: ByteArray,
    remoteStatic: ByteArray? = null,
    private val psk: ByteArray? = null,
    private val fixedEphemeral: ByteArray? = null,
) {
    private val symmetric = NoiseSymmetricState(pattern.protocolName)
    private val sPub = X25519.publicKey(staticKey)
    private var e: ByteArray? = null
    private var rs: ByteArray? = null
    private var re: ByteArray? = null
    private var index = 0

    init {
        if (pattern.usesPSK && (psk == null || psk.size != 32)) throw NoiseException("missing key")
        symmetric.mixHash(prologue)
        if (isInitiator) {
            if (remoteStatic == null || remoteStatic.size != 32) throw NoiseException("missing key")
            rs = remoteStatic
            symmetric.mixHash(remoteStatic)
        } else {
            symmetric.mixHash(sPub)
        }
    }

    val isComplete: Boolean get() = index >= pattern.messages.size
    val handshakeHash: ByteArray get() = symmetric.h
    val remoteStaticKey: ByteArray? get() = rs

    private val myTurn: Boolean get() = (index % 2 == 0) == isInitiator

    private fun dh(priv: ByteArray?, pub: ByteArray?): ByteArray {
        if (priv == null || pub == null) throw NoiseException("missing key")
        return try { X25519.sharedSecret(priv, pub) } catch (e: IllegalArgumentException) { throw NoiseException("bad key") }
    }

    private fun mixToken(t: NoisePattern.Token) {
        when (t) {
            NoisePattern.Token.EE -> symmetric.mixKey(dh(e, re))
            NoisePattern.Token.ES -> symmetric.mixKey(if (isInitiator) dh(e, rs) else dh(staticKey, re))
            NoisePattern.Token.SE -> symmetric.mixKey(if (isInitiator) dh(staticKey, re) else dh(e, rs))
            NoisePattern.Token.SS -> symmetric.mixKey(dh(staticKey, rs))
            NoisePattern.Token.PSK -> symmetric.mixKeyAndHash(psk ?: throw NoiseException("missing key"))
            else -> error("not a DH token")
        }
    }

    fun writeMessage(payload: ByteArray = ByteArray(0)): ByteArray {
        if (isComplete || !myTurn) throw NoiseException("wrong state")
        var out = ByteArray(0)
        for (t in pattern.messages[index]) {
            when (t) {
                NoisePattern.Token.E -> {
                    val key = fixedEphemeral ?: X25519.generatePrivateKey()
                    e = key
                    val pub = X25519.publicKey(key)
                    out += pub
                    symmetric.mixHash(pub)
                    if (pattern.usesPSK) symmetric.mixKey(pub)
                }
                NoisePattern.Token.S -> out += symmetric.encryptAndHash(sPub)
                else -> mixToken(t)
            }
        }
        out += symmetric.encryptAndHash(payload)
        index++
        return out
    }

    fun readMessage(message: ByteArray): ByteArray {
        if (isComplete || myTurn) throw NoiseException("wrong state")
        var pos = 0
        fun take(n: Int): ByteArray {
            if (message.size - pos < n) throw NoiseException("malformed message")
            return message.copyOfRange(pos, pos + n).also { pos += n }
        }
        for (t in pattern.messages[index]) {
            when (t) {
                NoisePattern.Token.E -> {
                    val raw = take(32)
                    re = raw
                    symmetric.mixHash(raw)
                    if (pattern.usesPSK) symmetric.mixKey(raw)
                }
                NoisePattern.Token.S -> {
                    val raw = take(if (symmetric.cipher.hasKey) 48 else 32)
                    rs = symmetric.decryptAndHash(raw)
                }
                else -> mixToken(t)
            }
        }
        val payload = symmetric.decryptAndHash(message.copyOfRange(pos, message.size))
        index++
        return payload
    }

    fun split(): NoiseSplit {
        val r = rs
        if (!isComplete || r == null) throw NoiseException("wrong state")
        val (c1, c2) = symmetric.split()
        return NoiseSplit(if (isInitiator) c1 else c2, if (isInitiator) c2 else c1, symmetric.h, r)
    }
}
