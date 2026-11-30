package com.joinercode.android.ui

import android.content.ClipboardManager
import android.content.Context
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.google.mlkit.vision.barcode.common.Barcode
import com.google.mlkit.vision.codescanner.GmsBarcodeScannerOptions
import com.google.mlkit.vision.codescanner.GmsBarcodeScanning
import com.joinercode.android.MainActivity
import com.joinercode.android.app.AppModel
import com.joinercode.android.app.PairedComputer
import com.joinercode.android.app.PendingPairing
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

private sealed interface Step {
    data object Scan : Step
    data class Starting(val host: String? = null) : Step
    data class Waiting(val code: String) : Step
    data object Notifications : Step
    /** `details`: each host tried and what happened. `tailscale`: offer the Play Store link. */
    data class Failed(val message: String, val details: List<String> = emptyList(), val tailscale: Boolean = false) : Step
}

/**
 * Pairs a computer. The first one fills the screen; `adding` is Add computer, opened over the paired app with
 * a way back. Scanning a computer that is already paired updates it instead of adding it twice.
 */
@Composable
fun PairingScreen(model: AppModel, adding: Boolean = false) {
    val c = JC.c
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    var step by remember { mutableStateOf<Step>(Step.Scan) }
    var showPaste by remember { mutableStateOf(false) }
    var job by remember { mutableStateOf<Job?>(null) }
    var session by remember { mutableStateOf<PendingPairing?>(null) }
    var finished by remember { mutableStateOf<PairedComputer?>(null) }

    fun begin(qr: String) {
        if (step != Step.Scan) return
        step = Step.Starting()
        job = scope.launch {
            try {
                val s = model.startPairing(qr) { host -> if (step is Step.Starting) step = Step.Starting(host) }
                session = s
                step = Step.Waiting(s.code)
                finished = withContext(Dispatchers.IO) { s.awaitResult() }
                step = Step.Notifications
            } catch (e: Exception) {
                if (step != Step.Scan) step = failure(e)
            }
        }
    }

    Column(
        Modifier.fillMaxSize().safeDrawingPadding().verticalScroll(rememberScrollState()).padding(horizontal = 24.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        if (adding) {
            Row(Modifier.fillMaxWidth()) {
                TextButton({ job?.cancel(); session?.cancel(); model.back() }) { Text("Cancel", color = c.accent, fontSize = 16.sp) }
            }
        }
        Spacer(Modifier.height(if (adding) 16.dp else 48.dp))
        Text(if (adding) "Add a computer" else "Pair with your computer", color = c.text, fontSize = 28.sp, fontWeight = FontWeight.Bold,
            textAlign = TextAlign.Center)
        Text("On the Mac or PC open JoinerCode Settings, Devices, Add phone.",
            Modifier.padding(top = 8.dp), color = c.text2, fontSize = 15.sp, textAlign = TextAlign.Center)
        Spacer(Modifier.height(40.dp))
        when (val s = step) {
            Step.Scan -> Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(14.dp)) {
                PrimaryButton("Scan the code", Modifier.widthIn(min = 240.dp)) {
                    val options = GmsBarcodeScannerOptions.Builder().setBarcodeFormats(Barcode.FORMAT_QR_CODE).build()
                    GmsBarcodeScanning.getClient(context, options).startScan()
                        .addOnSuccessListener { code -> code.rawValue?.let { begin(it) } }
                        .addOnFailureListener { model.show("Scanning isn't available. Paste the code instead.") }
                }
                TextButton({ showPaste = true }) { Text("Paste pairing code", color = c.accent, fontSize = 16.sp) }
                if (!model.hasVpn()) {
                    Text("Tailscale isn't connected on this phone, so the computer can't be reached yet.",
                        Modifier.padding(top = 20.dp), color = c.amber, fontSize = 14.sp, textAlign = TextAlign.Center)
                    TextButton({ openTailscale(context) }) { Text("Get Tailscale", color = c.accent, fontSize = 16.sp) }
                }
                Text("This phone reaches your computers over Tailscale. Install the Tailscale app here and sign in with the same account as the computer first.",
                    Modifier.padding(top = 20.dp), color = c.text2, fontSize = 13.sp, textAlign = TextAlign.Center)
            }
            is Step.Starting -> Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(14.dp)) {
                CircularProgressIndicator(color = c.accent)
                Text(s.host?.let { "Trying $it…" } ?: "Reading the code…", color = c.text2, fontSize = 15.sp, textAlign = TextAlign.Center)
            }
            is Step.Waiting -> Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(14.dp)) {
                Text("Both screens must show", color = c.text2, fontSize = 15.sp)
                Text(if (s.code.length == 6) s.code.take(3) + " " + s.code.takeLast(3) else s.code,
                    color = c.text, fontSize = 44.sp, fontFamily = FontFamily.Monospace, fontWeight = FontWeight.SemiBold, letterSpacing = 6.sp)
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    CircularProgressIndicator(Modifier.size(16.dp), color = c.text2, strokeWidth = 2.dp)
                    Text("Waiting for you to confirm on the computer", color = c.text2, fontSize = 15.sp)
                }
                TextButton({ job?.cancel(); session?.cancel(); step = Step.Scan }) { Text("Cancel", color = c.accent) }
                Text("Keys stay on this phone.", color = c.text2, fontSize = 13.sp)
            }
            Step.Notifications -> Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(14.dp)) {
                Text("Get told when an agent needs you", color = c.text, fontSize = 20.sp, fontWeight = FontWeight.SemiBold, textAlign = TextAlign.Center)
                Text("Notifications come over the link to your computer. Turn on Stay connected in Settings to get them while the app is closed.",
                    color = c.text2, fontSize = 15.sp, textAlign = TextAlign.Center)
                PrimaryButton("Turn on notifications", Modifier.fillMaxWidth()) {
                    (context as? MainActivity)?.askForNotifications()
                    finished?.let(model::completePairing)
                }
                TextButton({ finished?.let(model::completePairing) }) { Text("Not now", color = c.text2) }
            }
            is Step.Failed -> Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(14.dp)) {
                Text("Couldn't pair", color = c.text, fontSize = 20.sp, fontWeight = FontWeight.SemiBold)
                Text(s.message, color = c.text, fontSize = 15.sp, textAlign = TextAlign.Center)
                if (s.details.isNotEmpty()) {
                    Column(Modifier.fillMaxWidth().padding(top = 4.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                        s.details.forEach { Text(it, color = c.text2, fontSize = 13.sp, fontFamily = FontFamily.Monospace) }
                    }
                }
                if (s.tailscale) {
                    PrimaryButton("Get Tailscale", Modifier.fillMaxWidth()) { openTailscale(context) }
                    TextButton({ step = Step.Scan }) { Text("Try again", color = c.accent, fontSize = 16.sp) }
                } else {
                    PrimaryButton("Try again", Modifier.fillMaxWidth()) { step = Step.Scan }
                }
            }
        }
    }

    if (showPaste) {
        var pasted by remember { mutableStateOf("") }
        AlertDialog(
            onDismissRequest = { showPaste = false },
            title = { Text("Pairing code") },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    OutlinedTextField(pasted, { pasted = it }, singleLine = true, label = { Text("JCPAIR1:…") },
                        visualTransformation = PasswordVisualTransformation())
                    TextButton({
                        val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
                        cm.primaryClip?.getItemAt(0)?.coerceToText(context)?.toString()?.let { pasted = it }
                    }) { Text("Paste from clipboard") }
                }
            },
            confirmButton = {
                TextButton({ val v = pasted.trim(); showPaste = false; if (v.isNotEmpty()) begin(v) }, enabled = pasted.isNotBlank()) { Text("Pair") }
            },
            dismissButton = { TextButton({ showPaste = false }) { Text("Cancel") } },
        )
    }
}

