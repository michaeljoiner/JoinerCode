package com.joinercode.android.ui

import android.Manifest
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.os.Bundle
import android.speech.RecognitionListener
import android.speech.RecognitionSupport
import android.speech.RecognitionSupportCallback
import android.speech.RecognizerIntent
import android.speech.SpeechRecognizer
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.graphics.vector.addPathNodes
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import androidx.core.content.ContextCompat
import java.util.Locale

/** Pure helpers for dictation, kept free of Android types so they run in plain JVM tests. */
object DictationText {
    /** Existing text, a separating space, then the transcript. No doubled spaces, nothing added for an empty side. */
    fun join(base: String, transcript: String): String {
        val t = transcript.trim()
        if (t.isEmpty()) return base
        if (base.isBlank()) return t
        return if (base.last().isWhitespace()) base + t else "$base $t"
    }

    /** What to do when the recognizer reports an error code (the SpeechRecognizer.ERROR_* values). */
    sealed interface ErrorAction {
        /** Nothing heard; start listening again if the user hasn't stopped. */
        data object Restart : ErrorAction
        /** Stop, tell the user. */
        data class Stop(val message: String) : ErrorAction
    }

    const val ERROR_NETWORK_TIMEOUT = 1
    const val ERROR_NETWORK = 2
    const val ERROR_AUDIO = 3
    const val ERROR_SERVER = 4
    const val ERROR_CLIENT = 5
    const val ERROR_SPEECH_TIMEOUT = 6
    const val ERROR_NO_MATCH = 7
    const val ERROR_RECOGNIZER_BUSY = 8
    const val ERROR_INSUFFICIENT_PERMISSIONS = 9
    const val ERROR_LANGUAGE_NOT_SUPPORTED = 12
    const val ERROR_LANGUAGE_UNAVAILABLE = 13

    fun classify(error: Int): ErrorAction = when (error) {
        ERROR_NO_MATCH, ERROR_SPEECH_TIMEOUT -> ErrorAction.Restart
        ERROR_RECOGNIZER_BUSY -> ErrorAction.Stop("The speech recognizer is busy. Try again in a moment.")
        ERROR_CLIENT -> ErrorAction.Stop("Dictation stopped. Tap the mic to start again.")
        ERROR_INSUFFICIENT_PERMISSIONS -> ErrorAction.Stop("Microphone access is off. Turn it on in Settings to dictate.")
        ERROR_AUDIO -> ErrorAction.Stop("Couldn't use the microphone.")
        ERROR_NETWORK, ERROR_NETWORK_TIMEOUT, ERROR_SERVER -> ErrorAction.Stop("Speech recognition needs a network connection or a downloaded language pack.")
        ERROR_LANGUAGE_NOT_SUPPORTED, ERROR_LANGUAGE_UNAVAILABLE -> ErrorAction.Stop("Speech recognition isn't available for this language yet.")
        else -> ErrorAction.Stop("Dictation failed. Tap the mic to try again.")
    }

    /** Silent restarts in a row before giving up, so a quiet room doesn't spin the recognizer forever. */
    const val MAX_SILENT_RESTARTS = 4
}

/** Hands out session numbers; a callback is only honoured if it carries the latest one. */
class SessionGate {
    var current: Int = 0
        private set

    fun next(): Int { current += 1; return current }
    fun invalidate() { current += 1 }
    fun isCurrent(id: Int): Boolean = id == current
}

/** Speech engines report here. Always called on the main thread; the controller drops calls from stale sessions. */
interface DictationSink {
    /** Replace this segment's dictated text (the whole segment so far, not a delta). */
    fun update(text: String)
    /** The segment is final; later updates append after it. */
    fun commit()
    fun notice(message: String)
    /** Stop dictating and show [message]. */
    fun fail(message: String)
    /** This engine can't run on this device (missing model, load error). The controller falls back to the system recognizer. */
    fun unusable(reason: String)
}

/** One speech-to-text backend. [start] and [stop] are called on the main thread. */
interface DictationEngine {
    fun start(sink: DictationSink)
    /** Release everything; must be safe to call twice and from any state. */
    fun stop()
}

