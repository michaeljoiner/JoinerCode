package com.joinercode.android

import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import com.joinercode.android.protocol.Attention
import com.joinercode.android.protocol.AttentionOption
import com.joinercode.android.protocol.BuildHost
import com.joinercode.android.protocol.ChatFailure
import com.joinercode.android.protocol.BuildHostHealth
import com.joinercode.android.protocol.BuildHostState
import com.joinercode.android.protocol.RemoteJob
import com.joinercode.android.protocol.RemoteJobLogChunk
import kotlinx.serialization.builtins.ListSerializer
import com.joinercode.android.protocol.FullState
import com.joinercode.android.protocol.HarnessInfo
import com.joinercode.android.protocol.HostInfo
import com.joinercode.android.protocol.JoinerWire
import com.joinercode.android.protocol.Project
import com.joinercode.android.protocol.Proposal
import com.joinercode.android.protocol.ReadableEvent
import com.joinercode.android.protocol.ReadableImage
import com.joinercode.android.protocol.ReadablePatchHunk
import com.joinercode.android.protocol.ReadablePeer
import com.joinercode.android.protocol.ReadableTodo
import com.joinercode.android.protocol.ReadableToolCall
import com.joinercode.android.protocol.ReadableTurn
import com.joinercode.android.protocol.ReadableTurnsPage
import com.joinercode.android.protocol.Session
import com.joinercode.android.protocol.SessionMetrics
import com.joinercode.android.protocol.SpawnRequest
import com.joinercode.android.remote.ChannelMode
import com.joinercode.android.remote.NoiseCipherState
import com.joinercode.android.remote.NoiseHandshake
import com.joinercode.android.remote.PairedMac
import com.joinercode.android.remote.X25519
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put
import java.io.ByteArrayOutputStream
import java.io.DataInputStream
import java.io.OutputStream
import java.net.InetAddress
import java.net.ServerSocket
import java.time.Instant
import java.util.Base64
import kotlin.concurrent.thread

/**
 * Debug builds only: stand-in computers on loopback that speak the real protocol (IK handshake, framing,
 * hello and welcome, events, request replies), so the app's screens and its whole network and crypto path
 * can be checked on a phone without the daemon. Two of them: a Mac and a Windows PC, so the computer pages,
 * the grouped Inbox and the computer screens all have something to show. Start with `adb shell am start -n
 * com.joinercode.android/.MainActivity --ez demo true`. Nothing is saved.
 */
@Suppress("unused")
object DemoMac {
    /** The Mac alone (kept for callers from before the PC). */
    fun start(): PairedMac = DemoComputer(pc = false).start()

    /** The Mac, then the PC. AppModel.startDemo calls this. */
    fun startAll(): List<PairedMac> = listOf(DemoComputer(pc = false).start(), DemoComputer(pc = true).start())
}

private val json = JoinerWire.json

private class DemoComputer(private val pc: Boolean) {
    private val now = Instant.now()
    private fun ago(s: Long) = now.minusSeconds(s)

    @Volatile private var turns = demoTurns()
    @Volatile private var attention = if (pc) listOf(
        Attention("pa1", "w2", "permission", "PowerShell", "cargo build --release -p jc-daemon",
            listOf(AttentionOption("yes", "Yes", "1", true, "allow"), AttentionOption("no", "No", "\u001b", role = "deny")),
            createdAt = ago(25), version = 1, risk = "medium"),
    ) else listOf(
        Attention("at1", "s2", "permission", "Bash", "xcodebuild -scheme Trail -destination 'platform=iOS Simulator,name=iPhone 17' test",
            listOf(AttentionOption("yes", "Yes", "1", true, "allow"), AttentionOption("always", "Yes, don't ask again", "2", role = "allowAlways"),
                AttentionOption("no", "No", "\u001b", role = "deny")), createdAt = ago(40), version = 2, risk = "high",
            request = com.joinercode.android.protocol.AttentionRequest(tool = "Bash",
                command = "xcodebuild -scheme Trail -destination 'platform=iOS Simulator,name=iPhone 17' test",
                summary = "Run the Trail tests on the iPhone 17 simulator", reason = "To check that the retry works after a sync conflict.",
                alwaysRule = "Bash(xcodebuild:*) in this project")),
        // A chat session that lost its login: the failure card on the Inbox and on the agent.
        Attention("at2", "s5", "error", "Claude Code is signed out", "Not logged in. Please run /login.",
            listOf(AttentionOption(ChatFailure.RETRY_OPTION, "Retry"), AttentionOption(ChatFailure.TERMINAL_OPTION, "Open in Terminal"),
                AttentionOption(ChatFailure.DISMISS_OPTION, "Dismiss")),
            createdAt = ago(120), failure = ChatFailure(ChatFailure.AUTH, accountID = "acc1")),
        // A question that comes with a Showcase page to look at first.
        Attention("at3", "s1", "question", "Ship the plan as written?", null,
            listOf(AttentionOption("yes", "Yes, ship it", "1", true), AttentionOption("no", "Not yet", "2")),
            acceptsText = true, createdAt = ago(200), pageID = "pg3", pageTitle = "Launch plan"),
    )
    // Build computers and jobs: on the Mac a Windows PC running a cargo build and an idle MacBook; on the PC a
    // Mac for Apple builds. The running job prints a line a second while someone watches it.
    @Volatile private var jobs = demoJobs()
    @Volatile private var watching = false
    private val runningLog = StringBuilder(
        if (pc) "== xcodebuild test -scheme Tide on mini ==\nSending 214 files (3.1 MB)\nBuild settings from command line:\n"
        else "== cargo build --release on studio ==\nSending 412 files (8.0 MB)\n   Compiling jc-protocol v0.1.0 (C:\\Users\\sam\\JoinerBuilds\\JoinerCode\\crates\\jc-protocol)\n")
    private var tick = 0

