package com.joinercode.android

import com.joinercode.android.protocol.Account
import com.joinercode.android.protocol.AgentLink
import com.joinercode.android.protocol.LinkTap
import com.joinercode.android.protocol.LinkTarget
import com.joinercode.android.protocol.LinkedData
import com.joinercode.android.protocol.LinkedFolder
import com.joinercode.android.protocol.LinkedRequest
import com.joinercode.android.protocol.AgentFile
import com.joinercode.android.protocol.AttachmentUpload
import com.joinercode.android.protocol.CheckpointDiffReply
import com.joinercode.android.protocol.CheckpointRestoreResult
import com.joinercode.android.protocol.HandoffResult
import com.joinercode.android.protocol.MessageMode
import com.joinercode.android.protocol.MessageWithModeReply
import com.joinercode.android.protocol.QueuedUserMessage
import com.joinercode.android.protocol.SessionDriverCapabilities
import com.joinercode.android.protocol.ForkResult
import com.joinercode.android.protocol.TelemetryReport
import com.joinercode.android.protocol.TournamentMergeResult
import com.joinercode.android.protocol.TournamentRequest
import com.joinercode.android.protocol.TournamentRunSummary
import com.joinercode.android.protocol.TournamentSlot
import com.joinercode.android.protocol.TurnCheckpointSummary
import com.joinercode.android.protocol.Attention
import com.joinercode.android.protocol.ChatFailure
import com.joinercode.android.protocol.BuildHost
import com.joinercode.android.protocol.BuildHostCheckStep
import com.joinercode.android.protocol.BuildHostHealth
import com.joinercode.android.protocol.BuildHostKey
import com.joinercode.android.protocol.BuildHostState
import com.joinercode.android.protocol.BuildRouting
import com.joinercode.android.protocol.BuildRoutingMode
import com.joinercode.android.protocol.ClientKind
import com.joinercode.android.protocol.Command
import com.joinercode.android.protocol.CommandEnvelope
import com.joinercode.android.protocol.FilePreview
import com.joinercode.android.protocol.FolderListing
import com.joinercode.android.protocol.BoardTask
import com.joinercode.android.protocol.FullState
import com.joinercode.android.protocol.HarnessInfo
import com.joinercode.android.protocol.HostInfo
import com.joinercode.android.protocol.JoinerWire
import com.joinercode.android.protocol.Project
import com.joinercode.android.protocol.Proposal
import com.joinercode.android.protocol.RemoteJob
import com.joinercode.android.protocol.RemoteJobLogChunk
import com.joinercode.android.protocol.RemoteJobPhase
import com.joinercode.android.protocol.RemoteMessage
import com.joinercode.android.protocol.RemoteResume
import com.joinercode.android.protocol.ServerEvent
import com.joinercode.android.protocol.Session
import com.joinercode.android.protocol.AgentNotification
import com.joinercode.android.protocol.MessageDelivery
import com.joinercode.android.protocol.ReadableCursor
import com.joinercode.android.protocol.NewSessionRequest
import com.joinercode.android.protocol.Subagent
import com.joinercode.android.protocol.TurnMarker
import com.joinercode.android.remote.PairedMac
import com.joinercode.android.remote.PairingCode
import com.joinercode.android.remote.PairingPayload
import com.joinercode.android.remote.PushContent
import com.joinercode.android.remote.PushEnvelope
import kotlinx.serialization.KSerializer
import kotlinx.serialization.builtins.ListSerializer
import kotlinx.serialization.builtins.serializer
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.jsonObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.Base64

/**
 * Every `command.`, `event.`, `model.`, `remote.`, `pairing.` and `push.` line of the shared
 * `Tests/Fixtures/wire.tsv` either round-trips through the Kotlin types here or sits in [skipped] with a reason.
 *
 * Models and events decode, re-encode, and must agree with the Swift JSON on every key Kotlin writes. The
 * remote build types mirror Swift field for field, so for them every Swift key must come back too (strict).
 * Commands and messages the phone sends are built in Kotlin and must encode to the line exactly.
 */
class WireFixturesTest {
    private val json = JoinerWire.json
    private val prefixes = listOf("command.", "event.", "model.", "remote.", "pairing.", "push.")

    // ---- comparison ---------------------------------------------------------------------------------

    /** Problems where `kotlin` disagrees with `fixture`. Strict: every fixture key must also be in `kotlin`. */
    private fun differences(path: String, fixture: JsonElement, kotlin: JsonElement?, strict: Boolean, out: MutableList<String>) {
        when (fixture) {
            is JsonNull -> if (kotlin != null && kotlin !is JsonNull) out += "$path: expected null, got $kotlin"
            is JsonObject -> {
                if (kotlin !is JsonObject) { out += "$path: expected an object, got $kotlin"; return }
                for ((k, v) in fixture) {
                    val mine = kotlin[k]
                    if (mine == null) { if (strict) out += "$path.$k: missing from the Kotlin encoding"; continue }
                    differences("$path.$k", v, mine, strict, out)
                }
            }
            is JsonArray -> {
                if (kotlin !is JsonArray) { out += "$path: expected an array, got $kotlin"; return }
                if (kotlin.size != fixture.size) { out += "$path: ${fixture.size} items, Kotlin has ${kotlin.size}"; return }
                fixture.forEachIndexed { i, v -> differences("$path[$i]", v, kotlin[i], strict, out) }
            }
            is JsonPrimitive -> {
                if (kotlin !is JsonPrimitive) { out += "$path: expected $fixture, got $kotlin"; return }
                val same = if (!fixture.isString && !kotlin.isString && fixture.content.toBigDecimalOrNull() != null) {
                    fixture.content.toBigDecimal().compareTo(kotlin.content.toBigDecimalOrNull() ?: return run { out += "$path: $fixture vs $kotlin" }) == 0
                } else fixture.isString == kotlin.isString && fixture.content == kotlin.content
                if (!same) out += "$path: expected $fixture, got $kotlin"
            }
        }
    }

