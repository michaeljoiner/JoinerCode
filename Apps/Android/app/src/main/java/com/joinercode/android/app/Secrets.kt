package com.joinercode.android.app

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import com.joinercode.android.remote.X25519
import java.security.KeyStore
import java.util.Base64
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/**
 * The paired computers, this phone's device key for each and their push keys, in app-private preferences.
 * The keys are sealed with an AES key that lives in the Android Keystore and never leaves it, so a copy of
 * the preferences file alone opens nothing. Backups exclude all of it (data_extraction_rules.xml).
 */
class Secrets(context: Context) {
    private val prefs = context.getSharedPreferences("pairing", Context.MODE_PRIVATE)

    private val values = object : KeyValues {
        override fun get(key: String): String? = prefs.getString(key, null)
        override fun write(changes: Map<String, String?>) {
            prefs.edit().apply { changes.forEach { (k, v) -> if (v == null) remove(k) else putString(k, v) } }.apply()
        }
    }

    private val sealer = object : Sealer {
        override fun seal(plain: ByteArray): String {
            val c = Cipher.getInstance("AES/GCM/NoPadding")
            c.init(Cipher.ENCRYPT_MODE, wrappingKey())
            return Base64.getEncoder().encodeToString(c.iv + c.doFinal(plain))
        }

        override fun open(sealed: String): ByteArray? = runCatching {
            val all = Base64.getDecoder().decode(sealed)
            val c = Cipher.getInstance("AES/GCM/NoPadding")
            c.init(Cipher.DECRYPT_MODE, wrappingKey(), GCMParameterSpec(128, all, 0, 12))
            c.doFinal(all, 12, all.size - 12)
        }.getOrNull()
    }

    /** Every paired computer, in the owner's order. The first read moves a single-computer record into it. */
    val computers = ComputerList(values, sealer, X25519::generatePrivateKey)

    private fun wrappingKey(): SecretKey {
        val ks = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        (ks.getEntry(ALIAS, null) as? KeyStore.SecretKeyEntry)?.let { return it.secretKey }
        val gen = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore")
        gen.init(KeyGenParameterSpec.Builder(ALIAS, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256)
            .build())
        return gen.generateKey()
    }

    private companion object {
        const val ALIAS = "joinercode.pairing"
    }
}