    @Volatile private var proposals = if (pc) emptyList() else listOf(
        Proposal("pr1", "p1", "s1", "idea", "Start a worker to fix the flaky timer test", "The timer test fails one run in five on CI.",
            listOf("Fix TimerTests"), listOf(SpawnRequest("claude", "timer fix", "Fix the flaky timer test")), createdAt = ago(300)),
    )

    fun start(): PairedMac {
        val key = X25519.generatePrivateKey()
        val server = ServerSocket(0, 4, InetAddress.getByName("127.0.0.1"))
        thread(isDaemon = true, name = if (pc) "demo-pc" else "demo-mac") {
            while (true) {
                val s = runCatching { server.accept() }.getOrNull() ?: break
                thread(isDaemon = true) { runCatching { serve(s, key) } }
            }
        }
        val pub = Base64.getEncoder().encodeToString(X25519.publicKey(key))
        return if (pc) PairedMac("demo-pc", "Demo PC", pub, listOf("127.0.0.1"), server.localPort, "demo-device-pc", platform = "windows")
        else PairedMac("demo", "Demo Mac", pub, listOf("127.0.0.1"), server.localPort, "demo-device")
    }

    private class Link(val input: DataInputStream, val out: OutputStream, val send: NoiseCipherState, val recv: NoiseCipherState) {
        private var seq = 0L
        @Synchronized fun write(obj: JsonObject) {
            val record = byteArrayOf(0, 0x01) + json.encodeToString(JsonObject.serializer(), obj).toByteArray()
            val ct = send.encrypt(ByteArray(0), record)
            out.write(byteArrayOf((ct.size ushr 24).toByte(), (ct.size ushr 16).toByte(), (ct.size ushr 8).toByte(), ct.size.toByte()) + ct)
            out.flush()
        }
        /** A terminal frame: 0x02, the session id's length and bytes, then the output. */
        @Synchronized fun terminal(sessionID: String, bytes: ByteArray) {
            val sid = sessionID.toByteArray()
            val ct = send.encrypt(ByteArray(0), byteArrayOf(0, 0x02, sid.size.toByte()) + sid + bytes)
            out.write(byteArrayOf((ct.size ushr 24).toByte(), (ct.size ushr 16).toByte(), (ct.size ushr 8).toByte(), ct.size.toByte()) + ct)
            out.flush()
        }
        fun event(e: JsonObject, sequenced: Boolean = true) = write(buildJsonObject {
            put("event", buildJsonObject { put("seq", if (sequenced) synchronized(this@Link) { ++seq } else 0L); put("event", e) })
        })
        fun read(): JsonObject {
            val buf = ByteArrayOutputStream()
            while (true) {
                val n = input.readInt(); val ct = ByteArray(n); input.readFully(ct)
                val r = recv.decrypt(ByteArray(0), ct)
                buf.write(r, 1, r.size - 1)
                if (r[0].toInt() == 0) break
            }
            val b = buf.toByteArray()
            return Json.parseToJsonElement(String(b, 1, b.size - 1)).jsonObject
        }
    }

