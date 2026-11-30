package com.joinercode.android

import com.joinercode.android.app.Computer
import com.joinercode.android.app.ComputerList
import com.joinercode.android.app.KeyValues
import com.joinercode.android.app.Platform
import com.joinercode.android.app.Sealer
import com.joinercode.android.protocol.JoinerWire
import com.joinercode.android.protocol.ServerEvent
import com.joinercode.android.remote.PairedMac
import com.joinercode.android.remote.PairingPayload
import com.joinercode.android.remote.PushContent
import com.joinercode.android.remote.PushEnvelope
import com.joinercode.android.store.ClientStore
import kotlinx.serialization.json.Json
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.security.SecureRandom
import java.util.Base64
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/** The phone's list of computers, the migration from one computer, push routing and the new wire fields. */
class ManyComputersTest {
    private class MapValues(val map: MutableMap<String, String> = mutableMapOf()) : KeyValues {
        var writes = 0
        override fun get(key: String) = map[key]
        override fun write(changes: Map<String, String?>) {
            writes++
            changes.forEach { (k, v) -> if (v == null) map.remove(k) else map[k] = v }
        }
    }

    /** Reversible and visible, so a test can see which key is stored. */
    private object PlainSealer : Sealer {
        override fun seal(plain: ByteArray): String = "sealed:" + Base64.getEncoder().encodeToString(plain)
        override fun open(sealed: String): ByteArray? =
            sealed.removePrefix("sealed:").takeIf { sealed.startsWith("sealed:") }?.let { Base64.getDecoder().decode(it) }
    }

    private var next = 0
    private fun newKey() = ByteArray(32) { (++next).toByte() }

    private fun mac(id: String, name: String = id, platform: String? = null, hosts: List<String> = listOf("100.64.0.1")) =
        PairedMac(id, name, Base64.getEncoder().encodeToString(ByteArray(32) { id.hashCode().toByte() }), hosts, 7878, "dev-$id", platform)

    private fun list(kv: MapValues) = ComputerList(kv, PlainSealer, ::newKey)

    @Test fun migratesTheSingleComputerRecordKeepingItsKeys() {
        val legacyDevice = ByteArray(32) { 9 }
        val kv = MapValues(mutableMapOf(
            ComputerList.LEGACY_MAC to JoinerWire.json.encodeToString(PairedMac.serializer(), mac("abc", "Studio")),
            ComputerList.LEGACY_DEVICE_KEY to PlainSealer.seal(legacyDevice),
            ComputerList.LEGACY_PUSH_KEY to PlainSealer.seal(ByteArray(32) { 4 }),
        ))
        val computers = list(kv).computers()
        assertEquals(listOf("abc"), computers.map { it.id })
        assertEquals("Studio", computers.single().name)
        assertTrue(computers.single().notifications)
        assertEquals(Platform.MAC, computers.single().platform)
        assertNull(kv.map[ComputerList.LEGACY_MAC])
        assertNull(kv.map[ComputerList.LEGACY_DEVICE_KEY])
        assertNull(kv.map[ComputerList.LEGACY_PUSH_KEY])
        assertEquals(1, kv.writes)

        // A fresh list (the next launch) reads the migrated record and the same device key.
        val again = list(kv)
        assertArrayEquals(legacyDevice, again.deviceKey("abc"))
        assertArrayEquals(ByteArray(32) { 4 }, again.pushKey("abc"))
        assertEquals(1, kv.writes)
    }

    @Test fun noLegacyRecordMeansAnEmptyList() {
        val kv = MapValues()
        assertTrue(list(kv).all().isEmpty())
        assertEquals("[]", kv.map[ComputerList.COMPUTERS])
    }

