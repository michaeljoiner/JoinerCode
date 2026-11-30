package com.joinercode.android.protocol

import kotlinx.serialization.KSerializer
import kotlinx.serialization.descriptors.PrimitiveKind
import kotlinx.serialization.descriptors.PrimitiveSerialDescriptor
import kotlinx.serialization.encoding.Decoder
import kotlinx.serialization.encoding.Encoder
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonPrimitive
import java.time.Instant
import java.time.format.DateTimeFormatter
import java.time.temporal.ChronoUnit

// The wire format of Sources/JoinerProtocol (JoinerWire): JSON with ISO 8601 dates in seconds
// ("2026-11-06T21:20:00Z"), optionals left out when nil, and Swift's synthesized enum coding:
// `{"caseName":{"label":value,"_0":unlabeled}}`.

object JoinerWire {
    const val VERSION = 1

    /** Lenient on input so a newer Mac's fields or values never make a whole message unreadable. */
    val json = Json {
        ignoreUnknownKeys = true
        explicitNulls = false
        coerceInputValues = true
        encodeDefaults = true
        isLenient = false
    }
}

/** Swift's `.iso8601` date strategy: whole seconds, "Z". Reads fractional seconds and offsets too. */
object InstantSerializer : KSerializer<Instant> {
    override val descriptor = PrimitiveSerialDescriptor("Instant", PrimitiveKind.STRING)
    override fun serialize(encoder: Encoder, value: Instant) =
        encoder.encodeString(DateTimeFormatter.ISO_INSTANT.format(value.truncatedTo(ChronoUnit.SECONDS)))
    override fun deserialize(decoder: Decoder): Instant = parseInstant(decoder.decodeString())
}

fun parseInstant(s: String): Instant =
    runCatching { Instant.parse(s) }.getOrElse {
        runCatching { java.time.OffsetDateTime.parse(s).toInstant() }.getOrDefault(Instant.EPOCH)
    }

internal val JsonElement.stringOrNull: String? get() = (this as? JsonPrimitive)?.takeIf { it.isString }?.contentOrNull

/** The one case key of a Swift enum value and its body. */
internal fun JsonObject.swiftCase(): Pair<String, JsonObject>? {
    val key = keys.singleOrNull() ?: return null
    val body = this[key] as? JsonObject ?: JsonObject(emptyMap())
    return key to body
}

internal fun JsonObject.str(key: String): String? = this[key]?.let { runCatching { it.jsonPrimitive.contentOrNull }.getOrNull() }
