package com.joinercode.android.protocol

import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.decodeFromJsonElement
import kotlinx.serialization.json.encodeToJsonElement
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.longOrNull
import kotlinx.serialization.json.put
import java.util.Base64
import java.util.UUID

/** `ServerEvent` (Wire.swift), the cases a phone sees. Anything else decodes as [Unknown] and is skipped. */
sealed interface ServerEvent {
    data class Snapshot(val state: FullState) : ServerEvent
    data class ProjectUpserted(val project: Project) : ServerEvent
    data class ProjectRemoved(val id: String) : ServerEvent
    data class AccountUpserted(val account: Account) : ServerEvent
    data class AccountRemoved(val id: String) : ServerEvent
    data class TaskUpserted(val task: BoardTask) : ServerEvent
    data class TaskRemoved(val id: String) : ServerEvent
    data class SessionUpserted(val session: Session) : ServerEvent
    data class SessionRemoved(val id: String) : ServerEvent
    data class AttentionRaised(val attention: Attention) : ServerEvent
    data class AttentionResolved(val id: String, val by: String?) : ServerEvent {
        val byKind: ClientKind get() = ClientKind.of(by)
    }
    data class Harnesses(val list: List<HarnessInfo>) : ServerEvent
    data class Reply(val requestID: String, val ok: Boolean, val error: String?, val payloadJSON: String?) : ServerEvent
    data class ProposalUpserted(val proposal: Proposal) : ServerEvent
    data class ProposalRemoved(val id: String) : ServerEvent
    data class TurnsChanged(val sessionID: String) : ServerEvent
    data class Subagents(val sessionID: String, val list: List<Subagent>) : ServerEvent
    data class SubagentTurnsChanged(val sessionID: String, val subagentID: String) : ServerEvent
    data class Delivery(val delivery: MessageDelivery) : ServerEvent
    data class Turn(val marker: TurnMarker) : ServerEvent
    data class Notification(val notification: AgentNotification) : ServerEvent
    /** Full replacement of the build computer list. */
    data class BuildHosts(val hosts: List<BuildHostState>) : ServerEvent
    data class RemoteJobUpserted(val job: RemoteJob) : ServerEvent
    /** Output of a watched job, base64 on the wire. */
    data class RemoteJobOutput(val jobID: String, val data: String) : ServerEvent {
        val bytes: ByteArray get() = runCatching { Base64.getDecoder().decode(data) }.getOrDefault(ByteArray(0))
    }
    /** Reader v2 push: a coalesced Reader page, which may be a delta page ([ReadableTurnsPage.expanded]). */
    data class ReaderDelta(val sessionID: String, val seq: Int, val page: ReadableTurnsPage) : ServerEvent
    /** The daemon's handshake. A phone's gateway doesn't forward it, so [features] only arrives on a direct link. */
    data class Welcome(val daemonVersion: String, val wireVersion: Int, val features: List<String>?) : ServerEvent
    /** A tournament run started or changed. */
    data class TournamentUpdated(val run: TournamentRunSummary) : ServerEvent
    /** A page was saved to the Showcase, or saved again. Its content comes with `readPage`. */
    data class PageUpserted(val page: SavedPage) : ServerEvent
    data class PageRemoved(val id: String) : ServerEvent
    data class Unknown(val name: String) : ServerEvent

