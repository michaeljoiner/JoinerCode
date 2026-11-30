package com.joinercode.android

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonElement

/**
 * The shared wire fixtures, `Tests/Fixtures/wire.tsv` at the repo root, written by the Swift encoders over the real
 * JoinerProtocol types (see `Tests/Fixtures/README.md` for the names and how to regenerate). Gradle adds that
 * folder to the test resources, so this reads the repo's file, not a copy.
 */
object Fixtures {
    private val all: Map<String, String> by lazy {
        // LinkedHashMap from associate keeps the file order.
        val text = Fixtures::class.java.getResource("/wire.tsv")!!.readText()
        text.lines().filter { it.contains('\t') }.associate { it.substringBefore('\t') to it.substringAfter('\t') }
    }

    /** Every line, in file order. */
    val names: List<String> get() = all.keys.toList()

    operator fun get(name: String): String = all[name] ?: error("no fixture $name")
    fun json(name: String): JsonElement = Json.parseToJsonElement(get(name))
}

fun unhex(s: String): ByteArray = ByteArray(s.length / 2) { s.substring(it * 2, it * 2 + 2).toInt(16).toByte() }
fun ByteArray.hex(): String = joinToString("") { "%02x".format(it) }
