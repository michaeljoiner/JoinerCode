package com.joinercode.android.ui

import android.content.Context
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.MediaRecorder
import android.net.ConnectivityManager
import android.os.Handler
import android.os.Looper
import ai.moonshine.voice.Transcriber
import ai.moonshine.voice.TranscriptEvent
import java.io.File
import java.net.HttpURLConnection
import java.net.URL
import java.security.MessageDigest
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

/** The English Small Streaming model (MIT, 123M parameters), fetched once from a pinned URL and verified by SHA-256. */
object MoonshineModel {
    const val NAME = "small-streaming-en"
    const val BASE_URL = "https://download.moonshine.ai/model/small-streaming-en/quantized_26_11_02/"
    const val ARCH = 4 // JNI.MOONSHINE_MODEL_ARCH_SMALL_STREAMING

    /** File name to SHA-256 (hex). */
    val files = linkedMapOf(
        "adapter.ort" to "100d4806a3ba19b739fa9ae5c952e4d5267983090eea4a085e08d3e0bfd6875b",
        "cross_kv.ort" to "aa0ed033b7065ef744c36dce00228c708b43f2f2410e8ec782a960105c8595f7",
        "decoder_kv.ort" to "e4fae3869851b861177b5e1619c77ec9262365b2747ec322298d11753e88b38d",
        "encoder.ort" to "f61486dc7b017cee99196366dcc977a173f45f2f387b0b7977695d0f0565d234",
        "frontend.model.ort" to "4a8d5ef7e99a5e3011dbf09ffac4176056587f2aec20f885d606b9f55fbed408",
        "frontend.weights.ort" to "5379f3dfebe849c6cbacf84f0aa7441956f9572efe1720d44aa267e7dff93056",
        "streaming_config.json" to "26f02b6afb22d60871a5efd85c3d38e569cc0ddb6c5eb6e93d3260152ae8a47a",
        "tokenizer.bin" to "6884b35fd6377d4c4d32336a0bc152f36b64d1e45b6503683cdc238250a8472d",
    )

    /** Set when the engine failed to load this run, so we stop picking it until the app restarts. */
    @Volatile var broken = false

    private val running = AtomicBoolean(false)
    private val worker = Executors.newSingleThreadExecutor { r -> Thread(r, "moonshine-download").apply { isDaemon = true } }
    private val main = Handler(Looper.getMainLooper())

    fun dir(context: Context) = File(context.filesDir, "moonshine/$NAME")

    /** True once the model directory was completed and verified. Cheap: checks a marker plus file sizes, not hashes. */
    fun installed(context: Context): Boolean {
        val d = dir(context)
        return File(d, ".verified").exists() && files.keys.all { File(d, it).isFile }
    }

    private fun metered(context: Context): Boolean =
        runCatching { (context.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager).isActiveNetworkMetered }.getOrDefault(true)

    /** Starts the download if it isn't running and the network isn't metered. Never blocks. [say] runs on the main thread. */
    fun ensureInBackground(context: Context, say: (String) -> Unit) {
        if (installed(context) || broken) return
        val app = context.applicationContext
        if (metered(app)) { say("Using the phone's recognizer. The better speech model (about 140 MB) downloads on Wi-Fi."); return }
        if (!running.compareAndSet(false, true)) return
        say("Downloading a better speech model (about 140 MB) in the background. Using the phone's recognizer for now.")
        worker.execute {
            val ok = runCatching { download(app) }.getOrDefault(false)
            running.set(false)
            if (!ok) main.post { say("Couldn't download the speech model. Using the phone's recognizer.") }
        }
    }

