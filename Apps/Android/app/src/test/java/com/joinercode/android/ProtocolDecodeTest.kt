package com.joinercode.android

import com.joinercode.android.protocol.AgentFile
import com.joinercode.android.protocol.Command
import com.joinercode.android.protocol.CommandEnvelope
import com.joinercode.android.protocol.DeliveryState
import com.joinercode.android.protocol.FilePreview
import com.joinercode.android.protocol.JoinerWire
import com.joinercode.android.protocol.MessageReceipt
import com.joinercode.android.protocol.NewSessionRequest
import com.joinercode.android.protocol.OptionRole
import com.joinercode.android.protocol.ReadableCursor
import com.joinercode.android.protocol.ReadableImageData
import com.joinercode.android.protocol.ReadableTurnsPage
import com.joinercode.android.protocol.RemoteMessage
import com.joinercode.android.protocol.RemoteResume
import com.joinercode.android.protocol.ServerEvent
import com.joinercode.android.protocol.SessionState
import com.joinercode.android.protocol.TurnKind
import com.joinercode.android.protocol.parseInstant
import com.joinercode.android.store.ClientStore
import kotlinx.serialization.builtins.ListSerializer
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonElement
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.time.Instant

/** Decodes what the Swift encoders write, and encodes what the Swift decoders expect. */
class ProtocolDecodeTest {
    private val t0 = Instant.ofEpochSecond(1_794_000_000)

    private fun event(name: String) = ServerEvent.decode(Fixtures.json(name))

    @Test fun snapshotDecodesEverything() {
        val e = event("event.snapshot") as ServerEvent.Snapshot
        val s = e.state
        assertEquals("JoinerCode", s.projects.single().name)
        assertEquals(2, s.projects.single().sortIndex)
        assertEquals(t0, s.projects.single().createdAt)
        val kernel = s.sessions.first { it.id == "s1" }
        assertEquals(SessionState.READY, kernel.sessionState)
        assertEquals(123_456_789_012L, kernel.residentBytes)
        assertEquals("claude-opus-5-5", kernel.metrics?.model)
        assertEquals(41.5, kernel.metrics?.contextPercent!!, 0.0)
        assertEquals(t0.plusSeconds(3600), kernel.usageLimit?.until)
        assertEquals(true, kernel.chatMode)
        assertTrue(s.sessions.first { it.id == "s2" }.isCoordinator)
        val a = s.attention.single()
        assertEquals(3, a.version)
        assertEquals("yes", a.allowOption?.id)
        assertEquals("no", a.denyOption?.id)
        assertEquals("\u001b", a.denyOption?.keystrokes)
        assertEquals(OptionRole.ALLOW_ALWAYS, a.options[1].optionRole)
        assertTrue(a.isAllowing(a.options[1]))
        assertFalse(a.isLowRisk)
        assertEquals("Claude Code", s.harnesses.single().displayName)
        assertEquals("Max", s.accounts.single().label)
        assertEquals("worker", s.proposals!!.single().spawn.single().title)
        assertEquals("Research", s.subagents!!["s1"]!!.single().title)
    }

    @Test fun incrementalEvents() {
        assertEquals("s2", (event("event.sessionUpserted") as ServerEvent.SessionUpserted).session.id)
        assertEquals("s2", (event("event.sessionRemoved") as ServerEvent.SessionRemoved).id)
        assertEquals("rm -rf build", (event("event.attentionRaised") as ServerEvent.AttentionRaised).attention.detail)
        val resolved = event("event.attentionResolved") as ServerEvent.AttentionResolved
        assertEquals("at1", resolved.id); assertEquals("mac", resolved.by)
        val reply = event("event.reply") as ServerEvent.Reply
        assertTrue(reply.ok); assertEquals("""{"delivery":"queued"}""", reply.payloadJSON); assertNull(reply.error)
        val err = event("event.replyError") as ServerEvent.Reply
        assertFalse(err.ok); assertEquals("stale answer", err.error)
        assertEquals("s1", (event("event.turnsChanged") as ServerEvent.TurnsChanged).sessionID)
        val subs = event("event.subagents") as ServerEvent.Subagents
        assertEquals("s1", subs.sessionID); assertEquals(3, subs.list.single().toolCount)
        assertEquals("Start two workers", (event("event.proposalUpserted") as ServerEvent.ProposalUpserted).proposal.title)
        // A case the phone doesn't use is skipped, not an error.
        assertTrue(event("event.claims") is ServerEvent.Unknown)
    }