/**
 * Dictation into any text field. [read] and [write] get and set the whole field text.
 * Everything here runs on the main thread. Nothing is ever sent; the transcript only lands in the field.
 * Engine choice: Moonshine (downloaded, MIT) when its model is installed and verified, otherwise the
 * phone's own recognizer, which also covers the time the model is still downloading.
 */
class DictationController(private val context: Context, private val read: () -> String, private val write: (String) -> Unit) {
    var listening by mutableStateOf(false)
        private set
    /** Something to show the user under the field (download progress, a problem). */
    var notice by mutableStateOf<String?>(null)

    private val gate = SessionGate()
    private var engine: DictationEngine? = null
    private var base = ""

    val available: Boolean
        get() = SystemSpeechEngine.isAvailable(context) || MoonshineModel.installed(context)

    fun hasPermission(): Boolean = ContextCompat.checkSelfPermission(context, Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED

    fun start() {
        if (listening) return
        if (!hasPermission()) { notice = "Microphone access is off. Turn it on in Settings to dictate."; return }
        if (!available) { notice = "Speech recognition isn't available on this device."; return }
        notice = null
        val id = gate.next()
        listening = true
        val useMoonshine = MoonshineModel.installed(context) && !MoonshineModel.broken
        if (!useMoonshine) MoonshineModel.ensureInBackground(context) { msg -> notice = msg }
        run(id, if (useMoonshine) MoonshineEngine(context) else SystemSpeechEngine(context))
    }

    fun stop() {
        gate.invalidate()
        listening = false
        release()
    }

    private fun release() {
        val e = engine ?: return
        engine = null
        runCatching { e.stop() }
    }

    private fun run(id: Int, next: DictationEngine) {
        release()
        base = read()
        engine = next
        val sink = object : DictationSink {
            override fun update(text: String) { if (gate.isCurrent(id)) write(DictationText.join(base, text)) }
            override fun commit() { if (gate.isCurrent(id)) base = read() }
            override fun notice(message: String) { if (gate.isCurrent(id)) this@DictationController.notice = message }
            override fun fail(message: String) {
                if (!gate.isCurrent(id)) return
                gate.invalidate()
                listening = false
                release()
                this@DictationController.notice = message
            }
            override fun unusable(reason: String) {
                if (!gate.isCurrent(id)) return
                MoonshineModel.broken = true
                this@DictationController.notice = reason
                if (SystemSpeechEngine.isAvailable(context)) run(id, SystemSpeechEngine(context)) else fail(reason)
            }
        }
        runCatching { next.start(sink) }.onFailure { sink.fail("Couldn't start dictation.") }
    }
}

/**
 * The phone's own recognizer. On-device when available (API 31+), with the language model downloaded
 * first on API 33+; otherwise the standard recognizer with EXTRA_PREFER_OFFLINE. Restarts itself after
 * each utterance until stopped, so dictation runs until the user taps stop.
 */
class SystemSpeechEngine(private val context: Context) : DictationEngine {
    companion object {
        fun isAvailable(context: Context): Boolean = runCatching {
            (Build.VERSION.SDK_INT >= 31 && SpeechRecognizer.isOnDeviceRecognitionAvailable(context)) || SpeechRecognizer.isRecognitionAvailable(context)
        }.getOrDefault(false)
    }

    private val gate = SessionGate()
    private var sink: DictationSink? = null
    private var recognizer: SpeechRecognizer? = null
    private var silentRestarts = 0
    private var onDevice = false
    private var active = false

    override fun start(sink: DictationSink) {
        this.sink = sink
        active = true
        silentRestarts = 0
        prepare(gate.next())
    }

    override fun stop() {
        active = false
        gate.invalidate()
        release()
        sink = null
    }