    private fun download(context: Context): Boolean {
        val target = dir(context)
        val tmp = File(target.parentFile, "$NAME.part").apply { deleteRecursively(); mkdirs() }
        for ((name, sha) in files) {
            val out = File(tmp, name)
            val conn = URL(BASE_URL + name).openConnection() as HttpURLConnection
            conn.connectTimeout = 15_000
            conn.readTimeout = 30_000
            try {
                if (conn.responseCode != 200) { tmp.deleteRecursively(); return false }
                val md = MessageDigest.getInstance("SHA-256")
                conn.inputStream.use { input -> out.outputStream().use { o ->
                    val buf = ByteArray(64 * 1024)
                    while (true) { val n = input.read(buf); if (n < 0) break; md.update(buf, 0, n); o.write(buf, 0, n) }
                } }
                if (md.digest().joinToString("") { "%02x".format(it) } != sha) { tmp.deleteRecursively(); return false }
            } finally { conn.disconnect() }
        }
        File(tmp, ".verified").writeText("ok")
        target.deleteRecursively()
        return tmp.renameTo(target)
    }
}

/**
 * Moonshine Small Streaming, running locally. Loads the model and records on one worker thread; every
 * result goes to the main thread. [stop] only raises a flag; the worker releases the mic and the model itself.
 */
class MoonshineEngine(private val context: Context) : DictationEngine {
    private val main = Handler(Looper.getMainLooper())
    @Volatile private var stopped = false

    override fun start(sink: DictationSink) {
        stopped = false
        Thread({ run(sink) }, "moonshine-dictation").apply { isDaemon = true }.start()
    }

    override fun stop() { stopped = true }

    private fun post(block: () -> Unit) { main.post { if (!stopped) block() } }

    private fun run(sink: DictationSink) {
        var transcriber: Transcriber? = null
        var record: AudioRecord? = null
        var stream = -1
        try {
            val t = Transcriber()
            transcriber = t
            runCatching { t.loadFromFiles(MoonshineModel.dir(context).absolutePath, MoonshineModel.ARCH) }
                .onFailure { main.post { if (!stopped) sink.unusable("Couldn't load the speech model. Using the phone's recognizer.") }; return }
            if (stopped) return
            val visitor = object : TranscriptEvent.Visitor {
                override fun onLineStarted(e: TranscriptEvent.LineStarted) { text(e.line?.text, false) }
                override fun onLineUpdated(e: TranscriptEvent.LineUpdated) { text(e.line?.text, false) }
                override fun onLineTextChanged(e: TranscriptEvent.LineTextChanged) { text(e.line?.text, false) }
                override fun onLineSpeakersChanged(e: TranscriptEvent.LineSpeakersChanged) {}
                override fun onLineCompleted(e: TranscriptEvent.LineCompleted) { text(e.line?.text, true) }
                override fun onError(e: TranscriptEvent.Error) {}
                fun text(s: String?, done: Boolean) {
                    val v = s.orEmpty()
                    post { if (v.isNotBlank()) sink.update(v); if (done) sink.commit() }
                }
            }
            t.addListener { ev -> runCatching { ev.accept(visitor) } }
            stream = t.createStream()
            val rate = 16_000
            val minBuf = AudioRecord.getMinBufferSize(rate, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_FLOAT)
            if (minBuf <= 0) { main.post { if (!stopped) sink.fail("Couldn't use the microphone.") }; return }
            val frames = maxOf(minBuf / 4, rate / 10)
            val r = AudioRecord(MediaRecorder.AudioSource.VOICE_RECOGNITION, rate, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_FLOAT, frames * 4 * 2)
            record = r
            if (r.state != AudioRecord.STATE_INITIALIZED) { main.post { if (!stopped) sink.fail("Couldn't use the microphone.") }; return }
            t.startStream(stream)
            r.startRecording()
            val buf = FloatArray(frames)
            while (!stopped) {
                val n = r.read(buf, 0, buf.size, AudioRecord.READ_BLOCKING)
                if (n < 0) { main.post { if (!stopped) sink.fail("Couldn't use the microphone.") }; break }
                if (n > 0) t.addAudioToStream(stream, buf.copyOf(n), rate)
            }
        } catch (e: Throwable) {
            main.post { if (!stopped) sink.unusable("The speech model failed. Using the phone's recognizer.") }
        } finally {
            runCatching { record?.stop() }
            runCatching { record?.release() }
            val t = transcriber
            if (t != null) {
                if (stream >= 0) { runCatching { t.stopStream(stream) }; runCatching { t.freeStream(stream) } }
                runCatching { t.removeAllListeners() }
                runCatching { t.close() }
            }
        }
    }
}