    @Test fun unknownValuesDoNotBreakDecoding() {
        val json = """{"sessionUpserted":{"_0":{"id":"x","projectID":"p","harnessID":"h","title":"t","cwd":"/","state":"somethingNew",
            "startedAt":"2026-11-06T21:20:00.123Z","updatedAt":"2026-11-06T21:20:00Z","tools":["teleporter"],"newField":{"a":1}}}}"""
        val s = (ServerEvent.decode(Json.parseToJsonElement(json)) as ServerEvent.SessionUpserted).session
        assertEquals(SessionState.WORKING, s.sessionState)
        assertEquals(parseInstant("2026-11-06T21:20:00.123Z"), s.startedAt)
        assertTrue(ServerEvent.decode(Json.parseToJsonElement("""{"brandNewEvent":{"x":1}}""")) is ServerEvent.Unknown)
    }

    @Test fun remoteMessagesDecode() {
        val w = RemoteMessage.decode(Fixtures.json("remote.welcome")) as RemoteMessage.Welcome
        assertEquals("run1", w.runID); assertFalse(w.resumed); assertFalse(w.readOnly); assertEquals(1, w.wireVersion)
        val e = RemoteMessage.decode(Fixtures.json("remote.event")) as RemoteMessage.Event
        assertEquals(7L, e.seq); assertEquals(ServerEvent.TurnsChanged("s1"), e.event)
        assertEquals(RemoteMessage.NOT_PAIRED, (RemoteMessage.decode(Fixtures.json("remote.notPaired")) as RemoteMessage.Error).message)
        val acc = RemoteMessage.decode(Fixtures.json("remote.pairingAccepted")) as RemoteMessage.PairingAccepted
        assertEquals("dev1", acc.deviceID); assertTrue(acc.pushKey.all { it == 7.toByte() } && acc.pushKey.size == 32)
        assertEquals("Declined on the Mac.", (RemoteMessage.decode(Fixtures.json("remote.pairingRejected")) as RemoteMessage.PairingRejected).reason)
        assertEquals(RemoteMessage.Pong(5), RemoteMessage.decode(Fixtures.json("remote.pong")))
        assertEquals(RemoteMessage.AttachFailed("s1", "limit"), RemoteMessage.decode(Fixtures.json("remote.attachFailed")))
        // The second welcome the gateway sends on an open link when the Mac flips the read-only switch.
        val flip = RemoteMessage.decode(Fixtures.json("remote.welcomeReadOnly")) as RemoteMessage.Welcome
        assertEquals("run1", flip.runID); assertTrue(flip.resumed); assertTrue(flip.readOnly)
    }

