package com.joinercode.android.app

import com.joinercode.android.protocol.JoinerWire
import com.joinercode.android.remote.PairedMac
import kotlinx.serialization.Serializable
import kotlinx.serialization.builtins.ListSerializer

/** Where the pairing records live: app-private preferences in the app, a map in tests. */
interface KeyValues {
    fun get(key: String): String?
    /** Applies every change at once; a null value removes the key. */
    fun write(changes: Map<String, String?>)
}

/** Seals secrets at rest (an Android Keystore key in the app). */
interface Sealer {
    fun seal(plain: ByteArray): String
    fun open(sealed: String): ByteArray?
}

/** What a computer runs. Missing on the wire means a Mac. */
enum class Platform(val raw: String, val label: String) {
    MAC("mac", "Mac"), WINDOWS("windows", "Windows PC"), LINUX("linux", "Linux computer");

    companion object {
        fun of(raw: String?): Platform = entries.firstOrNull { it.raw == raw?.trim()?.lowercase() } ?: MAC
    }
}

/** One paired computer as stored: the pairing, the owner's settings for it and this phone's keys for it (sealed). */
@Serializable
data class StoredComputer(
    val mac: PairedMac,
    /** The owner's own name for it. Null shows the name the computer gave. */
    val displayName: String? = null,
    val notifications: Boolean = true,
    /** This phone's X25519 device key for this computer, sealed. Each computer has its own. */
    val deviceKey: String,
    /** The push key from pairing, sealed. */
    val pushKey: String? = null,
)

/** A paired computer without its keys: what screens and notifications read. */
data class Computer(
    val mac: PairedMac,
    val displayName: String? = null,
    val notifications: Boolean = true,
) {
    val id: String get() = mac.id
    val name: String get() = displayName?.takeIf { it.isNotBlank() } ?: mac.name
    val platform: Platform get() = Platform.of(mac.platform)

    companion object {
        fun of(s: StoredComputer) = Computer(s.mac, s.displayName, s.notifications)
    }
}

/**
 * The paired computers in the owner's order, keyed by the computer id (the fingerprint of its key, as the
 * iPhone's `PairedMac.id`). Plain Kotlin over [KeyValues] and [Sealer] so the JVM tests cover it.
 *
 * Builds before many computers kept one record: "mac", "pushKey" and "deviceKey". The first read moves
 * that record into the list with the same sealed device key, so the Mac still knows this phone and nobody
 * has to pair again.
 */
class ComputerList(private val kv: KeyValues, private val sealer: Sealer, private val newKey: () -> ByteArray) {
    private var cache: List<StoredComputer>? = null

    @Synchronized
    fun all(): List<StoredComputer> {
        cache?.let { return it }
        val stored = kv.get(COMPUTERS)?.let { runCatching { JoinerWire.json.decodeFromString(LIST, it) }.getOrNull() }
        val list = stored ?: migrate()
        cache = list
        return list
    }

    fun computers(): List<Computer> = all().map(Computer::of)

    fun find(id: String): StoredComputer? = all().firstOrNull { it.mac.id == id }

    /** This phone's key for the computer. One that no longer opens is replaced, as the single-computer build did. */
    @Synchronized
    fun deviceKey(id: String): ByteArray? {
        val c = find(id) ?: return null
        sealer.open(c.deviceKey)?.takeIf { it.size == 32 }?.let { return it }
        val key = newKey()
        save(all().map { if (it.mac.id == id) it.copy(deviceKey = sealer.seal(key)) else it })
        return key
    }

    fun pushKey(id: String): ByteArray? = find(id)?.pushKey?.let(sealer::open)

    /** Every computer's push key, in the owner's order, for pushes that don't say which computer sent them. */
    fun pushKeys(): Map<String, ByteArray> =
        all().mapNotNull { c -> c.pushKey?.let(sealer::open)?.let { c.mac.id to it } }.toMap(LinkedHashMap())

    /** The key to pair with: the one this computer already knows, or a new one for a new computer. */
    fun keyForPairing(id: String): ByteArray = deviceKey(id) ?: newKey()

    /**
     * After pairing: a computer already in the list keeps its place, name and switches and takes the new
     * addresses, name, device id and keys. A new one goes last. True when it was new.
     */
    @Synchronized
    fun upsertPaired(mac: PairedMac, deviceKey: ByteArray, pushKey: ByteArray?): Boolean {
        val list = all()
        val sealedKey = sealer.seal(deviceKey)
        val sealedPush = pushKey?.let(sealer::seal)
        val existing = list.indexOfFirst { it.mac.id == mac.id }
        if (existing >= 0) {
            save(list.mapIndexed { i, c -> if (i == existing) c.copy(mac = mac, deviceKey = sealedKey, pushKey = sealedPush ?: c.pushKey) else c })
            return false
        }
        save(list + StoredComputer(mac, deviceKey = sealedKey, pushKey = sealedPush))
        return true
    }

    /** A blank name goes back to the computer's own. */
    fun rename(id: String, name: String?) = edit(id) { it.copy(displayName = name?.trim()?.takeIf { n -> n.isNotEmpty() }) }

    fun setNotifications(id: String, on: Boolean) = edit(id) { it.copy(notifications = on) }

    /** Moves a computer to `index` in the owner's order (clamped). */
    @Synchronized
    fun move(id: String, index: Int) {
        val list = all().toMutableList()
        val from = list.indexOfFirst { it.mac.id == id }
        if (from < 0) return
        val c = list.removeAt(from)
        list.add(index.coerceIn(0, list.size), c)
        save(list)
    }

    /** Forgets one computer and its keys. The others, and their keys, are untouched. */
    @Synchronized
    fun forget(id: String) = save(all().filter { it.mac.id != id })

    @Synchronized
    private fun edit(id: String, change: (StoredComputer) -> StoredComputer) =
        save(all().map { if (it.mac.id == id) change(it) else it })

    private fun save(list: List<StoredComputer>, extra: Map<String, String?> = emptyMap()) {
        kv.write(mapOf(COMPUTERS to JoinerWire.json.encodeToString(LIST, list)) + extra)
        cache = list
    }

    private fun migrate(): List<StoredComputer> {
        val legacy = kv.get(LEGACY_MAC)?.let { runCatching { JoinerWire.json.decodeFromString(PairedMac.serializer(), it) }.getOrNull() }
        val list = if (legacy == null) emptyList() else listOf(StoredComputer(
            mac = legacy,
            // Kept sealed as it was: the same key, so the Mac still knows this phone.
            deviceKey = kv.get(LEGACY_DEVICE_KEY) ?: sealer.seal(newKey()),
            pushKey = kv.get(LEGACY_PUSH_KEY),
        ))
        save(list, mapOf(LEGACY_MAC to null, LEGACY_PUSH_KEY to null, LEGACY_DEVICE_KEY to null))
        return list
    }

    companion object {
        const val COMPUTERS = "computers"
        const val LEGACY_MAC = "mac"
        const val LEGACY_PUSH_KEY = "pushKey"
        const val LEGACY_DEVICE_KEY = "deviceKey"
        private val LIST = ListSerializer(StoredComputer.serializer())
    }
}