    companion object {
        private val json = JoinerWire.json

        fun decode(element: JsonElement): ServerEvent {
            val (name, b) = (element as? JsonObject)?.swiftCase() ?: return Unknown("?")
            return runCatching {
                when (name) {
                    "snapshot" -> Snapshot(json.decodeFromJsonElement(b.getValue("_0")))
                    "projectUpserted" -> ProjectUpserted(json.decodeFromJsonElement(b.getValue("_0")))
                    "projectRemoved" -> ProjectRemoved(b.str("id")!!)
                    "accountUpserted" -> AccountUpserted(json.decodeFromJsonElement(b.getValue("_0")))
                    "accountRemoved" -> AccountRemoved(b.str("id")!!)
                    "taskUpserted" -> TaskUpserted(json.decodeFromJsonElement(b.getValue("_0")))
                    "taskRemoved" -> TaskRemoved(b.str("id")!!)
                    "sessionUpserted" -> SessionUpserted(json.decodeFromJsonElement(b.getValue("_0")))
                    "sessionRemoved" -> SessionRemoved(b.str("id")!!)
                    "attentionRaised" -> AttentionRaised(json.decodeFromJsonElement(b.getValue("_0")))
                    "attentionResolved" -> AttentionResolved(b.str("id")!!, b.str("by"))
                    "harnesses" -> Harnesses(json.decodeFromJsonElement(b.getValue("_0")))
                    "reply" -> Reply(
                        b.str("requestID")!!,
                        (b["ok"] as? JsonPrimitive)?.booleanOrNull ?: false,
                        b.str("error"), b.str("payloadJSON"),
                    )
                    "proposalUpserted" -> ProposalUpserted(json.decodeFromJsonElement(b.getValue("_0")))
                    "proposalRemoved" -> ProposalRemoved(b.str("id")!!)
                    "readerDelta" -> ReaderDelta(
                        b.str("sessionID")!!, (b["seq"] as JsonPrimitive).content.toInt(),
                        json.decodeFromJsonElement(b.getValue("page")),
                    )
                    "welcome" -> Welcome(
                        b.str("daemonVersion") ?: "", (b["wireVersion"] as? JsonPrimitive)?.content?.toIntOrNull() ?: 1,
                        (b["features"] as? JsonArray)?.mapNotNull { runCatching { it.jsonPrimitive.content }.getOrNull() },
                    )
                    "tournamentUpdated" -> TournamentUpdated(json.decodeFromJsonElement(b.getValue("_0")))
                    "pageUpserted" -> PageUpserted(json.decodeFromJsonElement(b.getValue("_0")))
                    "pageRemoved" -> PageRemoved(b.str("id")!!)
                    "turnsChanged" -> TurnsChanged(b.str("sessionID")!!)
                    "subagents" -> Subagents(b.str("sessionID")!!, json.decodeFromJsonElement(b["_1"] ?: JsonArray(emptyList())))
                    "subagentTurnsChanged" -> SubagentTurnsChanged(b.str("sessionID")!!, b.str("subagentID")!!)
                    "messageDelivery" -> Delivery(json.decodeFromJsonElement(b.getValue("_0")))
                    "turnMarker" -> Turn(json.decodeFromJsonElement(b.getValue("_0")))
                    "agentNotification" -> Notification(json.decodeFromJsonElement(b.getValue("_0")))
                    "buildHosts" -> BuildHosts(json.decodeFromJsonElement(b["hosts"] ?: JsonArray(emptyList())))
                    "remoteJobUpserted" -> RemoteJobUpserted(json.decodeFromJsonElement(b.getValue("job")))
                    "remoteJobOutput" -> RemoteJobOutput(b.str("jobID")!!, b.str("data") ?: "")
                    else -> Unknown(name)
                }
            }.getOrElse { Unknown(name) }
        }
    }
}

/** The reply to `message`: how the Mac took it, and the id its delivery events carry when it tracks it. */
data class MessageReceipt(val delivery: String?, val deliveryID: String?) {
    val queued: Boolean get() = delivery == "queued"

    companion object {
        fun parse(payloadJSON: String?): MessageReceipt {
            val o = payloadJSON?.let { runCatching { JoinerWire.json.parseToJsonElement(it) as? JsonObject }.getOrNull() }
                ?: return MessageReceipt(null, null)
            return MessageReceipt(o.str("delivery"), o.str("deliveryID")?.takeIf { it.isNotEmpty() })
        }
    }
}

/** The commands a phone may send (the gateway's AllowList), encoded as Swift's synthesized `Command`. */
sealed interface Command {
    fun toJson(): JsonObject