    private fun assertCovers(name: String, fixture: JsonElement, kotlin: JsonElement, strict: Boolean) {
        val out = mutableListOf<String>()
        differences(name, fixture, kotlin, strict, out)
        assertTrue(out.joinToString("\n"), out.isEmpty())
    }

    private fun <T> model(name: String, serializer: KSerializer<T>, strict: Boolean = false): T {
        val fixture = Fixtures.json(name)
        val value = json.decodeFromJsonElement(serializer, fixture)
        assertCovers(name, fixture, json.encodeToJsonElement(serializer, value), strict)
        return value
    }

    private fun <T> payload(name: String, body: JsonElement?, serializer: KSerializer<T>, value: T, strict: Boolean = false) {
        assertNotNull("$name has no payload", body)
        assertCovers(name, body!!, json.encodeToJsonElement(serializer, value), strict)
    }

    /** The body of a Swift enum case: `{"case": body}`. */
    private fun body(name: String): JsonObject = Fixtures.json(name).jsonObject.values.single().jsonObject

    private fun command(name: String, command: Command) {
        val requestID = Fixtures.json(name).jsonObject.getValue("requestID").let { (it as JsonPrimitive).content }
        assertEquals(name, Fixtures.json(name), CommandEnvelope(command, requestID).toJson())
    }

    private fun sends(name: String, message: RemoteMessage) = assertEquals(name, Fixtures.json(name), RemoteMessage.encode(message))

    /** Decodes an inbound message and, where Kotlin can write it too, writes it back to the same JSON. */
    private fun receives(name: String, expected: RemoteMessage, writable: Boolean = true) {
        val m = RemoteMessage.decode(Fixtures.json(name))
        when (expected) {
            is RemoteMessage.PairingAccepted -> {
                val a = m as RemoteMessage.PairingAccepted
                assertEquals(expected.deviceID, a.deviceID); assertTrue(expected.pushKey.contentEquals(a.pushKey))
            }
            else -> assertEquals(name, expected, m)
        }
        if (writable) assertEquals(name, Fixtures.json(name), RemoteMessage.encode(m))
    }

    private fun event(name: String): ServerEvent = ServerEvent.decode(Fixtures.json(name)).also {
        assertFalse("$name decoded as Unknown", it is ServerEvent.Unknown)
    }

    // ---- what is checked -----------------------------------------------------------------------------

    private val key00to1f = ByteArray(32) { it.toByte() }
    private val pushKey = ByteArray(32) { 7 }