private const val NEEDS_TAILSCALE = "Can't reach the computer. Install Tailscale and sign in with the same account as the computer, then try again."

/** What went wrong, in plain words, with the hosts tried and their errors. Never a bare "failed". */
private fun failure(e: Exception): Step.Failed = when (e) {
    is AppModel.NoTailnet -> Step.Failed(
        "$NEEDS_TAILSCALE This phone has no VPN connection, and the computer is only reachable over Tailscale.",
        e.hosts.map { "$it:${e.port}  not tried: no Tailscale connection" }, tailscale = true)
    is com.joinercode.android.remote.PairingUnreachable -> Step.Failed(
        NEEDS_TAILSCALE + " If Tailscale is on, check that the computer is awake and JoinerCode is running.",
        e.attempts.map { (h, why) -> "$h:${e.port}  $why" }, tailscale = true)
    is IllegalArgumentException -> Step.Failed(e.message ?: "That isn't a JoinerCode pairing code.")
    is com.joinercode.android.remote.PairingRejected -> Step.Failed(e.message ?: "The computer declined.")
    else -> Step.Failed("Pairing failed: ${e.message ?: e.javaClass.simpleName}")
}

/** The Play Store page for Tailscale, or its web page when the store app is missing. */
private fun openTailscale(context: Context) {
    val store = android.content.Intent(android.content.Intent.ACTION_VIEW, android.net.Uri.parse("market://details?id=com.tailscale.ipn"))
    val web = android.content.Intent(android.content.Intent.ACTION_VIEW, android.net.Uri.parse("https://play.google.com/store/apps/details?id=com.tailscale.ipn"))
    runCatching { context.startActivity(store) }.onFailure { runCatching { context.startActivity(web) } }
}