    private fun serve(socket: java.net.Socket, key: ByteArray) {
        val input = DataInputStream(socket.getInputStream())
        val n = input.readInt(); val first = ByteArray(n); input.readFully(first)
        val hs = NoiseHandshake(ChannelMode.NORMAL.pattern, false, ChannelMode.NORMAL.prologue(), key)
        hs.readMessage(first.copyOfRange(1, first.size))
        val m2 = hs.writeMessage()
        socket.getOutputStream().write(byteArrayOf(0, 0, (m2.size ushr 8).toByte(), m2.size.toByte()) + m2)
        val split = hs.split()
        val link = Link(input, socket.getOutputStream(), split.send, split.receive)
        link.read()
        // The Mac lists what it does so the phone uses links; the PC lists nothing, like an older computer, to show the fallbacks.
        val features = if (pc) "" else ""","features":["chatDriversV2","permissionModes","backgroundTasks","chatFirst","tournamentsV2","pages","links","showcase"]"""
        link.write(Json.parseToJsonElement("""{"welcome":{"_0":{"wireVersion":1,"runID":"demo","resumed":false,"readOnly":false$features}}}""").jsonObject)
        link.event(wrap("snapshot", json.encodeToJsonElement(FullState.serializer(), state())))
        while (true) {
            val m = link.read()
            m["ping"]?.let { link.write(buildJsonObject { put("pong", it) }); continue }
            m["attach"]?.let { a -> a.jsonObject["sessionID"]?.jsonPrimitive?.content?.let { link.terminal(it, terminalReplay()) }; continue }
            val env = m["command"]?.jsonObject?.get("_0")?.jsonObject ?: continue
            val rid = env["requestID"]!!.jsonPrimitive.content
            val cmd = env["command"]!!.jsonObject
            val name = cmd.keys.first()
            val body = cmd[name]!!.jsonObject
            fun reply(payload: String? = null, error: String? = null) = link.event(buildJsonObject {
                put("reply", buildJsonObject { put("requestID", rid); put("ok", error == null); error?.let { put("error", it) }; payload?.let { put("payloadJSON", it) } })
            }, sequenced = false)
            when (name) {
                "readableTurns", "subagentTurns" -> {
                    val sid = body["sessionID"]!!.jsonPrimitive.content
                    val list = if (sid == "s1" || sid == "w1s" || name == "subagentTurns") turns else turns.take(3)
                    reply(json.encodeToString(ReadableTurnsPage.serializer(), ReadableTurnsPage(true, list, list.last().id, hasEarlier = false)))
                }
                "readableImage" -> reply("""{"mediaType":"image/png","data":"${picture()}"}""")
                "readFile" -> reply("""{"path":"notes/plan.md","kind":"markdown","mediaType":"text/markdown","text":"# Plan\n\n- Fix the timer\n- Ship 1.2"}""")
                "listPages" -> reply(demoPages())
                "readPage" -> reply(demoPage(body["id"]!!.jsonPrimitive.content, body["version"]?.jsonPrimitive?.content?.toIntOrNull()))
                "resolveLink" -> reply(resolveLink(body))
                "listLinks" -> reply("""[{"target":{"kind":"file","path":"/Users/o/app/showcase/index.html","title":"Review all 3 screenshots","preview":"html"},"at":"2026-12-16T15:00:00Z"},{"target":{"kind":"local","url":"http://localhost:3000/","title":"Dev server"},"at":"2026-12-16T14:00:00Z"},{"target":{"kind":"folder","path":"/Users/o/app/showcase"},"at":"2026-12-16T13:00:00Z"},{"target":{"kind":"web","url":"https://developer.android.com/guide","title":"Android guide"},"at":"2026-12-15T13:00:00Z"}]""")
                "listLinkedFolder" -> reply("""{"path":"${body["path"]!!.jsonPrimitive.content}","entries":[{"name":"shots","path":"/Users/o/app/showcase/shots","isFolder":true,"size":0,"modified":"2026-12-16T15:00:00Z"},{"name":"index.html","path":"/Users/o/app/showcase/index.html","isFolder":false,"size":420,"modified":"2026-12-16T15:00:00Z","kind":"html"},{"name":"shot1.png","path":"/Users/o/app/showcase/shot1.png","isFolder":false,"size":9000,"modified":"2026-12-16T15:00:00Z","kind":"image"}]}""")
                "readLinked" -> reply(readLinked(body["request"]!!.jsonObject))
                "message" -> {
                    val text = body["text"]!!.jsonPrimitive.content
                    reply("""{"delivery":"sent"}""")
                    thread(isDaemon = true) {
                        Thread.sleep(900)
                        turns = turns + ReadableTurn("u" + System.nanoTime(), "owner", text, at = Instant.now())
                        link.event(Json.parseToJsonElement("""{"turnsChanged":{"sessionID":"${if (pc) "w1s" else "s1"}"}}""").jsonObject)
                    }
                }
                "answer" -> {
                    val id = body["attentionID"]!!.jsonPrimitive.content
                    attention = attention.filter { it.id != id }
                    reply()
                    link.event(Json.parseToJsonElement("""{"attentionResolved":{"id":"$id","by":"android"}}""").jsonObject)
                }
                "buildHosts" -> reply(json.encodeToString(ListSerializer(BuildHostState.serializer()), buildHosts()))
                "remoteJobs" -> reply(json.encodeToString(ListSerializer(RemoteJob.serializer()), jobs))
                "remoteJobLog" -> {
                    val id = body["jobID"]!!.jsonPrimitive.content
                    val from = body["fromByte"]?.jsonPrimitive?.content?.toIntOrNull() ?: 0
                    val all = synchronized(runningLog) { logFor(id).toByteArray() }
                    val start = from.coerceIn(0, all.size)
                    val done = jobs.firstOrNull { it.id == id }?.let { com.joinercode.android.protocol.RemoteJobPhase.of(it.phase).finished } ?: true
                    reply(json.encodeToString(RemoteJobLogChunk.serializer(), RemoteJobLogChunk(String(all, start, all.size - start), all.size, done)))
                }
                "watchRemoteJob" -> {
                    val on = body["on"]?.jsonPrimitive?.content == "true"
                    reply()
                    if (on && !watching) {
                        watching = true
                        val id = body["jobID"]!!.jsonPrimitive.content
                        thread(isDaemon = true) {
                            while (watching && jobs.firstOrNull { it.id == id }?.phase == "running" && id == RUNNING) {
                                Thread.sleep(1000)
                                val line = nextLine()
                                synchronized(runningLog) { runningLog.append(line) }
                                link.event(buildJsonObject { put("remoteJobOutput", buildJsonObject { put("jobID", id); put("data", Base64.getEncoder().encodeToString(line.toByteArray())) }) })
                            }
                        }
                    } else if (!on) watching = false
                }
                "cancelRemoteJob" -> {
                    val id = body["jobID"]!!.jsonPrimitive.content
                    reply()
                    jobs = jobs.map { if (it.id == id) it.copy(phase = "cancelled", endedAt = Instant.now(), tail = "Cancelled from the phone") else it }
                    watching = false
                    jobs.firstOrNull { it.id == id }?.let { j ->
                        link.event(buildJsonObject { put("remoteJobUpserted", buildJsonObject { put("job", json.encodeToJsonElement(RemoteJob.serializer(), j)) }) })
                    }
                    link.event(buildJsonObject { put("buildHosts", buildJsonObject { put("hosts", json.encodeToJsonElement(ListSerializer(BuildHostState.serializer()), buildHosts())) }) })
                }
                "resolveProposal" -> {
                    val id = body["id"]!!.jsonPrimitive.content
                    proposals = proposals.map { if (it.id == id) it.copy(state = "approved") else it }
                    reply()
                    proposals.firstOrNull { it.id == id }?.let { link.event(wrap("proposalUpserted", json.encodeToJsonElement(Proposal.serializer(), it))) }
                }
                else -> reply()
            }
        }
    }

