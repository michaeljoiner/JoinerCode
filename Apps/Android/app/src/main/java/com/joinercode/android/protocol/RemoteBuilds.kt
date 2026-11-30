@file:UseSerializers(InstantSerializer::class)

package com.joinercode.android.protocol

import kotlinx.serialization.Serializable
import kotlinx.serialization.UseSerializers
import java.time.Instant

// Remote builds on the wire (BuildHosts.swift, RemoteJobs.swift, docs/compute-hosts.md): the build
// computers a computer sends jobs to, their health, the jobs, and how a project routes its builds. Enums
// travel as raw strings, so a phase or mode a newer computer adds still decodes.

/** `ClientKind` (Wire.swift). A kind this build doesn't know reads as [CLI], as the Swift decoder does. */
enum class ClientKind(val raw: String) {
    MAC("mac"), IOS("ios"), WATCH("watch"), ANDROID("android"), CLI("cli"), HOOK("hook"), WINDOWS("windows");

    companion object {
        fun of(raw: String?): ClientKind = entries.firstOrNull { it.raw == raw } ?: CLI
    }
}

/** A build computer's saved settings. Phones only read these: the gateway refuses host edits from a phone. */
@Serializable
data class BuildHost(
    val name: String,
    val hostname: String = "",
    val user: String? = null,
    val keyPath: String? = null,
    val port: Int? = null,
    val enabled: Boolean = true,
    val remoteRoot: String? = null,
    /** "mac", "windows" or "linux"; null until first contact (hosts saved before it are Macs). */
    val os: String? = null,
    val shell: String? = null,
) {
    /** `user@host:port` for display. */
    val address: String get() = (user?.let { "$it@" } ?: "") + hostname + (port?.let { ":$it" } ?: "")
}

/** What the last look at a build computer found. */
@Serializable
data class BuildHostHealth(
    val name: String = "",
    val reachable: Boolean = false,
    val checkedAt: Instant = Instant.EPOCH,
    val error: String? = null,
    val xcodeVersion: String? = null,
    val xcodeBuild: String? = null,
    val freeDiskBytes: Long? = null,
    val memoryFreePercent: Int? = null,
    val memoryTotalBytes: Long? = null,
    val onACPower: Boolean? = null,
    val batteryPercent: Int? = null,
    /** nominal, throttled or warning. */
    val thermal: String? = null,
    val busyWith: String? = null,
    val busySince: Instant? = null,
    val home: String? = null,
    val warnings: List<String> = emptyList(),
    val os: String? = null,
    val osVersion: String? = null,
    val cpuCount: Int? = null,
    val cpuLoadPercent: Int? = null,
    /** Tool name to version (xcode, swift, cargo, dotnet, msvc, gradle, node, docker, go). Missing: not found. */
    val tools: Map<String, String>? = null,
    val mirrorBytes: Long? = null,
) {
    /** Reasons not to send it a job now, in the same words as `BuildHostHealth.blockers`. */
    val blockers: List<String> get() {
        if (!reachable) return listOf(error ?: "not reachable")
        val out = mutableListOf<String>()
        if (onACPower == false) out += "on battery"
        if (thermal == "warning") out += "too hot"
        memoryFreePercent?.let { if (it < 10) out += "memory is tight ($it% free)" }
        freeDiskBytes?.let { if (it < 5L * GB) out += "disk nearly full (${it / GB} GB free)" }
        return out
    }
    val healthy: Boolean get() = reachable && blockers.isEmpty()
    val idle: Boolean get() = healthy && busyWith == null

    companion object {
        const val GB = 1_073_741_824L
    }
}

/** One build computer as clients see it: settings, last health check and the job running there. */
@Serializable
data class BuildHostState(
    val host: BuildHost,
    val health: BuildHostHealth? = null,
    val activeJobID: String? = null,
) {
    val id: String get() = host.name
}

enum class RemoteJobPhase(val raw: String, val label: String, val finished: Boolean) {
    QUEUED("queued", "Queued", false),
    SYNCING("syncing", "Sending files", false),
    RUNNING("running", "Running", false),
    PULLING("pulling", "Bringing results back", false),
    SUCCEEDED("succeeded", "Succeeded", true),
    FAILED("failed", "Failed", true),
    CANCELLED("cancelled", "Cancelled", true),
    TIMED_OUT("timedOut", "Timed out", true);

    companion object {
        /** A phase this build doesn't know reads as running: still going, and Cancel stays offered. */
        fun of(raw: String): RemoteJobPhase = entries.firstOrNull { it.raw == raw } ?: RUNNING
    }
}

/** A build or test sent to a build computer. */
@Serializable
data class RemoteJob(
    val id: String,
    /** `BuildHost.name`. */
    val host: String = "",
    val projectID: String? = null,
    val sessionID: String? = null,
    val sessionTitle: String? = null,
    val label: String = "",
    val command: String = "",
    val cwd: String = "",
    val phase: String = "queued",
    val queuedAt: Instant = Instant.EPOCH,
    val startedAt: Instant? = null,
    val endedAt: Instant? = null,
    val exitCode: Int? = null,
    val syncFiles: Int? = null,
    val syncBytes: Long? = null,
    val pulled: List<String> = emptyList(),
    val error: String? = null,
    val tail: String? = null,
) {
    val jobPhase: RemoteJobPhase get() = RemoteJobPhase.of(phase)
}

enum class BuildRoutingMode(val raw: String) {
    LOCAL("local"), OFFER("offer"), PREFER("prefer"), ALWAYS("always");

    companion object {
        fun of(raw: String): BuildRoutingMode = entries.firstOrNull { it.raw == raw } ?: OFFER
    }
}

/** How a project's builds pick a computer. Null on a project means offer. */
@Serializable
data class BuildRouting(val mode: String = "offer", val host: String? = null) {
    val routingMode: BuildRoutingMode get() = BuildRoutingMode.of(mode)
}

/** One step of a build computer's setup check. */
@Serializable
data class BuildHostCheckStep(val id: String, val title: String = "", val ok: Boolean = false, val detail: String? = null)

/** Reply payload of `generateBuildHostKey` (Mac app only). */
@Serializable
data class BuildHostKey(val keyPath: String = "", val publicKey: String = "")

/** Reply payload of `remoteJobLog`: text from the asked byte on; ask again from `nextByte` until `done`. */
@Serializable
data class RemoteJobLogChunk(val text: String = "", val nextByte: Int = 0, val done: Boolean = false)