    private val checks: Map<String, () -> Unit> = buildMap {
        // Commands the phone sends.
        fun cmd(name: String, c: Command) = put(name) { command(name, c) }
        cmd("command.message", Command.Message("s1", "hi"))
        cmd("command.sendInput", Command.SendInput("s1", "\u001b[A"))
        cmd("command.answer", Command.Answer("at1", 3, "no", null))
        cmd("command.answerText", Command.Answer("at1", 3, null, "go"))
        cmd("command.readableTurns", Command.ReadableTurns("s1", ReadableCursor.delta("e.4", "t1")))
        cmd("command.readableTurnsFirst", Command.ReadableTurns("s1", null))
        cmd("command.subagentTurns", Command.SubagentTurns("s1", "sa1", null))
        cmd("command.readableImage", Command.ReadableImageCmd("s1", null, "img1"))
        cmd("command.readFile", Command.ReadFile("s1", "out/index.html"))
        cmd("command.listAgentFiles", Command.ListAgentFiles("s1"))
        cmd("command.listPages", Command.ListPages)
        cmd("command.readPage", Command.ReadPage("pg1"))
        cmd("command.readPage.version", Command.ReadPage("pg1", 2))
        cmd("command.removePage", Command.RemovePage("pg1"))
        cmd("command.resolveLink", Command.ResolveLink("s1", LinkTap(listOf("See the gallery", "below"), 0, 8)))
        cmd("command.resolveLinkAddress", Command.ResolveLink("s1", LinkTap(emptyList(), 0, 0, address = "out/index.html")))
        cmd("command.listLinks", Command.ListLinks("s1"))
        cmd("command.listLinkedFolder", Command.ListLinkedFolder("s1", "/Users/o/Code/app/out"))
        cmd("command.readLinked", Command.ReadLinked("s1", LinkedRequest("file:///Users/o/Code/app/out/a.png", 0, 1_048_576, maxPixels = 2400)))
        cmd("command.resolveProposal", Command.ResolveProposal("pr1", true))
        cmd("command.stopSession", Command.StopSession("s1"))
        cmd("command.stopSessionAgain", Command.StopSession("s2"))
        cmd("command.restartSession", Command.RestartSession("s1", false))
        cmd("command.resumeSession", Command.ResumeSession("s1"))
        cmd("command.renameSession", Command.RenameSession("s1", "new"))
        cmd("command.sessionAction", Command.SessionActionCmd("s1", "handOff"))
        cmd("command.revokeDevice", Command.RevokeDevice("dev1"))
        cmd("command.newSession", Command.NewSession(NewSessionRequest("p1", "claude", initialPrompt = "go")))
        cmd("command.listFolders", Command.ListFolders("/Users/o/Code"))
        cmd("command.addProject", Command.AddProject("/Users/o/Code/new", true))
        cmd("command.uploadAttachment", Command.UploadAttachment("photo.jpg", "/9j/4AAQ"))
        cmd("command.buildHosts", Command.BuildHostsCmd(true))
        cmd("command.buildHostsCached", Command.BuildHostsCmd(null))
        cmd("command.remoteJobs", Command.RemoteJobs(50))
        cmd("command.remoteJobLog", Command.RemoteJobLog("job1", 4096))
        cmd("command.remoteJobLogStart", Command.RemoteJobLog("job1", null))
        cmd("command.watchRemoteJob", Command.WatchRemoteJob("job1", true))
        cmd("command.cancelRemoteJob", Command.CancelRemoteJob("job1"))
        cmd("command.interruptSession", Command.InterruptSession("s1"))
        cmd("command.messageWithMode", Command.MessageWithMode("s1", "also add tests", MessageMode.STEER))
        cmd("command.editQueuedMessage", Command.EditQueuedMessage("s1", "q1", "also add docs"))
        cmd("command.editQueuedMessageCancel", Command.EditQueuedMessage("s1", "q1", null))
        cmd("command.handoffSession", Command.HandoffSession("s1", false))
        cmd("command.listCheckpoints", Command.ListCheckpoints("s1"))
        cmd("command.checkpointDiff", Command.CheckpointDiff("s1", "refs/joiner/turns/s1/000001", "refs/joiner/turns/s1/000002"))
        cmd("command.checkpointDiffToWorktree", Command.CheckpointDiff("s1", "refs/joiner/turns/s1/000001", null))
        cmd("command.restoreCheckpoint", Command.RestoreCheckpoint("s1", "refs/joiner/turns/s1/000001"))
        cmd("command.startTournament", Command.StartTournament(TournamentRequest("p1", "Fix the flaky parser test",
            listOf(TournamentSlot("slot1", "claude", "opus", "high"), TournamentSlot("slot2", "codex")), maxParallel = 2, cleanupLosers = true)))

        cmd("command.telemetryReport", Command.TelemetryReportCmd("s1"))
        cmd("command.telemetryReportAll", Command.TelemetryReportCmd(null))
        cmd("command.listTournaments", Command.ListTournaments)
        cmd("command.mergeTournamentWinner", Command.MergeTournamentWinner("run1", "slot1"))
        cmd("command.setPermissionMode", Command.SetPermissionMode("s1", "plan"))
        cmd("command.forkFromCheckpoint", Command.ForkFromCheckpoint("s1", "refs/joiner/turns/s1/000002"))
        cmd("command.backgroundTaskOutput", Command.BackgroundTaskOutputCmd("s1", "b42", 65536))
        cmd("command.setSessionModel", Command.SetSessionModel("s1", "opus", "high"))
        cmd("command.newSession.terminal", Command.NewSession(NewSessionRequest("p1", "codex", initialPrompt = "go", chatMode = false)))
        cmd("command.readableTurnsFirstLimited", Command.ReadableTurns("s1", ReadableCursor.delta(null, null, 50)))

        // Events: decode to the right case, and their models agree with the Swift JSON.
        fun ev(name: String, check: (ServerEvent) -> Unit) = put(name) { check(event(name)) }
        for (n in listOf("event.snapshot", "event.snapshotDeliveries", "event.snapshotHost")) ev(n) {
            payload(n, body(n)["_0"], FullState.serializer(), (it as ServerEvent.Snapshot).state)
        }
        ev("event.sessionUpserted") { payload("event.sessionUpserted", body("event.sessionUpserted")["_0"], Session.serializer(), (it as ServerEvent.SessionUpserted).session) }
        ev("event.sessionUpsertedChatV2") {
            val sess = (it as ServerEvent.SessionUpserted).session
            payload("event.sessionUpsertedChatV2", body("event.sessionUpsertedChatV2")["_0"], Session.serializer(), sess)
            assertTrue(sess.driverCapabilities!!.steer); assertEquals(0.92, sess.cacheHitRate!!, 0.0001)
            assertEquals(2, sess.queuedMessages!!.size)
            assertEquals("plan", sess.permissionMode); assertEquals(listOf("default", "acceptEdits", "plan"), sess.driverCapabilities.permissionModes)
        }
        ev("event.sessionUpsertedBackgroundTasks") {
            val sess = (it as ServerEvent.SessionUpserted).session
            payload("event.sessionUpsertedBackgroundTasks", body("event.sessionUpsertedBackgroundTasks")["_0"], Session.serializer(), sess)
            val tasks = sess.backgroundTasks!!
            assertEquals(2, tasks.size)
            assertTrue(tasks[0].isRunning); assertEquals("b42", tasks[0].taskID); assertEquals(true, tasks[0].hasOutput)
            assertEquals("failed", tasks[1].taskStatus); assertEquals(1, tasks[1].exitCode); assertNotNull(tasks[1].endedAt)
        }
        ev("event.tournamentUpdated") {
            val run = (it as ServerEvent.TournamentUpdated).run
            payload("event.tournamentUpdated", body("event.tournamentUpdated")["_0"], TournamentRunSummary.serializer(), run, strict = true)
            assertEquals("run1", run.runID); assertEquals("slot1", run.winnerID); assertFalse(run.running)
        }
        ev("event.welcome") { assertEquals(ServerEvent.Welcome("1.4.0", 1, listOf("visibility")), it) }
        ev("event.welcomeOld") { assertEquals(ServerEvent.Welcome("1.0.0", 1, null), it) }
        ev("event.welcomeV2") { assertEquals(listOf("visibility", "readerDeltaPush", "chatDriversV2"), (it as ServerEvent.Welcome).features) }
        ev("event.readerDelta") {
            val d = it as ServerEvent.ReaderDelta
            assertEquals("s1", d.sessionID); assertEquals(12, d.seq); assertEquals("e.12", d.page.revision)
        }
        ev("event.attentionRaisedPlan") {
            val a = (it as ServerEvent.AttentionRaised).attention
            payload("event.attentionRaisedPlan", body("event.attentionRaisedPlan")["_0"], Attention.serializer(), a)
            assertEquals("live", a.responseCapability); assertTrue(a.planMarkdown!!.startsWith("## Plan"))
        }
        ev("event.attentionRaisedDestructive") {
            val a = (it as ServerEvent.AttentionRaised).attention
            payload("event.attentionRaisedDestructive", body("event.attentionRaisedDestructive")["_0"], Attention.serializer(), a)
            val r = a.request!!
            assertEquals("Delete the old build folder", r.summary)
            assertEquals("The cached products are from the wrong SDK.", r.reason)
            assertEquals("Bash(rm -rf build) in this project", r.alwaysRule)
            assertEquals(true, r.destructive)
            assertEquals("deny", a.options.single { o -> o.isPrimary }.id); assertEquals("allow", a.allowOption?.id)
        }
        ev("event.sessionRemoved") { assertEquals(ServerEvent.SessionRemoved("s2"), it) }
        // Task snapshots: the agent screen shows the worker's note and the verifier's result.
        ev("event.taskUpserted") {
            val t = (it as ServerEvent.TaskUpserted).task
            assertEquals("t1", t.id); assertEquals(4, t.number)
        }
        ev("event.taskRemoved") { assertEquals(ServerEvent.TaskRemoved("t1"), it) }
        for (n in listOf("event.attentionRaised", "event.hookPermission", "event.hookQuestion")) ev(n) {
            val a = (it as ServerEvent.AttentionRaised).attention
            payload(n, body(n)["_0"], Attention.serializer(), a)
            if (n == "event.hookQuestion") { assertEquals("pg3", a.pageID); assertEquals("Launch plan", a.pageTitle) }
            else assertNull(a.pageID)
        }
        ev("event.pageUpserted") {
            val p = (it as ServerEvent.PageUpserted).page
            payload("event.pageUpserted", body("event.pageUpserted")["_0"], com.joinercode.android.protocol.SavedPage.serializer(), p, strict = true)
            assertEquals("plan", p.knownType); assertEquals(2, p.version); assertEquals(listOf(2, 1), p.versions?.map { v -> v.number })
            assertEquals("s1", p.sessionID); assertEquals("Three steps to ship", p.summary)
        }
        ev("event.pageRemoved") { assertEquals(ServerEvent.PageRemoved("pg1"), it) }
        ev("event.attentionResolved") { assertEquals(ClientKind.MAC, (it as ServerEvent.AttentionResolved).byKind) }
        ev("event.attentionResolvedWindows") {
            val r = it as ServerEvent.AttentionResolved
            assertEquals("at1", r.id); assertEquals(ClientKind.WINDOWS, r.byKind)
        }
        for (n in listOf("event.reply", "event.replyError", "event.replyDelivery", "event.replyReadOnly")) ev(n) {
            val r = it as ServerEvent.Reply
            val b = body(n)
            assertEquals((b.getValue("requestID") as JsonPrimitive).content, r.requestID)
            assertEquals((b.getValue("ok") as JsonPrimitive).content.toBoolean(), r.ok)
            assertEquals((b["error"] as? JsonPrimitive)?.content, r.error)
            assertEquals((b["payloadJSON"] as? JsonPrimitive)?.content, r.payloadJSON)
        }
        ev("event.turnsChanged") { assertEquals(ServerEvent.TurnsChanged("s1"), it) }
        ev("event.subagents") { payload("event.subagents", body("event.subagents")["_1"], ListSerializer(Subagent.serializer()), (it as ServerEvent.Subagents).list) }
        ev("event.subagentTurnsChanged") { assertEquals(ServerEvent.SubagentTurnsChanged("s1", "sa1"), it) }
        ev("event.proposalUpserted") { payload("event.proposalUpserted", body("event.proposalUpserted")["_0"], Proposal.serializer(), (it as ServerEvent.ProposalUpserted).proposal) }
        ev("event.proposalRemoved") { assertEquals(ServerEvent.ProposalRemoved("pr1"), it) }
        for (n in listOf("event.deliverySending", "event.deliveryDelivered", "event.deliveryNotDelivered")) ev(n) {
            payload(n, body(n)["_0"], MessageDelivery.serializer(), (it as ServerEvent.Delivery).delivery)
        }
        for (n in listOf("event.turnStart", "event.turnEndFailed")) ev(n) {
            payload(n, body(n)["_0"], TurnMarker.serializer(), (it as ServerEvent.Turn).marker)
        }
        for (n in listOf("event.agentNotification", "event.agentNotificationOSC9")) ev(n) {
            payload(n, body(n)["_0"], AgentNotification.serializer(), (it as ServerEvent.Notification).notification)
        }
        ev("event.projectUpserted") {
            val p = (it as ServerEvent.ProjectUpserted).project
            payload("event.projectUpserted", body("event.projectUpserted")["_0"], Project.serializer(), p)
            assertEquals(BuildRoutingMode.PREFER, p.buildRouting?.routingMode); assertEquals("studio", p.buildRouting?.host)
        }
        ev("event.projectRemoved") { assertEquals(ServerEvent.ProjectRemoved("p1"), it) }
        ev("event.accountUpserted") { payload("event.accountUpserted", body("event.accountUpserted")["_0"], Account.serializer(), (it as ServerEvent.AccountUpserted).account) }
        ev("event.accountRemoved") { assertEquals(ServerEvent.AccountRemoved("a1"), it) }
        ev("event.harnesses") { payload("event.harnesses", body("event.harnesses")["_0"], ListSerializer(HarnessInfo.serializer()), (it as ServerEvent.Harnesses).list) }
        ev("event.buildHosts") {
            payload("event.buildHosts", body("event.buildHosts")["hosts"], ListSerializer(BuildHostState.serializer()), (it as ServerEvent.BuildHosts).hosts, strict = true)
        }
        for (n in listOf("event.remoteJobUpserted", "event.remoteJobUpsertedQueued")) ev(n) {
            payload(n, body(n)["job"], RemoteJob.serializer(), (it as ServerEvent.RemoteJobUpserted).job, strict = true)
        }
        ev("event.remoteJobOutput") {
            val o = it as ServerEvent.RemoteJobOutput
            assertEquals("job1", o.jobID); assertEquals("   Compiling jc-protocol v0.1.0\n", String(o.bytes, Charsets.UTF_8))
        }

        // Models.
        fun m(name: String, check: () -> Unit) = put(name, check)
        m("model.HostInfo") { assertEquals("mac", model("model.HostInfo", HostInfo.serializer(), strict = true).os) }
        m("model.HostInfo.windows") { assertEquals("windows", model("model.HostInfo.windows", HostInfo.serializer(), strict = true).os) }
        m("model.FullState") { assertNotNull(model("model.FullState", FullState.serializer()).latestPageAt) }
        m("model.BoardTask") { assertEquals("t1", model("model.BoardTask", BoardTask.serializer()).id) }
        m("model.AgentFile") {
            val files = model("model.AgentFile", ListSerializer(AgentFile.serializer()), strict = true)
            assertEquals(listOf("html", "image"), files.map { it.kind })
            assertEquals(listOf<Boolean?>(true, null), files.map { it.written })
            assertEquals(90112L, files[1].size)
        }
        m("model.FilePreview.file") {
            val f = model("model.FilePreview.file", FilePreview.serializer(), strict = true)
            assertEquals(FilePreview.KIND_FILE, f.kind)
            assertEquals("UEsDBA==", f.data)
        }
        m("model.Project") { model("model.Project", Project.serializer()) }
        m("model.Session") { model("model.Session", Session.serializer()) }
        m("model.Attention") { model("model.Attention", Attention.serializer()) }
        m("model.Account") { model("model.Account", Account.serializer()) }
        m("model.HarnessInfo") { model("model.HarnessInfo", HarnessInfo.serializer()) }
        m("model.Proposal") { model("model.Proposal", Proposal.serializer()) }
        m("model.SavedPage") {
            val pages = model("model.SavedPage", ListSerializer(com.joinercode.android.protocol.SavedPage.serializer()), strict = true)
            assertEquals("Launch report", pages.first().title)
            assertEquals(3, pages.size)
            assertEquals(null, pages[0].version); assertEquals(null, pages[0].knownType)
            assertEquals("Plan", pages[2].typeName); assertEquals(2, pages[2].versions?.size)
        }
        m("model.LinkTarget") {
            val t = model("model.LinkTarget", ListSerializer(LinkTarget.serializer()), strict = true)
            assertEquals(LinkTarget.FILE, t[0].kind); assertEquals(LinkTarget.LOCAL, t[1].kind)
        }
        m("model.AgentLink") { model("model.AgentLink", ListSerializer(AgentLink.serializer()), strict = true) }
        m("model.LinkedFolder") { assertEquals(true, model("model.LinkedFolder", LinkedFolder.serializer(), strict = true).truncated) }
        m("model.LinkedData") { assertEquals("http://localhost:3000/home", model("model.LinkedData", LinkedData.serializer(), strict = true).location) }
        m("model.FolderListing") { model("model.FolderListing", FolderListing.serializer(), strict = true) }
        m("model.AttachmentUpload") { model("model.AttachmentUpload", AttachmentUpload.serializer(), strict = true) }
        m("model.PushContent") { model("model.PushContent", PushContent.serializer(), strict = true) }
        // The phone keeps the push key apart from the record (sealed in Secrets), so only `pushKey` may be missing.
        for (n in listOf("model.PairedMac", "model.PairedMac.legacy")) m(n) {
            val fixture = Fixtures.json(n).jsonObject
            val mac = json.decodeFromJsonElement(PairedMac.serializer(), fixture)
            assertCovers(n, JsonObject(fixture - "pushKey"), json.encodeToJsonElement(PairedMac.serializer(), mac), strict = true)
            assertEquals(PairingCode.fingerprintHex(key00to1f), mac.id)
        }
        m("model.BuildHost") {
            val h = model("model.BuildHost", BuildHost.serializer(), strict = true)
            assertEquals("sam@STUDIO-PC.local:22", h.address)
        }
        m("model.BuildHost.minimal") { model("model.BuildHost.minimal", BuildHost.serializer(), strict = true) }
        m("model.BuildHostHealth") { model("model.BuildHostHealth", BuildHostHealth.serializer(), strict = true) }
        m("model.BuildHostHealth.unreachable") {
            val h = model("model.BuildHostHealth.unreachable", BuildHostHealth.serializer(), strict = true)
            assertEquals(listOf("timed out"), h.blockers); assertFalse(h.healthy)
        }
        m("model.BuildHostState") { model("model.BuildHostState", ListSerializer(BuildHostState.serializer()), strict = true) }
        m("model.RemoteJob") { model("model.RemoteJob", ListSerializer(RemoteJob.serializer()), strict = true) }
        m("model.RemoteJob.phases") {
            val raws = json.decodeFromJsonElement(ListSerializer(String.serializer()), Fixtures.json("model.RemoteJob.phases"))
            assertEquals(RemoteJobPhase.entries.map { it.raw }, raws)
        }
        m("model.BuildRouting") { assertEquals(BuildRoutingMode.PREFER, model("model.BuildRouting", BuildRouting.serializer(), strict = true).routingMode) }
        m("model.BuildRouting.modes") {
            val raws = json.decodeFromJsonElement(ListSerializer(String.serializer()), Fixtures.json("model.BuildRouting.modes"))
            assertEquals(BuildRoutingMode.entries.map { it.raw }, raws)
        }
        m("model.BuildHostCheckStep") { model("model.BuildHostCheckStep", ListSerializer(BuildHostCheckStep.serializer()), strict = true) }
        m("model.BuildHostKey") { model("model.BuildHostKey", BuildHostKey.serializer(), strict = true) }
        m("model.RemoteJobLogChunk") { assertEquals(4120, model("model.RemoteJobLogChunk", RemoteJobLogChunk.serializer(), strict = true).nextByte) }

        m("model.SessionDriverCapabilities") { model("model.SessionDriverCapabilities", SessionDriverCapabilities.serializer(), strict = true) }
        // Chat first.
        m("model.SessionDriverCapabilities.chatFirst") {
            val c = model("model.SessionDriverCapabilities.chatFirst", SessionDriverCapabilities.serializer(), strict = true)
            assertTrue(c.compact == true && c.liveModel == true && c.images == true)
        }
        m("model.HarnessInfo.chat") {
            val h = model("model.HarnessInfo.chat", HarnessInfo.serializer())
            assertEquals("acp", h.chatDriver); assertEquals(true, h.startsInChat)
        }
        m("model.Attention.failure") {
            val a = model("model.Attention.failure", Attention.serializer(), strict = true)
            assertTrue(a.isFailure); assertFalse(a.asksOwner)
            assertEquals(ChatFailure.AUTH, a.failure?.kind); assertEquals("a1", a.failure?.accountID)
            assertEquals(ChatFailure.RETRY_OPTION, a.options.first().id)
        }
        m("model.QueuedUserMessage") { model("model.QueuedUserMessage", ListSerializer(QueuedUserMessage.serializer()), strict = true) }
        m("model.MessageMode") {
            val raws = json.decodeFromJsonElement(ListSerializer(String.serializer()), Fixtures.json("model.MessageMode"))
            assertEquals(listOf(MessageMode.QUEUE, MessageMode.STEER), raws)
        }
        m("model.MessageWithModeReply") { model("model.MessageWithModeReply", MessageWithModeReply.serializer(), strict = true) }
        m("model.HandoffResult") { model("model.HandoffResult", HandoffResult.serializer(), strict = true) }
        m("model.TurnCheckpointSummary") { model("model.TurnCheckpointSummary", ListSerializer(TurnCheckpointSummary.serializer()), strict = true) }
        m("model.CheckpointDiffReply") { model("model.CheckpointDiffReply", CheckpointDiffReply.serializer(), strict = true) }
        m("model.CheckpointRestoreResult") { model("model.CheckpointRestoreResult", CheckpointRestoreResult.serializer(), strict = true) }
        m("model.TournamentRequest") { model("model.TournamentRequest", TournamentRequest.serializer(), strict = true) }
        m("model.TournamentMergeResult") { model("model.TournamentMergeResult", TournamentMergeResult.serializer(), strict = true) }
        m("model.ForkResult") { model("model.ForkResult", ForkResult.serializer(), strict = true) }
        m("model.TelemetryReport") { model("model.TelemetryReport", TelemetryReport.serializer(), strict = true) }
        m("model.TournamentRunSummary") { model("model.TournamentRunSummary", TournamentRunSummary.serializer(), strict = true) }

        // Remote messages: what the phone sends must match exactly; what it receives must decode.
        put("remote.hello") { sends("remote.hello", RemoteMessage.Hello("1.1.0", RemoteResume("run1", 7))) }
        put("remote.helloFresh") { sends("remote.helloFresh", RemoteMessage.Hello("1.1.0", null)) }
        put("remote.ping") { sends("remote.ping", RemoteMessage.Ping(9)) }
        put("remote.pairingProof") { sends("remote.pairingProof", RemoteMessage.PairingProof) }
        put("remote.command") { sends("remote.command", RemoteMessage.CommandMsg(CommandEnvelope(Command.Message("s1", "hi"), "r1"))) }
        put("remote.attach") { sends("remote.attach", RemoteMessage.Attach("s1")) }
        put("remote.detach") { sends("remote.detach", RemoteMessage.Detach("s1")) }
        put("remote.registerPush") {
            sends("remote.registerPush", RemoteMessage.RegisterPush(Base64.getDecoder().decode("3q2+7wEC"), "production"))
        }
        put("remote.welcome") { receives("remote.welcome", RemoteMessage.Welcome("run1", resumed = false, readOnly = false, wireVersion = 1)) }
        put("remote.welcomeReadOnly") { receives("remote.welcomeReadOnly", RemoteMessage.Welcome("run1", resumed = true, readOnly = true, wireVersion = 1)) }
        put("remote.welcomeFeatures") { receives("remote.welcomeFeatures", RemoteMessage.Welcome("run1", resumed = true, readOnly = false, wireVersion = 1, features = listOf("visibility", "readerDeltaPush", "chatDriversV2"))) }
        put("remote.notPaired") { receives("remote.notPaired", RemoteMessage.Error(RemoteMessage.NOT_PAIRED)) }
        put("remote.error") { receives("remote.error", RemoteMessage.Error("too many devices")) }
        put("remote.pairingAccepted") { receives("remote.pairingAccepted", RemoteMessage.PairingAccepted("dev1", pushKey)) }
        put("remote.pairingRejected") { receives("remote.pairingRejected", RemoteMessage.PairingRejected("Declined on the Mac.")) }
        put("remote.pong") { receives("remote.pong", RemoteMessage.Pong(5)) }
        put("remote.attachFailed") { receives("remote.attachFailed", RemoteMessage.AttachFailed("s1", "limit")) }
        put("remote.pushRegistered") { receives("remote.pushRegistered", RemoteMessage.PushRegistered) }
        put("remote.event") { receives("remote.event", RemoteMessage.Event(7, ServerEvent.TurnsChanged("s1")), writable = false) }
        put("remote.eventUnsequenced") {
            receives("remote.eventUnsequenced", RemoteMessage.Event(0, ServerEvent.Reply("r1", true, null, null)), writable = false)
        }
        put("remote.eventBuildHosts") {
            val e = RemoteMessage.decode(Fixtures.json("remote.eventBuildHosts")) as RemoteMessage.Event
            val hosts = (e.event as ServerEvent.BuildHosts).hosts
            assertEquals("studio", hosts.first().id)
            payload("remote.eventBuildHosts", body("remote.eventBuildHosts").getValue("event").jsonObject.getValue("buildHosts").jsonObject["hosts"],
                ListSerializer(BuildHostState.serializer()), hosts, strict = true)
        }

        // Pairing and pushes.
        put("pairing.qr") { assertEquals(null, PairingPayload.parse(Fixtures["pairing.qr"])!!.os) }
        put("pairing.qrMac") {
            val p = PairingPayload.parse(Fixtures["pairing.qrMac"])!!
            assertEquals("mac", p.os); assertEquals("Mac mini", p.macName)
        }
        put("pairing.qrWindows") {
            val p = PairingPayload.parse(Fixtures["pairing.qrWindows"])!!
            assertEquals("windows", p.os); assertEquals("STUDIO-PC", p.macName)
            assertEquals(listOf("studio-pc.tail1.ts.net"), p.hosts); assertEquals(7651, p.port)
            assertEquals(Fixtures["pairing.computerID"], p.computerID)
        }
        put("pairing.code") { assertEquals(Fixtures["pairing.code"], PairingCode.code(ByteArray(32) { (it * 3 % 256).toByte() })) }
        put("pairing.fingerprint") { assertEquals(Fixtures["pairing.fingerprint"], PairingCode.fingerprintHex(key00to1f)) }
        put("pairing.computerID") {
            // First 8 bytes of SHA-256 of the public key, in hex.
            assertEquals(Fixtures["pairing.computerID"], PairingCode.fingerprintHex(key00to1f))
            assertEquals("630dcd2966c43366", Fixtures["pairing.computerID"])
        }
        put("push.key") { assertTrue(Base64.getDecoder().decode(Fixtures["push.key"]).contentEquals(pushKey)) }
        put("push.sealed") { assertEquals("kernel", PushContent.open(Fixtures["push.sealed"], pushKey)?.title) }
        put("push.alertPayload") {
            val body = Fixtures.json("push.alertPayload").jsonObject
            val data = mapOf("c" to (body.getValue("c") as JsonPrimitive).content, "e" to (body.getValue("e") as JsonPrimitive).content)
            val keys = mapOf("other" to ByteArray(32) { 8 }, Fixtures["pairing.computerID"] to pushKey)
            val opened = PushEnvelope.open(data, keys)!!
            assertEquals(Fixtures["pairing.computerID"], opened.computerID)
            assertEquals("at1", opened.content.attentionID)
        }
    }