    // Links: a showcase page with a picture, a dev server page and a folder.
    private val showcase = """<!doctype html><html><head><meta name="viewport" content="width=device-width,initial-scale=1"><title>Showcase</title><style>body{font:17px sans-serif;margin:20px}img{max-width:100%}</style></head><body><h1>Showcase</h1><img src="shot1.png"><p><a href="shot1.png">Open the picture alone</a> or <a href="https://developer.android.com">read the docs</a>.</p></body></html>"""
    private val devPage = """<!doctype html><html><head><meta name="viewport" content="width=device-width,initial-scale=1"><title>Dev server</title></head><body style="font:17px sans-serif;margin:20px"><h1>Hello from localhost</h1><p id="t">Loading</p><script src="/app.js"></script></body></html>"""

    private fun resolveLink(body: JsonObject): String {
        val tap = body["tap"]!!.jsonObject
        val address = tap["address"]?.jsonPrimitive?.content
        val row = tap["rows"]?.let { (it as? kotlinx.serialization.json.JsonArray)?.getOrNull(tap["row"]?.jsonPrimitive?.content?.toIntOrNull() ?: 0)?.jsonPrimitive?.content }
        val html = """{"kind":"file","path":"/Users/o/app/showcase/index.html","title":"Showcase","preview":"html"}"""
        return when {
            address != null && address.contains("localhost") -> """{"kind":"local","url":"$address"}"""
            address != null && address.endsWith(".html") -> html
            address != null && address.endsWith("/") -> """{"kind":"folder","path":"/Users/o/app/showcase"}"""
            address != null && address.endsWith(".png") -> """{"kind":"file","path":"/Users/o/app/showcase/shot1.png","preview":"image"}"""
            address != null && address.endsWith(".md") -> """{"kind":"missing","path":"/Users/o/app/$address"}"""
            address != null -> "null"
            row != null && row.contains("screenshots") -> html
            else -> "null"
        }
    }