    /** Decide the engine, making sure the on-device language model exists first on API 33+. */
    private fun prepare(id: Int) {
        val onDeviceOK = Build.VERSION.SDK_INT >= 31 && runCatching { SpeechRecognizer.isOnDeviceRecognitionAvailable(context) }.getOrDefault(false)
        if (!onDeviceOK) { begin(id, preferOnDevice = false); return }
        if (Build.VERSION.SDK_INT < 33) { begin(id, preferOnDevice = true); return }
        val probe = runCatching { SpeechRecognizer.createOnDeviceSpeechRecognizer(context) }.getOrNull()
        if (probe == null) { begin(id, preferOnDevice = false); return }
        val intent = recognizerIntent()
        runCatching {
            probe.checkRecognitionSupport(intent, ContextCompat.getMainExecutor(context), object : RecognitionSupportCallback {
                override fun onSupportResult(support: RecognitionSupport) {
                    runCatching { probe.destroy() }
                    if (!gate.isCurrent(id)) return
                    val tag = Locale.getDefault().toLanguageTag()
                    val lang = Locale.getDefault().language
                    fun List<String>.has() = any { it.equals(tag, true) || it.substringBefore('-').equals(lang, true) }
                    when {
                        support.installedOnDeviceLanguages.has() -> begin(id, preferOnDevice = true)
                        support.supportedOnDeviceLanguages.has() || support.pendingOnDeviceLanguages.has() -> downloadModel(id)
                        else -> begin(id, preferOnDevice = false)
                    }
                }

                override fun onError(error: Int) {
                    runCatching { probe.destroy() }
                    if (gate.isCurrent(id)) begin(id, preferOnDevice = false)
                }
            })
        }.onFailure {
            runCatching { probe.destroy() }
            if (gate.isCurrent(id)) begin(id, preferOnDevice = false)
        }
    }

    private fun downloadModel(id: Int) {
        val probe = runCatching { SpeechRecognizer.createOnDeviceSpeechRecognizer(context) }.getOrNull()
        if (probe == null) { begin(id, preferOnDevice = false); return }
        val intent = recognizerIntent()
        runCatching {
            if (Build.VERSION.SDK_INT >= 34) {
                probe.triggerModelDownload(intent, ContextCompat.getMainExecutor(context), object : android.speech.ModelDownloadListener {
                    override fun onProgress(completedPercent: Int) {}
                    override fun onScheduled() {}
                    override fun onSuccess() {
                        runCatching { probe.destroy() }
                        if (gate.isCurrent(id)) sink?.fail("Speech model ready. Tap the mic to dictate.")
                    }
                    override fun onError(error: Int) {
                        runCatching { probe.destroy() }
                        if (gate.isCurrent(id)) begin(id, preferOnDevice = false)
                    }
                })
                sink?.notice("Downloading the speech model. This only happens once.")
            } else {
                probe.triggerModelDownload(intent)
                runCatching { probe.destroy() }
                sink?.fail("Downloading the speech model. Try the mic again in a minute.")
            }
        }.onFailure {
            runCatching { probe.destroy() }
            if (gate.isCurrent(id)) begin(id, preferOnDevice = false)
        }
    }

    private fun recognizerIntent() = Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH).apply {
        putExtra(RecognizerIntent.EXTRA_LANGUAGE_MODEL, RecognizerIntent.LANGUAGE_MODEL_FREE_FORM)
        putExtra(RecognizerIntent.EXTRA_LANGUAGE, Locale.getDefault().toLanguageTag())
        putExtra(RecognizerIntent.EXTRA_PARTIAL_RESULTS, true)
        putExtra(RecognizerIntent.EXTRA_MAX_RESULTS, 1)
        putExtra(RecognizerIntent.EXTRA_PREFER_OFFLINE, true)
        putExtra(RecognizerIntent.EXTRA_CALLING_PACKAGE, context.packageName)
        // Allow a natural pause while dictating before the recognizer closes the utterance (we restart it anyway).
        putExtra(RecognizerIntent.EXTRA_SPEECH_INPUT_COMPLETE_SILENCE_LENGTH_MILLIS, 2500L)
        putExtra(RecognizerIntent.EXTRA_SPEECH_INPUT_POSSIBLY_COMPLETE_SILENCE_LENGTH_MILLIS, 2500L)
    }

    /** Create the recognizer and start one listening cycle. */
    private fun begin(id: Int, preferOnDevice: Boolean) {
        if (!gate.isCurrent(id) || !active) return
        release()
        onDevice = preferOnDevice
        val r = runCatching {
            if (preferOnDevice && Build.VERSION.SDK_INT >= 31) SpeechRecognizer.createOnDeviceSpeechRecognizer(context)
            else SpeechRecognizer.createSpeechRecognizer(context)
        }.getOrNull()
        if (r == null) { sink?.fail("Speech recognition isn't available on this device."); return }
        recognizer = r
        r.setRecognitionListener(Listener(id))
        runCatching { r.startListening(recognizerIntent()) }.onFailure { sink?.fail("Couldn't start dictation.") }
    }