    @Test fun hookSignalsDecodeFromSwift() {
        val card = (event("event.hookPermission") as ServerEvent.AttentionRaised).attention
        assertEquals("high", card.risk); assertFalse(card.isLowRisk)
        assertEquals(listOf("allow", "always", "deny"), card.options.map { it.id })
        assertEquals("allow", card.allowOption?.id); assertEquals("deny", card.denyOption?.id)
        val r = card.request!!
        assertEquals("Edit", r.tool); assertEquals("/x/a.swift", r.path); assertEquals("-old\n+new", r.diff)
        assertEquals("ag1", r.agentID); assertEquals("Explore", r.agentType); assertEquals("pr-1", r.promptID)
        assertNull(r.command); assertNull(r.multiSelect); assertNull(r.mcpServer)
        val q = (event("event.hookQuestion") as ServerEvent.AttentionRaised).attention
        assertEquals("low", q.risk); assertTrue(q.isLowRisk); assertTrue(q.acceptsText)
        assertEquals("AskUserQuestion", q.request?.tool); assertEquals(true, q.request?.multiSelect)
        // A card from the screen has no request.
        assertNull((event("event.attentionRaised") as ServerEvent.AttentionRaised).attention.request)

        val sending = (event("event.deliverySending") as ServerEvent.Delivery).delivery
        assertEquals(DeliveryState.SENDING, sending.deliveryState); assertEquals("d1", sending.id); assertEquals(t0, sending.updatedAt)
        val delivered = (event("event.deliveryDelivered") as ServerEvent.Delivery).delivery
        assertEquals(DeliveryState.DELIVERED, delivered.deliveryState); assertEquals("pr-1", delivered.promptID)
        assertEquals(t0.plusSeconds(2), delivered.updatedAt)
        val lost = (event("event.deliveryNotDelivered") as ServerEvent.Delivery).delivery
        assertEquals(DeliveryState.NOT_DELIVERED, lost.deliveryState); assertEquals("The agent never took it.", lost.reason)

        val start = (event("event.turnStart") as ServerEvent.Turn).marker
        assertFalse(start.isEnd); assertEquals("pr-1", start.promptID); assertNull(start.failed); assertEquals(t0, start.at)
        val end = (event("event.turnEndFailed") as ServerEvent.Turn).marker
        assertTrue(end.isEnd); assertEquals(true, end.failed)

        val note = (event("event.agentNotification") as ServerEvent.Notification).notification
        assertEquals("Claude Code", note.title); assertEquals("Claude needs your permission", note.body); assertEquals("s1", note.sessionID)
        val osc9 = (event("event.agentNotificationOSC9") as ServerEvent.Notification).notification
        assertNull(osc9.title); assertEquals("Build done", osc9.body)

        val reply = event("event.replyDelivery") as ServerEvent.Reply
        assertEquals(MessageReceipt("typed", "d1"), MessageReceipt.parse(reply.payloadJSON))
        val refused = event("event.replyReadOnly") as ServerEvent.Reply
        assertFalse(refused.ok); assertEquals("this device is read-only", refused.error)

        val snap = (event("event.snapshotDeliveries") as ServerEvent.Snapshot).state
        assertEquals("d1", snap.deliveries?.single()?.id)
    }

    private fun same(expected: String, actual: JsonElement) = assertEquals(Fixtures.json(expected), actual)

    @Test fun remoteMessagesEncodeAsSwiftDecodes() {
        same("remote.hello", RemoteMessage.encode(RemoteMessage.Hello("1.1.0", RemoteResume("run1", 7))))
        same("remote.helloFresh", RemoteMessage.encode(RemoteMessage.Hello("1.1.0", null)))
        same("remote.ping", RemoteMessage.encode(RemoteMessage.Ping(9)))
        same("remote.pairingProof", RemoteMessage.encode(RemoteMessage.PairingProof))
        same("remote.command", RemoteMessage.encode(RemoteMessage.CommandMsg(CommandEnvelope(Command.Message("s1", "hi"), "r1"))))
    }

    @Test fun commandsEncodeAsSwiftDecodes() {
        fun cmd(name: String, c: Command, id: String) = same(name, CommandEnvelope(c, id).toJson())
        cmd("command.message", Command.Message("s1", "hi"), "r1")
        cmd("command.answer", Command.Answer("at1", 3, "no", null), "r2")
        cmd("command.answerText", Command.Answer("at1", 3, null, "go"), "r3")
        cmd("command.readableTurns", Command.ReadableTurns("s1", ReadableCursor.delta("e.4", "t1")), "r4")
        cmd("command.readableTurnsFirst", Command.ReadableTurns("s1", null), "r5")
        cmd("command.subagentTurns", Command.SubagentTurns("s1", "sa1", null), "r6")
        cmd("command.readableImage", Command.ReadableImageCmd("s1", null, "img1"), "r7")
        cmd("command.readFile", Command.ReadFile("s1", "out/index.html"), "r8")
        cmd("command.listAgentFiles", Command.ListAgentFiles("s1"), "r8b")
        cmd("command.resolveProposal", Command.ResolveProposal("pr1", true), "r9")
        cmd("command.stopSession", Command.StopSession("s1"), "r10")
        cmd("command.restartSession", Command.RestartSession("s1", false), "r11")
        cmd("command.resumeSession", Command.ResumeSession("s1"), "r12")
        cmd("command.renameSession", Command.RenameSession("s1", "new"), "r13")
        cmd("command.sessionAction", Command.SessionActionCmd("s1", "handOff"), "r14")
        cmd("command.revokeDevice", Command.RevokeDevice("dev1"), "r15")
        cmd("command.newSession", Command.NewSession(NewSessionRequest("p1", "claude", initialPrompt = "go")), "r16")
        cmd("command.sendInput", Command.SendInput("s1", "\u001b[A"), "r20")
        // The line the transport writes parses back to the same thing.
        assertEquals(Fixtures.json("command.message"), Json.parseToJsonElement(ClientStore.encodeEnvelope(CommandEnvelope(Command.Message("s1", "hi"), "r1"))))
    }