    private fun readLinked(request: JsonObject): String {
        val address = request["address"]!!.jsonPrimitive.content
        val offset = request["offset"]?.jsonPrimitive?.content?.toIntOrNull() ?: 0
        val length = request["length"]?.jsonPrimitive?.content?.toIntOrNull() ?: Int.MAX_VALUE
        val (type, bytes) = when {
            address.endsWith("/index.html") -> "text/html; charset=utf-8" to showcase.toByteArray()
            address.endsWith(".png") -> "image/png" to Base64.getDecoder().decode(picture())
            address == "http://localhost:3000/" -> "text/html; charset=utf-8" to devPage.toByteArray()
            address == "http://localhost:3000/app.js" -> "text/javascript" to "document.getElementById('t').textContent = 'Loaded app.js from the computer.'".toByteArray()
            else -> return """{"status":404,"mediaType":"text/plain","data":"","offset":0,"total":0}"""
        }
        val from = offset.coerceIn(0, bytes.size)
        val to = minOf(bytes.size.toLong(), from.toLong() + length).toInt()
        return """{"status":200,"mediaType":"$type","data":"${Base64.getEncoder().encodeToString(bytes.copyOfRange(from, to))}","offset":$from,"total":${bytes.size}}"""
    }

    private val RUNNING get() = if (pc) "pj1" else "mj1"

    private fun nextLine(): String {
        tick++
        return if (pc) "Test Case '-[TideTests.SyncTests test${tick}]' passed (0.${100 + tick % 800} seconds).\n"
        else "   Compiling jc-${listOf("term", "daemon", "remote", "harness", "ui", "mcp")[tick % 6]} v0.1.0\n"
    }

    private fun logFor(id: String): String = when (id) {
        RUNNING -> runningLog.toString()
        "mj2", "pj2" -> "== xcodebuild test -scheme Trail ==\nTest Suite 'All tests' started.\nTest Case '-[TrailTests.TimerTests testCap]' failed (0.412 seconds).\n** TEST FAILED **\n"
        else -> "== ${jobs.firstOrNull { it.id == id }?.command ?: id} ==\nFinished.\n"
    }

    private fun buildHosts(): List<BuildHostState> {
        val busy = jobs.firstOrNull { it.id == RUNNING && it.phase == "running" }
        return if (pc) listOf(
            BuildHostState(BuildHost("mini", "Sams-Mac-mini.local", "sam", os = "mac", shell = "zsh"),
                BuildHostHealth("mini", true, now, xcodeVersion = "27.1", xcodeBuild = "27A9275", freeDiskBytes = 88L * 1_073_741_824, memoryFreePercent = 41,
                    memoryTotalBytes = 32L * 1_073_741_824, onACPower = true, thermal = "nominal", busyWith = busy?.label, busySince = busy?.startedAt,
                    os = "mac", osVersion = "27.1", cpuCount = 12, cpuLoadPercent = if (busy != null) 78 else 6,
                    tools = mapOf("xcode" to "27.1", "swift" to "6.3", "node" to "24.1.0")), busy?.id),
        ) else listOf(
            BuildHostState(BuildHost("studio", "STUDIO-PC.local", "sam", port = 22, os = "windows", shell = "pwsh"),
                BuildHostHealth("studio", true, now, freeDiskBytes = 512_000_000_000, memoryFreePercent = 63, memoryTotalBytes = 64L * 1_073_741_824,
                    onACPower = true, thermal = "nominal", busyWith = busy?.label, busySince = busy?.startedAt, home = "C:\\Users\\sam",
                    warnings = listOf("no Xcode"), os = "windows", osVersion = "10.0.26100", cpuCount = 24, cpuLoadPercent = if (busy != null) 37 else 3,
                    tools = mapOf("cargo" to "1.91.0", "dotnet" to "9.0.100", "msvc" to "19.44", "node" to "24.1.0")), busy?.id),
            BuildHostState(BuildHost("mini", "Sams-Mac-mini.local", os = "mac"),
                BuildHostHealth("mini", true, now, xcodeVersion = "27.1", freeDiskBytes = 4L * 1_073_741_824, memoryFreePercent = 52, onACPower = false,
                    batteryPercent = 64, thermal = "nominal", os = "mac", osVersion = "27.1", cpuCount = 10, cpuLoadPercent = 4,
                    tools = mapOf("xcode" to "27.1", "swift" to "6.3"))),
        )
    }

