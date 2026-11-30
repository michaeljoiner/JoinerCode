package com.joinercode.android.remote

import com.joinercode.android.protocol.JoinerWire
import kotlinx.serialization.Serializable
import java.util.Base64
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/**
 * What a push from a computer carries once opened (RemotePush.swift): an AES-GCM sealed box, CryptoKit's
 * combined form (12-byte nonce, ciphertext, 16-byte tag), keyed with the push key from pairing. Kept so an
 * FCM path (see the README) can open the same payload the APNs path sends.
 */
@Serializable
data class PushContent(
    val title: String = "",
    val body: String = "",
    val threadID: String? = null,
    val category: String = "",
    val attentionID: String? = null,
    val attentionVersion: Int? = null,
    val sessionID: String? = null,
    val risk: String? = null,
    val options: List<Option> = emptyList(),
    val acceptsText: Boolean = false,
    val allowOptionID: String? = null,
    val denyOptionID: String? = null,
    val proposalID: String? = null,
) {
    @Serializable
    data class Option(val id: String, val label: String)

    companion object {
        fun open(sealedBase64: String, pushKey: ByteArray): PushContent? = runCatching {
            require(pushKey.size == 32)
            val combined = Base64.getDecoder().decode(sealedBase64)
            val c = Cipher.getInstance("AES/GCM/NoPadding")
            c.init(Cipher.DECRYPT_MODE, SecretKeySpec(pushKey, "AES"), GCMParameterSpec(128, combined, 0, 12))
            val plain = c.doFinal(combined, 12, combined.size - 12)
            JoinerWire.json.decodeFromString(serializer(), String(plain, Charsets.UTF_8))
        }.getOrNull()
    }
}

/**
 * A push as it arrives: the sealed body under "e" and, from computers that know about several, the id of
 * the computer that sent it in the clear under "c", so the phone picks that computer's push key.
 */
object PushEnvelope {
    const val SEALED = "e"
    const val COMPUTER = "c"

    /** Which computer sent it, and what it says. */
    data class Opened(val computerID: String, val content: PushContent)

    /**
     * `keys`: each paired computer's push key by id. With "c" naming a paired computer, only its key is
     * tried. Without "c" (computers from before it), each key is tried in turn and the first that opens wins.
     */
    fun open(data: Map<String, String?>, keys: Map<String, ByteArray>): Opened? {
        val sealed = data[SEALED]?.takeIf { it.isNotEmpty() } ?: return null
        val named = data[COMPUTER]?.takeIf { it.isNotEmpty() }
        val candidates = if (named != null && named in keys) listOf(named to keys.getValue(named)) else keys.toList()
        for ((id, key) in candidates) {
            PushContent.open(sealed, key)?.let { return Opened(id, it) }
        }
        return null
    }
}