    data class Message(val sessionID: String, val text: String) : Command {
        override fun toJson() = case("message") { put("sessionID", sessionID); put("text", text) }
    }
    /** Raw input for the agent's terminal: keys as their bytes (ESC, arrows, Ctrl-C), or typed text. */
    data class SendInput(val sessionID: String, val text: String) : Command {
        override fun toJson() = case("sendInput") { put("sessionID", sessionID); put("text", text) }
    }
    data class Answer(val attentionID: String, val version: Int, val optionID: String?, val text: String?) : Command {
        override fun toJson() = case("answer") {
            put("attentionID", attentionID); put("version", version)
            optionID?.let { put("optionID", it) }; text?.let { put("text", it) }
        }
    }
    data class ReadableTurns(val sessionID: String, val after: String?) : Command {
        override fun toJson() = case("readableTurns") { put("sessionID", sessionID); after?.let { put("after", it) } }
    }
    data class SubagentTurns(val sessionID: String, val subagentID: String, val after: String?) : Command {
        override fun toJson() = case("subagentTurns") {
            put("sessionID", sessionID); put("subagentID", subagentID); after?.let { put("after", it) }
        }
    }
    data class ReadableImageCmd(val sessionID: String, val subagentID: String?, val imageID: String) : Command {
        override fun toJson() = case("readableImage") {
            put("sessionID", sessionID); subagentID?.let { put("subagentID", it) }; put("imageID", imageID)
        }
    }
    data class ReadFile(val sessionID: String, val path: String) : Command {
        override fun toJson() = case("readFile") { put("sessionID", sessionID); put("path", path) }
    }
    /** The files the agent made or changed, newest first; the reply is a list of [AgentFile]. Older Macs don't know it and never answer, so ask with a timeout. */
    data class ListAgentFiles(val sessionID: String) : Command {
        override fun toJson() = case("listAgentFiles") { put("sessionID", sessionID) }
    }
    /** Pages agents saved for the owner, newest first; the reply is a list of [SavedPage]. Needs [DaemonFeature.PAGES]. */
    data object ListPages : Command { override fun toJson() = case("listPages") {} }
    /** The saved copy, or an earlier [version] (needs [DaemonFeature.SHOWCASE]); the reply is a [FilePreview]. */
    data class ReadPage(val id: String, val version: Int? = null) : Command {
        override fun toJson() = case("readPage") { put("id", id); version?.let { put("version", it) } }
    }
    data class RemovePage(val id: String) : Command { override fun toJson() = case("removePage") { put("id", id) } }
    // Links (DaemonFeature.LINKS): what an agent's terminal and replies point at.
    /** Reply payload: a [LinkTarget], or JSON `null` when nothing is linked there. */
    data class ResolveLink(val sessionID: String, val tap: LinkTap) : Command {
        override fun toJson() = case("resolveLink") { put("sessionID", sessionID); put("tap", JoinerWire.json.encodeToJsonElement(tap)) }
    }
    /** Reply payload: a list of [AgentLink], newest first. */
    data class ListLinks(val sessionID: String) : Command {
        override fun toJson() = case("listLinks") { put("sessionID", sessionID) }
    }
    /** Reply payload: a [LinkedFolder]. */
    data class ListLinkedFolder(val sessionID: String, val path: String) : Command {
        override fun toJson() = case("listLinkedFolder") { put("path", path); put("sessionID", sessionID) }
    }
    /** Reply payload: [LinkedData]. Refused for watch-only phones when the address is http. */
    data class ReadLinked(val sessionID: String, val request: LinkedRequest) : Command {
        override fun toJson() = case("readLinked") { put("request", JoinerWire.json.encodeToJsonElement(request)); put("sessionID", sessionID) }
    }
    /** Sends a file to the Mac's attachments folder; the reply is [AttachmentUpload] (the saved path). Not for watch-only phones. */
    data class UploadAttachment(val name: String, val base64: String) : Command {
        override fun toJson() = case("uploadAttachment") { put("name", name); put("base64", base64) }
    }
    data class ResolveProposal(val id: String, val approve: Boolean) : Command {
        override fun toJson() = case("resolveProposal") { put("id", id); put("approve", approve) }
    }
    data class StopSession(val id: String) : Command {
        override fun toJson() = case("stopSession") { put("id", id) }
    }
    data class ResumeSession(val id: String) : Command {
        override fun toJson() = case("resumeSession") { put("id", id) }
    }
    data class RestartSession(val id: String, val whenIdle: Boolean) : Command {
        override fun toJson() = case("restartSession") { put("id", id); put("whenIdle", whenIdle) }
    }
    data class RenameSession(val id: String, val title: String) : Command {
        override fun toJson() = case("renameSession") { put("id", id); put("title", title) }
    }
    /** `action`: compact, fork or handOff (clear is refused from phones). */
    data class SessionActionCmd(val sessionID: String, val action: String) : Command {
        override fun toJson() = case("sessionAction") { put("sessionID", sessionID); put("action", action) }
    }
    /** Only this phone's own id: unpairing itself. */
    data class RevokeDevice(val id: String) : Command {
        override fun toJson() = case("revokeDevice") { put("id", id) }
    }
    /** Reply payload: [FolderListing]. Null lists the starting places. */
    data class ListFolders(val path: String?) : Command {
        override fun toJson() = case("listFolders") { path?.let { put("path", it) } }
    }
    /** Makes the folder a project, creating it first with `create`. Reply payload: the Project. */
    data class AddProject(val path: String, val create: Boolean) : Command {
        override fun toJson() = case("addProject") { put("path", path); put("create", create) }
    }
    /** Reply payload: a list of [BuildHostState]. `refresh` checks every build computer first. */
    data class BuildHostsCmd(val refresh: Boolean?) : Command {
        override fun toJson() = case("buildHosts") { refresh?.let { put("refresh", it) } }
    }
    /** Reply payload: a list of [RemoteJob], newest first. */
    data class RemoteJobs(val limit: Int?) : Command {
        override fun toJson() = case("remoteJobs") { limit?.let { put("limit", it) } }
    }
    /** Reply payload: [RemoteJobLogChunk]. */
    data class RemoteJobLog(val jobID: String, val fromByte: Int?) : Command {
        override fun toJson() = case("remoteJobLog") { put("jobID", jobID); fromByte?.let { put("fromByte", it) } }
    }
    /** Starts or stops `remoteJobOutput` events for one job on this connection. */
    data class WatchRemoteJob(val jobID: String, val on: Boolean) : Command {
        override fun toJson() = case("watchRemoteJob") { put("jobID", jobID); put("on", on) }
    }
    /** Refused for watch-only phones. */
    data class CancelRemoteJob(val jobID: String) : Command {
        override fun toJson() = case("cancelRemoteJob") { put("jobID", jobID) }
    }
    // Reader v2 (DaemonFeature.chatDriversV2). Send only to a daemon that advertised it: an older one
    // answers "malformed command" without the request id.
    data class InterruptSession(val id: String) : Command {
        override fun toJson() = case("interruptSession") { put("id", id) }
    }
    data class MessageWithMode(val sessionID: String, val text: String, val mode: String) : Command {
        override fun toJson() = case("messageWithMode") { put("mode", mode); put("sessionID", sessionID); put("text", text) }
    }
    /** A null [text] cancels the queued message. */
    data class EditQueuedMessage(val sessionID: String, val messageID: String, val text: String?) : Command {
        override fun toJson() = case("editQueuedMessage") {
            put("messageID", messageID); put("sessionID", sessionID); text?.let { put("text", it) }
        }
    }
    data class HandoffSession(val id: String, val toChatMode: Boolean) : Command {
        override fun toJson() = case("handoffSession") { put("id", id); put("toChatMode", toChatMode) }
    }
    data class ListCheckpoints(val sessionID: String) : Command {
        override fun toJson() = case("listCheckpoints") { put("sessionID", sessionID) }
    }
    /** A null [toRef] compares with the files as they are now. */
    data class CheckpointDiff(val sessionID: String, val fromRef: String, val toRef: String?) : Command {
        override fun toJson() = case("checkpointDiff") {
            put("fromRef", fromRef); put("sessionID", sessionID); toRef?.let { put("toRef", it) }
        }
    }
    data class RestoreCheckpoint(val sessionID: String, val refName: String) : Command {
        override fun toJson() = case("restoreCheckpoint") { put("refName", refName); put("sessionID", sessionID) }
    }
    data class StartTournament(val request: TournamentRequest) : Command {
        override fun toJson() = case("startTournament") { put("_0", JoinerWire.json.encodeToJsonElement(request)) }
    }
    /** Reply payload: [TelemetryReport]. A null [sessionID] covers all sessions. Needs `telemetryReport`. */
    data class TelemetryReportCmd(val sessionID: String?) : Command {
        override fun toJson() = case("telemetryReport") { sessionID?.let { put("sessionID", it) } }
    }
    /** Reply payload: a list of [TournamentRunSummary], newest first. Needs `tournamentsV2`. */
    data object ListTournaments : Command {
        override fun toJson() = case("listTournaments") {}
    }
    /** Reply payload: [TournamentMergeResult]. Refused for watch-only phones. */
    data class MergeTournamentWinner(val runID: String, val candidateID: String) : Command {
        override fun toJson() = case("mergeTournamentWinner") { put("candidateID", candidateID); put("runID", runID) }
    }
    /** No reply payload. Needs `permissionModes`; refused for watch-only phones. */
    data class SetPermissionMode(val sessionID: String, val mode: String) : Command {
        override fun toJson() = case("setPermissionMode") { put("mode", mode); put("sessionID", sessionID) }
    }
    /** Reply payload: [ForkResult]. Needs `checkpointFork`; refused for watch-only phones. */
    data class ForkFromCheckpoint(val sessionID: String, val refName: String) : Command {
        override fun toJson() = case("forkFromCheckpoint") { put("refName", refName); put("sessionID", sessionID) }
    }
    /** Reply payload: [BackgroundTaskOutput]. A null [maxBytes] means the daemon's cap. Needs `backgroundTasks`. */
    data class BackgroundTaskOutputCmd(val sessionID: String, val taskID: String, val maxBytes: Int? = null) : Command {
        override fun toJson() = case("backgroundTaskOutput") {
            maxBytes?.let { put("maxBytes", it) }; put("sessionID", sessionID); put("taskID", taskID)
        }
    }
    /** Sets the model and effort a session runs with (null: harness default). A chat session switches live when `liveModel` allows. */
    data class SetSessionModel(val id: String, val model: String?, val effort: String?) : Command {
        override fun toJson() = case("setSessionModel") {
            effort?.let { put("effort", it) }; put("id", id); model?.let { put("model", it) }
        }
    }
    data class NewSession(val request: NewSessionRequest) : Command {
        override fun toJson() = case("newSession") { put("_0", JoinerWire.json.encodeToJsonElement(request)) }
    }