    private fun demoJobs(): List<RemoteJob> = if (pc) listOf(
        RemoteJob("pj1", "mini", "w2", "w3", "landing page", "xcodebuild test", "xcodebuild test -scheme Tide", "C:\\Users\\o\\tide",
            "running", ago(95), ago(80)),
        RemoteJob("pj3", "mini", "w2", null, null, "xcodebuild build", "xcodebuild build -scheme Tide", "C:\\Users\\o\\tide",
            "succeeded", ago(4000), ago(3990), ago(3810), 0, 214, 3_200_000, tail = "** BUILD SUCCEEDED **"),
    ) else listOf(
        RemoteJob("mj1", "studio", "p1", "s1", "Coordinator", "cargo build", "cargo build --release", "/Users/o/JoinerCode",
            "running", ago(140), ago(131), syncFiles = 412, syncBytes = 8_388_608),
        RemoteJob("mj2", "mini", "p2", "s2", "timer tests", "xcodebuild test", "xcodebuild test -scheme Trail", "/Users/o/trail",
            "failed", ago(1800), ago(1790), ago(1650), 65, error = "1 test failed", tail = "** TEST FAILED **"),
        RemoteJob("mj3", "studio", "p1", null, null, "cargo test", "cargo test -p jc-protocol", "/Users/o/JoinerCode",
            "succeeded", ago(7200), ago(7195), ago(7100), 0, tail = "test result: ok. 211 passed"),
    )

    /** A Claude Code style screen at the Mac's size (120 columns), so the terminal pane has something to show. */
    private fun terminalReplay(): ByteArray {
        val esc = "\u001b"
        val rule = "─".repeat(118)
        val lines = listOf(
            "$esc[38;5;174m╭$rule╮$esc[0m",
            "$esc[38;5;174m│$esc[0m $esc[1m✻ Welcome to Claude Code$esc[0m" + " ".repeat(93) + "$esc[38;5;174m│$esc[0m",
            "$esc[38;5;174m╰$rule╯$esc[0m",
            "",
            "$esc[2m>$esc[0m Fix the flaky timer test in TimerTests.swift and run the supervision tests before you finish.",
            "",
            "$esc[32m⏺$esc[0m Read(Sources/JoinerDaemonKit/Supervision/Timer.swift)",
            "  ⎿  Read 214 lines",
            "$esc[32m⏺$esc[0m Bash(swift test --filter Supervision)",
            "  ⎿  Executed 12 tests, with 0 failures (0 unexpected) in 4.812 seconds",
            "  $esc]8;;file:///Users/o/app/showcase/index.html$esc\\$esc[4mOpen the showcase$esc[24m$esc]8;;$esc\\  and  $esc[4mReview all 3 screenshots$esc[24m",
            "  Dev server: http://localhost:3000/",
            "$esc[32m⏺$esc[0m The timer test waited on a wall clock deadline. It now uses the injected clock, so CI load no longer matters.",
            "",
            "$esc[38;5;246m$rule$esc[0m",
            "> ",
            "$esc[38;5;246m$rule$esc[0m",
            "  $esc[2m? for shortcuts$esc[0m" + " ".repeat(70) + "$esc[2mContext 38%$esc[0m",
        )
        return ("$esc[8;30;120t$esc[2J$esc[H" + lines.joinToString("\r\n")).toByteArray()
    }

    private fun wrap(name: String, value: kotlinx.serialization.json.JsonElement) = buildJsonObject { put(name, buildJsonObject { put("_0", value) }) }