    // ---- what is not, and why ------------------------------------------------------------------------

    private val skipped: Map<String, String> = buildMap {
        val macOnly = "Mac app only; the gateway refuses it from a phone and the phone never sends it"
        listOf(
            "upsertProject", "removeProject", "backgroundWork", "upsertAccount", "removeAccount", "removeSession",
            "setSessionAutoTitle", "createPairingOffer", "confirmPairing", "listDevices", "setDeviceReadOnly",
            "remoteNetworkStatus", "setVisibility", "checkHarnessUpdates", "updateHarness", "harnessReleaseNotes",
            "setHarnessAutoUpdate", "setHarnessLaunchDefaults", "setAdmissionPolicy", "heavyJobAction", "callTool", "toolResponse",
            "upsertTask", "removeTask", "editProposal", "listChanges", "fileDiff", "sendReview", "prAction", "instructionStack",
            "lintInstructions", "applyLintFix", "sideQuestion", "writeInstructionFile", "instructionHistory", "listTranscripts",
            "transcriptTurns", "openTranscript", "transcriptCheckpoints", "rewindTranscript", "usageReport", "searchConversation",
        ).forEach { put("command.$it", macOnly) }
        listOf("upsertBuildHost", "removeBuildHost", "testBuildHost", "generateBuildHostKey", "setBuildRouting", "setBuildRoutingDefault",
            "cleanBuildHostMirrors").forEach { put("command.$it", "Build computer edits: the gateway refuses them from a phone, so the app shows no edit UI") }
        put("command.resize", "Terminal size travels in the terminal attach, not as a command, from a phone")
        put("command.hello", "Local socket handshake; a phone says hello with remote.hello")
        put("command.helloWindows", "Local socket handshake; a phone says hello with remote.hello")

        val unread = "Not a phone event: decodes as Unknown and is skipped (checked below)"
        listOf("system", "policy", "toolRequest", "toolResult", "claims", "claimsSome", "devices",
            "pairingRequest", "pairingResolved", "remoteNetwork", "localNetwork", "daemonAccess", "remoteSims").forEach { put("event.$it", unread) }
        put("event.output", "Terminal bytes reach a phone as 0x02 frames, not as this event")

        val notOnPhone = "No phone screen reads it; it isn't part of any reply or event the phone handles"
        listOf("ClientHello", "SystemSnapshot", "AdmissionPolicy", "FileClaim", "FileChange", "InstructionStack", "LintFinding",
            "InstructionVersion", "TranscriptSummary", "TranscriptCheckpoint", "HarnessReleaseNotes", "PairingOffer", "RemoteNetworkStatus",
            "UsageReport", "ConversationSearchResult").forEach { put("model.$it", notOnPhone) }
        put("model.DeviceInfo", "The Mac's device list; the phone only sends its own name and model while pairing")
        put("model.BuildHostsFile", "The Mac's saved build computer file on disk, never on the wire")
        put("model.HarnessLaunchDefaults.startIn", "Launch defaults are set from the Mac's settings; the phone neither reads nor sends them")
    }