    private fun release() {
        val r = recognizer ?: return
        recognizer = null
        runCatching { r.setRecognitionListener(null) }
        runCatching { r.cancel() }
        runCatching { r.destroy() }
    }

    private fun restart(id: Int) {
        if (!gate.isCurrent(id) || !active) return
        begin(id, onDevice)
    }

    private inner class Listener(val id: Int) : RecognitionListener {
        private fun text(b: Bundle?): String =
            b?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)?.firstOrNull().orEmpty()

        override fun onPartialResults(partialResults: Bundle?) {
            if (!gate.isCurrent(id)) return
            val t = text(partialResults)
            if (t.isNotBlank()) sink?.update(t)
        }

        override fun onResults(results: Bundle?) {
            if (!gate.isCurrent(id)) return
            val t = text(results)
            if (t.isNotBlank()) { sink?.update(t); sink?.commit(); silentRestarts = 0 } else silentRestarts += 1
            if (silentRestarts > DictationText.MAX_SILENT_RESTARTS) { sink?.fail("Stopped listening after a quiet spell."); return }
            restart(id)
        }

        override fun onError(error: Int) {
            if (!gate.isCurrent(id)) return
            when (val action = DictationText.classify(error)) {
                is DictationText.ErrorAction.Restart -> {
                    silentRestarts += 1
                    if (silentRestarts > DictationText.MAX_SILENT_RESTARTS) sink?.fail("Stopped listening after a quiet spell.") else restart(id)
                }
                is DictationText.ErrorAction.Stop -> sink?.fail(action.message)
            }
        }

        override fun onReadyForSpeech(params: Bundle?) {}
        override fun onBeginningOfSpeech() {}
        override fun onRmsChanged(rmsdB: Float) {}
        override fun onBufferReceived(buffer: ByteArray?) {}
        override fun onEndOfSpeech() {}
        override fun onEvent(eventType: Int, params: Bundle?) {}
    }
}

/** Remembers a controller for one field and destroys the recognizer when the screen leaves composition. */
@Composable
fun rememberDictation(read: () -> String, write: (String) -> Unit): DictationController {
    val context = LocalContext.current
    val readNow by rememberUpdatedState(read)
    val writeNow by rememberUpdatedState(write)
    val controller = remember(context) { DictationController(context, { readNow() }, { writeNow(it) }) }
    DisposableEffect(controller) { onDispose { controller.stop() } }
    return controller
}

/** Mic toggle. Asks for the microphone on first use. Hidden when this device has no recognizer. */
@Composable
fun MicButton(dictation: DictationController, modifier: Modifier = Modifier) {
    if (!dictation.available) return
    val c = JC.c
    val permission = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
        if (granted) dictation.start() else dictation.notice = "Microphone access is off. Turn it on in Settings to dictate."
    }
    val on = dictation.listening
    IconButton(
        { if (on) dictation.stop() else if (dictation.hasPermission()) dictation.start() else permission.launch(Manifest.permission.RECORD_AUDIO) },
        modifier.size(40.dp).clip(CircleShape).background(if (on) c.accent else c.surface),
    ) {
        if (on) Box(Modifier.size(14.dp).clip(RoundedCornerShape(3.dp)).background(c.onAccent))
        else Icon(MicIcon, "Dictate", tint = c.text, modifier = Modifier.size(22.dp))
    }
}

private val MicIcon: ImageVector by lazy {
    ImageVector.Builder("Mic", 24.dp, 24.dp, 24f, 24f).addPath(
        pathData = addPathNodes("M12,14c1.66,0 3,-1.34 3,-3L15,5c0,-1.66 -1.34,-3 -3,-3S9,3.34 9,5v6c0,1.66 1.34,3 3,3zM17.3,11c0,3 -2.54,5.1 -5.3,5.1S6.7,14 6.7,11L5,11c0,3.41 2.72,6.23 6,6.72L11,21h2v-3.28c3.28,-0.48 6,-3.3 6,-6.72h-1.7z"),
        fill = SolidColor(QI.Light.text),
    ).build()
}