    private fun picture(): String {
        val bmp = Bitmap.createBitmap(360, 240, Bitmap.Config.ARGB_8888)
        val c = Canvas(bmp)
        c.drawColor(Color.rgb(20, 40, 60))
        val p = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.rgb(100, 210, 255); textSize = 34f }
        c.drawText("Simulator screenshot", 30f, 130f, p)
        val out = ByteArrayOutputStream()
        bmp.compress(Bitmap.CompressFormat.PNG, 100, out)
        return Base64.getEncoder().encodeToString(out.toByteArray())
    }

    private fun iso(s: Long) = ago(s).toString().substringBefore('.').let { if (it.endsWith("Z")) it else it + "Z" }

    /** The Showcase: a report, a preview, and a plan saved twice. The PC lists none, like a computer from before types. */
    private fun demoPages() = """[
        {"id":"pg3","title":"Launch plan","path":"launch-plan.md","kind":"html","size":5200,"createdAt":"${iso(5000)}","updatedAt":"${iso(300)}","projectName":"JoinerCode","agentTitle":"Coordinator","type":"plan","summary":"Three steps to ship 1.2","version":2,"versions":[{"number":2,"at":"${iso(300)}","size":5200},{"number":1,"at":"${iso(5000)}","size":4100}],"sessionID":"s1"},
        {"id":"pg1","title":"Launch readiness report","path":"/Users/o/app/report.html","kind":"html","size":18432,"createdAt":"${iso(90000)}","updatedAt":"${iso(90000)}","projectName":"Trail Notes","agentTitle":"Release","type":"report","summary":"Two checks are left before 1.2 ships"},
        {"id":"pg2","title":"Paywall options, side by side","path":"/Users/o/app/paywall.html","kind":"html","size":48120,"createdAt":"${iso(180000)}","updatedAt":"${iso(180000)}","projectName":"Trail Notes","agentTitle":"Design","type":"preview","summary":"Three layouts you can tap through"}
    ]""".replace(Regex("\\s*\\n\\s*"), "")

    private fun pageHtml(body: String) = """<html><head><meta name='viewport' content='width=device-width, initial-scale=1'><style>body{font:17px sans-serif;margin:20px}</style></head><body>$body</body></html>"""

    private fun demoPage(id: String, version: Int?): String {
        val body = when {
            id == "pg3" && version == 1 -> "<h1>Launch plan</h1><ol><li>Fix the timer</li><li>Ship 1.2</li></ol>"
            id == "pg3" -> "<h1>Launch plan</h1><ol><li>Fix the timer</li><li>Run the store checks</li><li>Ship 1.2</li></ol><p><a href='https://example.com/release'>Release notes</a></p>"
            id == "pg2" -> "<h1>Paywall options</h1><p>Monthly, yearly or lifetime, shown three ways.</p>"
            else -> "<h1>Launch readiness</h1><p>Two checks are left before 1.2 ships.</p>"
        }
        return """{"path":"$id.html","kind":"html","mediaType":"text/html","text":${JsonPrimitive(pageHtml(body))}}"""
    }

    private fun state() = if (pc) pcState() else macState()

    /** A Windows PC: a Rust workspace and a Tauri app, PowerShell paths, an agent waiting on a build. */
    private fun pcState() = FullState(
        projects = listOf(Project("w1", "JoinerCode for Windows", "other", "C:\\Users\\o\\JoinerCode", sortIndex = 0, createdAt = ago(9000)),
            Project("w2", "Tide", "web", "C:\\Users\\o\\tide", sortIndex = 1, createdAt = ago(7000))),
        sessions = listOf(
            Session("w1s", "w1", "claude", title = "jc-term", state = "working", startedAt = ago(3000), updatedAt = ago(15),
                activity = "Running cargo test -p jc-term", metrics = SessionMetrics(model = "claude-opus-5-5", contextPercent = 22.0)),
            Session("w2", "w1", "claude", title = "daemon release build", state = "needsInput", startedAt = ago(2000), updatedAt = ago(25)),
            Session("w3", "w2", "codex", title = "landing page", state = "done", lastMessage = "The page builds and passes Lighthouse.", startedAt = ago(5000), updatedAt = ago(900)),
        ),
        attention = attention,
        harnesses = listOf(HarnessInfo("claude", "Claude Code", "sparkle", "#D97757", true), HarnessInfo("codex", "Codex", "c", "#10A37F", true)),
        proposals = proposals,
        host = HostInfo("windows", "Windows 11 Pro 24H2", "winpc", "x86_64"),
        buildHosts = buildHosts(),
        remoteJobs = jobs,
    )

    private fun macState() = FullState(
        projects = listOf(Project("p1", "JoinerCode", "mac", "/Users/o/JoinerCode", sortIndex = 0, createdAt = ago(9000)),
            Project("p2", "Trail", "ios", "/Users/o/trail", sortIndex = 1, createdAt = ago(8000))),
        sessions = listOf(
            Session("s1", "p1", "claude", title = "Coordinator", state = "working", role = "coordinator", startedAt = ago(5000), updatedAt = ago(20),
                activity = "Reading Gateway.swift", metrics = SessionMetrics(model = "claude-opus-5-5", contextPercent = 38.0)),
            Session("s2", "p2", "claude", title = "timer tests", state = "needsInput", startedAt = ago(4000), updatedAt = ago(40), chatMode = true),
            Session("s3", "p1", "claude", title = "android client", state = "done", lastMessage = "Built the debug APK.", startedAt = ago(3000), updatedAt = ago(600), chatMode = true),
            Session("s5", "p1", "claude", title = "release notes", state = "exited", endReason = "failed", startedAt = ago(1200), updatedAt = ago(120), chatMode = true),
            Session("s4", "p2", "opencode", title = "store listing", state = "exited", endReason = "stopped", startedAt = ago(30000), updatedAt = ago(20000)),
        ),
        attention = attention,
        harnesses = listOf(HarnessInfo("claude", "Claude Code", "sparkle", "#D97757", true), HarnessInfo("opencode", "OpenCode", "o", "#30D158", true)),
        proposals = proposals,
        host = HostInfo("mac", "macOS 27.0", "Mac mini", "arm64"),
        buildHosts = buildHosts(),
        remoteJobs = jobs,
        latestPageAt = ago(300),
    )

    private fun demoTurns(): List<ReadableTurn> = listOf(
        ReadableTurn("u1", "owner", "Can you check why the phone link drops after a network change?", at = ago(4000)),
        ReadableTurn("a1", "agent", "I'll look at the **reconnect path** first: `RemoteTransport` and the gateway's idle watchdog.", at = ago(3990)),
        ReadableTurn("t1", "tool", "Read RemoteTransport.swift", at = ago(3980), tool = "Read", call = ReadableToolCall(path = "/Users/o/JoinerCode/Sources/JoinerRemoteKit/RemoteTransport.swift")),
        ReadableTurn("t2", "tool", "Bash swift test --filter Supervision", at = ago(3970), tool = "Bash",
            call = ReadableToolCall(input = "swift test --filter Supervision", summary = "Run the supervision tests", output = "Test run with 12 tests passed")),
        ReadableTurn("t3", "tool", "Edit Supervision.swift", at = ago(3960), tool = "Edit",
            call = ReadableToolCall(path = "/x/Supervision.swift", patch = listOf(ReadablePatchHunk(10, 10, listOf("-    var cap: Double = 60", "+    var cap: Double = 30"))))),
        ReadableTurn("plan", "tool", "TodoWrite", at = ago(3950), tool = "TodoWrite", call = ReadableToolCall(todos = listOf(
            ReadableTodo("Read the reconnect path", "completed"), ReadableTodo("Shorten the backoff cap", "in_progress"), ReadableTodo("Add a test", "pending")))),
        ReadableTurn("e1", "event", "Message from kernel", at = ago(3000), event = ReadableEvent("peer", peer = ReadablePeer("kernel", "incoming"))).copy(text = "I changed the gateway's idle timeout to 120 s. Does that fit your ping pace?"),
        ReadableTurn("e2", "event", "", at = ago(2990), event = ReadableEvent("peer", peer = ReadablePeer("kernel", "incoming"))).copy(text = "Tests pass on my side."),
        ReadableTurn("o1", "tool", "message_send", at = ago(2900), tool = "mcp__joiner__message_send",
            call = ReadableToolCall(input = "Yes: pings every 20 s in the foreground, so 120 s leaves room for lost pings.", peer = ReadablePeer("kernel", "outgoing"))),
        ReadableTurn("d1", "event", "- kernel finished the idle timeout\n- media lane is waiting for review", at = ago(2000),
            event = ReadableEvent("peer", peer = ReadablePeer("JoinerCode", "incoming", digest = true))),
        ReadableTurn("t4", "tool", "Screenshot", at = ago(1000), tool = "mcp__joiner__sim_screenshot", images = listOf(ReadableImage("img1", "image/png", 360, 240))),
        ReadableTurn("a2", "agent", "Done. The link now redials **at once** when the network changes.\n\n1. The backoff cap is 30 s.\n2. A probe goes out on every path change.\n\nI wrote the notes to `notes/plan.md`.", at = ago(900)),
        ReadableTurn("u2", "owner", "Great, ship it.", at = ago(60)),
        ReadableTurn("u3", "owner", "The island cuts this off /Users/o/Library/Application\\ Support/JoinerCode/attachments/pasted-1.png " +
            "/Users/o/Library/Application\\ Support/JoinerCode/attachments/pasted-2.png", at = ago(50)),
        ReadableTurn("t5", "tool", "Read pasted-1.png", at = ago(45), tool = "Read", images = listOf(ReadableImage("img1", "image/png", 360, 240)),
            call = ReadableToolCall(path = "/Users/o/Library/Application Support/JoinerCode/attachments/pasted-1.png")),
        ReadableTurn("a3", "agent", "Opening the pull request now…", at = ago(20), streaming = true),
    )
}