    @Test fun readablePagesDecode() {
        val page = JoinerWire.json.decodeFromString(ReadableTurnsPage.serializer(), Fixtures["page.full"])
        assertTrue(page.available); assertEquals("e2", page.cursor); assertEquals(true, page.hasEarlier); assertEquals("e.1", page.revision)
        assertEquals(listOf("u1", "a1", "t1", "t2", "e1", "e2"), page.turns.map { it.id })
        assertEquals(TurnKind.OWNER, page.turns[0].turnKind)
        assertEquals(true, page.turns[1].streaming)
        val tool = page.turns[2]
        assertEquals("Bash", tool.tool); assertEquals("a\nb", tool.call?.output); assertEquals(true, tool.call?.truncated)
        assertEquals(20, tool.images!!.single().height)
        assertEquals("kernel", page.turns[3].call?.peer?.name); assertTrue(page.turns[3].call!!.peer!!.outgoing)
        assertEquals("peer", page.turns[4].event?.style)
        assertEquals("Set model", page.turns[5].event?.body)

        val delta = JoinerWire.json.decodeFromString(ReadableTurnsPage.serializer(), Fixtures["page.delta"])
        assertEquals(12, delta.turns.single().textFrom)
        val whole = delta.expanded(page.turns)!!
        assertEquals("**Hi** there more", whole.turns[1].text)
        assertNull(whole.turns[1].textFrom)
        assertEquals(6, whole.turns.size)
        assertNull(whole.order)

        val off = JoinerWire.json.decodeFromString(ReadableTurnsPage.serializer(), Fixtures["page.unavailable"])
        assertFalse(off.available); assertEquals("No transcript yet.", off.reason)
        assertEquals("image/png", JoinerWire.json.decodeFromString(ReadableImageData.serializer(), Fixtures["imageData"]).mediaType)
        assertEquals("# Hi", JoinerWire.json.decodeFromString(FilePreview.serializer(), Fixtures["filePreview"]).text)
        val doc = JoinerWire.json.decodeFromString(FilePreview.serializer(), Fixtures["model.FilePreview.file"])
        assertEquals("file", doc.kind); assertEquals("UEsDBA==", doc.data)
        val files = JoinerWire.json.decodeFromString(ListSerializer(AgentFile.serializer()), Fixtures["model.AgentFile"])
        assertEquals(2, files.size)
        assertEquals("/Users/o/Code/app/report.html", files[0].path)
        assertEquals(true, files[0].written); assertNull(files[1].written)
        assertEquals(java.time.Instant.parse("2026-11-06T21:20:00Z"), files[0].modified)
        // A kind this build doesn't know decodes as a plain string rather than failing the list.
        val odd = JoinerWire.json.decodeFromString(ListSerializer(AgentFile.serializer()), """[{"path":"/a/b.x","size":1,"modified":"2026-11-06T21:20:00Z","kind":"hologram"}]""")
        assertEquals("hologram", odd.single().kind)
    }

    /** The coordinator start, as coordinator-start-spec.md and PhoneCoordinatorStartTests pin it. */
    @Test fun coordinatorStartAndFolderCommandsEncode() {
        val req = NewSessionRequest("p1", "claude", accountID = "a1", title = "Coordinator", initialPrompt = "Plan the release",
            useWorktree = false, role = "coordinator", model = "opus", effort = "low")
        val expected = Json.parseToJsonElement("""{"command":{"newSession":{"_0":{"projectID":"p1","harnessID":"claude","accountID":"a1",
            "title":"Coordinator","initialPrompt":"Plan the release","tools":[],"useWorktree":false,"role":"coordinator","model":"opus","effort":"low"}}},"requestID":"r1"}""")
        assertEquals(expected, CommandEnvelope(Command.NewSession(req), "r1").toJson())
        assertEquals(Json.parseToJsonElement("""{"listFolders":{}}"""), Command.ListFolders(null).toJson())
        assertEquals(Json.parseToJsonElement("""{"addProject":{"path":"/Users/o/x","create":false}}"""), Command.AddProject("/Users/o/x", false).toJson())
    }
}
