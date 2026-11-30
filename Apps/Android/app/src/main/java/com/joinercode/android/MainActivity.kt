package com.joinercode.android

import android.Manifest
import android.app.Application
import android.content.Intent
import android.content.pm.PackageManager
import android.hardware.biometrics.BiometricManager.Authenticators
import android.hardware.biometrics.BiometricPrompt
import android.os.Bundle
import android.os.CancellationSignal
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import com.joinercode.android.app.AppModel
import com.joinercode.android.ui.JoinerTheme
import com.joinercode.android.ui.RootScreen
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlin.coroutines.resume

class JoinerApp : Application() {
    lateinit var model: AppModel
        private set

    override fun onCreate() {
        super.onCreate()
        model = AppModel(this)
    }
}

class MainActivity : ComponentActivity() {
    private val model get() = (application as JoinerApp).model

    override fun onCreate(savedInstanceState: Bundle?) {
        enableEdgeToEdge()
        super.onCreate(savedInstanceState)
        model.authenticator = { reason -> authenticate(reason) }
        handle(intent)
        setContent { JoinerTheme { RootScreen(model) } }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        handle(intent)
    }

    override fun onStart() {
        super.onStart()
        model.onForeground()
    }

    override fun onStop() {
        super.onStop()
        if (!isChangingConfigurations) model.onBackground()
    }

    override fun onDestroy() {
        super.onDestroy()
        if (model.authenticator != null && isFinishing) model.authenticator = null
    }

    fun askForNotifications() {
        if (checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
            requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 1)
        }
    }

    private fun handle(intent: Intent?) {
        intent ?: return
        if (BuildConfig.DEBUG && intent.getBooleanExtra("demo", false)) model.startDemo()
        // Debug builds only: lets a locked test phone show the app for screenshots over adb.
        if (BuildConfig.DEBUG && intent.getBooleanExtra("overLock", false)) { setShowWhenLocked(true); setTurnScreenOn(true) }
        val computer = intent.getStringExtra(EXTRA_COMPUTER)
        val s = intent.getStringExtra(EXTRA_SESSION)
        val a = intent.getStringExtra(EXTRA_ATTENTION)
        val p = intent.getStringExtra(EXTRA_PROPOSAL)
        if (s != null || a != null || p != null) model.openFromNotification(computer, s, a, p)
    }

    /** Fingerprint, face or the screen lock, before an Allow that grants something risky. */
    private suspend fun authenticate(reason: String): Boolean = suspendCancellableCoroutine { cont ->
        val signal = CancellationSignal()
        cont.invokeOnCancellation { signal.cancel() }
        val prompt = BiometricPrompt.Builder(this)
            .setTitle(reason)
            .setAllowedAuthenticators(Authenticators.BIOMETRIC_STRONG or Authenticators.DEVICE_CREDENTIAL)
            .build()
        runCatching {
            prompt.authenticate(signal, mainExecutor, object : BiometricPrompt.AuthenticationCallback() {
                override fun onAuthenticationSucceeded(result: BiometricPrompt.AuthenticationResult) { if (cont.isActive) cont.resume(true) }
                override fun onAuthenticationError(errorCode: Int, errString: CharSequence) {
                    if (!cont.isActive) return
                    // No lock screen at all: nothing could unlock, so it goes through, as iOS does without a passcode.
                    cont.resume(errorCode == BiometricPrompt.BIOMETRIC_ERROR_NO_DEVICE_CREDENTIAL)
                }
            })
        }.onFailure { if (cont.isActive) cont.resume(false) }
    }

    companion object {
        const val EXTRA_COMPUTER = "computerID"
        const val EXTRA_SESSION = "sessionID"
        const val EXTRA_ATTENTION = "attentionID"
        const val EXTRA_PROPOSAL = "proposalID"
    }
}