    companion object {
        private inline fun case(name: String, body: kotlinx.serialization.json.JsonObjectBuilder.() -> Unit) =
            buildJsonObject { put(name, buildJsonObject(body)) }
    }
}

data class CommandEnvelope(val command: Command, val requestID: String = UUID.randomUUID().toString().uppercase()) {
    fun toJson(): JsonObject = buildJsonObject {
        put("requestID", requestID)
        put("command", command.toJson())
    }
}

data class RemoteResume(val runID: String, val seq: Long)

/** RemoteMessage.swift: the JSON frames inside the encrypted channel. */
sealed interface RemoteMessage {
    /** [accepts]: frame encodings this phone can read besides the plain ones ([DEFLATE]). */
    data class Hello(val appVersion: String, val resume: RemoteResume?, val wireVersion: Int = JoinerWire.VERSION, val accepts: List<String>? = null) : RemoteMessage
    /** [features]: the daemon's `DaemonFeature` strings as the gateway saw them; null when it hasn't (yet). */
    data class Welcome(val runID: String, val resumed: Boolean, val readOnly: Boolean, val wireVersion: Int, val features: List<String>? = null) : RemoteMessage
    /** `seq` 0: an unsequenced reply, not replayed after a reconnect. `event` null: a case this build can't read. */
    data class Event(val seq: Long, val event: ServerEvent) : RemoteMessage
    data class CommandMsg(val envelope: CommandEnvelope) : RemoteMessage
    data class Attach(val sessionID: String) : RemoteMessage
    data class Detach(val sessionID: String) : RemoteMessage
    data class AttachFailed(val sessionID: String, val reason: String) : RemoteMessage
    data class RegisterPush(val token: ByteArray, val environment: String) : RemoteMessage
    data object PushRegistered : RemoteMessage
    data class Ping(val id: Long) : RemoteMessage
    data class Pong(val id: Long) : RemoteMessage
    data object PairingProof : RemoteMessage
    data class PairingAccepted(val deviceID: String, val pushKey: ByteArray) : RemoteMessage
    data class PairingRejected(val reason: String) : RemoteMessage
    data class Error(val message: String) : RemoteMessage
    data class Unknown(val name: String) : RemoteMessage