    @Test fun eachComputerHasItsOwnKeysAndRescanningUpdatesInPlace() {
        val kv = MapValues()
        val l = list(kv)
        assertTrue(l.upsertPaired(mac("a"), newKey(), ByteArray(32) { 1 }))
        assertTrue(l.upsertPaired(mac("b", platform = "windows"), newKey(), ByteArray(32) { 2 }))
        assertFalse(l.deviceKey("a")!!.contentEquals(l.deviceKey("b")!!))
        l.rename("a", "Desk")
        l.setNotifications("a", false)

        // Rescanning "a" from a new address: same place, same name and switch, new hosts, no duplicate.
        val key = l.keyForPairing("a")
        assertArrayEquals(l.deviceKey("a"), key)
        assertFalse(l.upsertPaired(mac("a", hosts = listOf("100.64.0.9")), key, null))
        val all = list(kv).computers()
        assertEquals(listOf("a", "b"), all.map { it.id })
        assertEquals("Desk", all[0].name)
        assertFalse(all[0].notifications)
        assertEquals(listOf("100.64.0.9"), all[0].mac.hosts)
        assertArrayEquals(ByteArray(32) { 1 }, list(kv).pushKey("a"))
        assertEquals(Platform.WINDOWS, all[1].platform)

        // A new computer gets a new key.
        assertNull(l.find("c"))
        assertFalse(l.keyForPairing("c").contentEquals(l.deviceKey("a")!!))
    }

    @Test fun renameMoveAndForget() {
        val l = list(MapValues())
        listOf("a", "b", "c").forEach { l.upsertPaired(mac(it), newKey(), null) }
        l.move("c", 0)
        assertEquals(listOf("c", "a", "b"), l.all().map { it.mac.id })
        l.move("c", 99)
        assertEquals(listOf("a", "b", "c"), l.all().map { it.mac.id })
        l.rename("b", "  ")
        assertEquals("b", Computer.of(l.find("b")!!).name)
        val keyA = l.deviceKey("a")
        l.forget("b")
        assertEquals(listOf("a", "c"), l.all().map { it.mac.id })
        assertArrayEquals(keyA, l.deviceKey("a"))
    }

    @Test fun aKeyThatNoLongerOpensIsReplaced() {
        val kv = MapValues()
        val l = list(kv)
        l.upsertPaired(mac("a"), newKey(), null)
        kv.map[ComputerList.COMPUTERS] = kv.map.getValue(ComputerList.COMPUTERS).replace(Regex("\"deviceKey\":\"[^\"]*\""), "\"deviceKey\":\"junk\"")
        val fresh = list(kv).deviceKey("a")
        assertEquals(32, fresh?.size)
        assertArrayEquals(fresh, list(kv).deviceKey("a"))
    }

    private fun sealPush(content: PushContent, key: ByteArray): String {
        val iv = ByteArray(12).also(SecureRandom()::nextBytes)
        val c = Cipher.getInstance("AES/GCM/NoPadding")
        c.init(Cipher.ENCRYPT_MODE, SecretKeySpec(key, "AES"), GCMParameterSpec(128, iv))
        val body = c.doFinal(JoinerWire.json.encodeToString(PushContent.serializer(), content).toByteArray())
        return Base64.getEncoder().encodeToString(iv + body)
    }

    @Test fun pushesOpenWithTheNamedComputersKeyOrAnyKey() {
        val keys = linkedMapOf("a" to ByteArray(32) { 1 }, "b" to ByteArray(32) { 2 })
        val sealed = sealPush(PushContent(title = "Needs you"), keys.getValue("b"))

        val named = PushEnvelope.open(mapOf("e" to sealed, "c" to "b"), keys)
        assertEquals("b", named?.computerID)
        assertEquals("Needs you", named?.content?.title)

        // Older computers send no "c": each key is tried.
        assertEquals("b", PushEnvelope.open(mapOf("e" to sealed), keys)?.computerID)
        // A "c" this phone doesn't know falls back to trying each key.
        assertEquals("b", PushEnvelope.open(mapOf("e" to sealed, "c" to "zzz"), keys)?.computerID)
        // The wrong computer named: its key doesn't open it.
        assertNull(PushEnvelope.open(mapOf("e" to sealed, "c" to "a"), keys))
        assertNull(PushEnvelope.open(mapOf("c" to "b"), keys))
    }