    // ---- tests ---------------------------------------------------------------------------------------

    @Test fun everyLineIsCheckedOrSkippedWithAReason() {
        val lines = Fixtures.names.filter { n -> prefixes.any { n.startsWith(it) } }
        val missing = lines.filter { it !in checks && it !in skipped }
        assertTrue("wire.tsv lines with no check and no skip reason: $missing", missing.isEmpty())
        val both = checks.keys.intersect(skipped.keys)
        assertTrue("checked and skipped: $both", both.isEmpty())
        val stale = (checks.keys + skipped.keys).filter { it !in Fixtures.names }
        assertTrue("names not in wire.tsv: $stale", stale.isEmpty())
        assertTrue(skipped.values.all { it.isNotBlank() })
    }

    @Test fun everyCheckedLineRoundTrips() {
        val failures = checks.mapNotNull { (name, check) ->
            runCatching { check() }.exceptionOrNull()?.let { "$name: ${it.message ?: it::class.simpleName}" }
        }
        assertTrue(failures.joinToString("\n"), failures.isEmpty())
    }

    @Test fun skippedEventsDecodeQuietly() {
        skipped.keys.filter { it.startsWith("event.") }.forEach { name ->
            assertTrue(name, ServerEvent.decode(Fixtures.json(name)) is ServerEvent.Unknown)
        }
    }