    companion object {
        /** The reason the Mac gives, in place of a welcome, to a device key it doesn't know. */
        const val NOT_PAIRED = "not paired"
        /** Deflated frames (`RemoteFrame.unpacked`). */
        const val DEFLATE = "deflate"

        fun encode(m: RemoteMessage): JsonObject = when (m) {
            is Hello -> buildJsonObject {
                put("hello", buildJsonObject {
                    put("_0", buildJsonObject {
                        put("wireVersion", m.wireVersion)
                        put("appVersion", m.appVersion)
                        m.resume?.let { r -> put("resume", buildJsonObject { put("runID", r.runID); put("seq", r.seq) }) }
                        m.accepts?.let { a -> put("accepts", kotlinx.serialization.json.JsonArray(a.map { kotlinx.serialization.json.JsonPrimitive(it) })) }
                    })
                })
            }
            is CommandMsg -> buildJsonObject { put("command", buildJsonObject { put("_0", m.envelope.toJson()) }) }
            is Attach -> one("attach") { put("sessionID", m.sessionID) }
            is Detach -> one("detach") { put("sessionID", m.sessionID) }
            is Ping -> one("ping") { put("id", m.id) }
            is Pong -> one("pong") { put("id", m.id) }
            is PairingProof -> one("pairingProof") {}
            is RegisterPush -> one("registerPush") {
                put("token", Base64.getEncoder().encodeToString(m.token)); put("environment", m.environment)
            }
            is Welcome -> buildJsonObject {
                put("welcome", buildJsonObject {
                    put("_0", buildJsonObject {
                        put("wireVersion", m.wireVersion); put("runID", m.runID); put("resumed", m.resumed); put("readOnly", m.readOnly)
                        m.features?.let { f -> put("features", kotlinx.serialization.json.JsonArray(f.map(::JsonPrimitive))) }
                    })
                })
            }
            is PairingAccepted -> one("pairingAccepted") {
                put("deviceID", m.deviceID); put("pushKey", Base64.getEncoder().encodeToString(m.pushKey))
            }
            is PairingRejected -> one("pairingRejected") { put("reason", m.reason) }
            is Error -> one("error") { put("_0", m.message) }
            is AttachFailed -> one("attachFailed") { put("sessionID", m.sessionID); put("reason", m.reason) }
            is PushRegistered -> one("pushRegistered") {}
            is Event, is Unknown -> throw IllegalArgumentException("phones don't send ${m::class.simpleName}")
        }

        fun decode(element: JsonElement): RemoteMessage {
            val (name, b) = (element as? JsonObject)?.swiftCase() ?: return Unknown("?")
            return runCatching {
                when (name) {
                    "welcome" -> {
                        val w = b.getValue("_0") as JsonObject
                        Welcome(
                            w.str("runID")!!,
                            (w["resumed"] as? JsonPrimitive)?.booleanOrNull ?: false,
                            (w["readOnly"] as? JsonPrimitive)?.booleanOrNull ?: false,
                            (w["wireVersion"] as? JsonPrimitive)?.longOrNull?.toInt() ?: 0,
                            (w["features"] as? JsonArray)?.mapNotNull { runCatching { it.jsonPrimitive.content }.getOrNull() },
                        )
                    }
                    "event" -> Event(b.getValue("seq").jsonPrimitive.longOrNull ?: 0, ServerEvent.decode(b.getValue("event")))
                    "attachFailed" -> AttachFailed(b.str("sessionID")!!, b.str("reason") ?: "")
                    "pushRegistered" -> PushRegistered
                    "ping" -> Ping(b.getValue("id").jsonPrimitive.longOrNull ?: 0)
                    "pong" -> Pong(b.getValue("id").jsonPrimitive.longOrNull ?: 0)
                    "pairingProof" -> PairingProof
                    "pairingAccepted" -> PairingAccepted(b.str("deviceID")!!, Base64.getDecoder().decode(b.str("pushKey")!!))
                    "pairingRejected" -> PairingRejected(b.str("reason") ?: "")
                    "error" -> Error(b.str("_0") ?: "")
                    else -> Unknown(name)
                }
            }.getOrElse { Unknown(name) }
        }

        private inline fun one(name: String, body: kotlinx.serialization.json.JsonObjectBuilder.() -> Unit) =
            buildJsonObject { put(name, buildJsonObject(body)) }
    }
}