    private fun qr(json: String) = PairingPayload.PREFIX + Base64.getUrlEncoder().withoutPadding().encodeToString(json.toByteArray())

    private val key32 = Base64.getEncoder().encodeToString(ByteArray(32) { 3 })

    @Test fun pairingCodeCarriesTheOperatingSystem() {
        val old = PairingPayload.parse(qr("""{"v":1,"name":"Mac mini","key":"$key32","hosts":["100.64.0.1"],"port":7878,"secret":"$key32","exp":1}"""))
        assertNotNull(old)
        assertNull(old!!.os)
        assertEquals(Platform.MAC, Platform.of(old.os))

        val pc = PairingPayload.parse(qr("""{"v":1,"name":"Desk","key":"$key32","hosts":["100.64.0.2"],"port":7878,"secret":"$key32","exp":1,"os":" Windows ","later":true}"""))
        assertEquals("windows", pc?.os)
        assertEquals(Platform.WINDOWS, Platform.of(pc?.os))
        assertEquals(Platform.LINUX, Platform.of("linux"))
        assertEquals(Platform.MAC, Platform.of("beos"))
    }

    @Test fun snapshotCarriesTheHostAndIgnoresNewFields() {
        val e = ServerEvent.decode(Json.parseToJsonElement(
            """{"snapshot":{"_0":{"projects":[],"accounts":[],"sessions":[],"attention":[],"harnesses":[],
               "host":{"os":"windows","osVersion":"Windows 11 Pro","name":"desk","arch":"x86_64","gpu":"later"},
               "gpuHosts":[{"id":"x"}]}}}"""))
        val host = (e as ServerEvent.Snapshot).state.host
        assertEquals("windows", host?.os)
        assertEquals("Windows 11 Pro", host?.osVersion)
        assertEquals("x86_64", host?.arch)

        val store = ClientStore {}
        store.apply(e)
        assertEquals("desk", store.state.value.host?.name)
        val older = ServerEvent.decode(Json.parseToJsonElement(
            """{"snapshot":{"_0":{"projects":[],"accounts":[],"sessions":[],"attention":[],"harnesses":[]}}}"""))
        assertNull((older as ServerEvent.Snapshot).state.host)
    }

    @Test fun remoteBuildEventsUpdateTheStore() {
        val store = ClientStore {}
        store.apply(ServerEvent.decode(Fixtures.json("event.snapshotHost")))
        val fromSnapshot = store.state.value
        assertTrue(fromSnapshot.buildHosts!!.isNotEmpty())
        assertTrue(fromSnapshot.remoteJobs.isNotEmpty())

        store.apply(ServerEvent.decode(Fixtures.json("event.buildHosts")))
        assertEquals("studio", store.state.value.buildHosts!!.first().id)

        store.apply(ServerEvent.decode(Fixtures.json("event.remoteJobUpsertedQueued")))
        store.apply(ServerEvent.decode(Fixtures.json("event.remoteJobUpserted")))
        val jobs = store.state.value.remoteJobs
        assertEquals("job2", jobs.first().id) // newest first
        assertEquals("succeeded", store.state.value.remoteJob("job1")!!.phase)
        assertEquals(1, jobs.count { it.id == "job1" })

        // Output is for the log screen only; the store keeps no copy.
        val before = store.state.value
        store.apply(ServerEvent.decode(Fixtures.json("event.remoteJobOutput")))
        assertEquals(before, store.state.value)
        // A snapshot without build fields (older computers) keeps what the phone loaded.
        store.apply(ServerEvent.decode(Fixtures.json("event.snapshot")))
        assertNotNull(store.state.value.buildHosts)
    }
}