    @Test fun snapshotCarriesHostBuildComputersAndJobs() {
        val s = (ServerEvent.decode(Fixtures.json("event.snapshotHost")) as ServerEvent.Snapshot).state
        assertNotNull(s.host)
        val hosts = assertNotNullList(s.buildHosts)
        assertTrue(hosts.isNotEmpty())
        val studio = hosts.first { it.id == "studio" }
        assertEquals("windows", studio.host.os ?: studio.health?.os)
        assertEquals("job1", studio.activeJobID)
        assertTrue(assertNotNullList(s.remoteJobs).isNotEmpty())
    }

    @Test fun unknownKindsAndPhasesFallBack() {
        assertEquals(ClientKind.CLI, ClientKind.of("toaster"))
        assertEquals(ClientKind.CLI, ClientKind.of(null))
        assertEquals(RemoteJobPhase.RUNNING, RemoteJobPhase.of("warming"))
        assertEquals(BuildRoutingMode.OFFER, BuildRoutingMode.of("sometimes"))
        val job = json.decodeFromString(RemoteJob.serializer(), """{"id":"j","phase":"warming","queuedAt":"2026-11-06T21:20:00Z","futureField":1}""")
        assertFalse(job.jobPhase.finished)
    }

    private fun <T> assertNotNullList(list: List<T>?): List<T> { assertNotNull(list); return list!! }
}
