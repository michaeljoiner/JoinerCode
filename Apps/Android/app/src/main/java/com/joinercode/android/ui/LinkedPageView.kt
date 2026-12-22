package com.joinercode.android.ui

import android.annotation.SuppressLint
import android.graphics.Bitmap
import android.webkit.CookieManager
import android.webkit.WebChromeClient
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebSettings
import android.webkit.WebStorage
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import com.joinercode.android.links.PageOrigin
import com.joinercode.android.links.PageRequest
import com.joinercode.android.links.PageServer
import com.joinercode.android.protocol.Command
import com.joinercode.android.protocol.HostPath
import com.joinercode.android.protocol.LinkAddress
import com.joinercode.android.protocol.LinkedData
import com.joinercode.android.store.ClientStore
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.cancel
import kotlinx.coroutines.runBlocking
import java.io.IOException

/** Files a web view shows itself. Any other file a page links to opens in the usual preview. */
private val RENDERED = setOf("", "html", "htm", "xhtml", "svg", "png", "jpg", "jpeg", "gif", "webp", "txt", "json", "css", "js", "mp4", "webm", "mp3", "wav")

/** Whether following [address] inside the page's own web view makes sense. */
internal fun staysInPage(address: String): Boolean = LinkAddress.extension(LinkAddress.filePath(address) ?: address.substringBefore('?')) in RENDERED

/**
 * A page that lives on the computer, shown in a web view that loads what it needs on demand: the page, its
 * pictures, styles, scripts, fonts, video and `fetch` calls all come from the computer a piece at a time
 * ([PageServer]), so a page with 80 MB of pictures opens. The page reaches the computer only through this
 * session's `readLinked`: it has no file access, no bridge into the app, and nothing it stores survives it.
 */
@SuppressLint("SetJavaScriptEnabled")
@Composable
fun LinkedPageDialog(store: ClientStore, sessionID: String, address: String, title: String?, opener: LinkOpener?, onClose: () -> Unit) {
    val c = JC.c
    val origin = remember(address) { PageOrigin.forAddress(address) }
    if (origin == null) {
        LaunchedEffect(address) { onClose(); opener?.notice(LinkText.CANT_OPEN) }
        return
    }
    val scope = remember { CoroutineScope(SupervisorJob() + Dispatchers.IO) }
    val server = remember(origin) {
        PageServer(origin, read = { request ->
            try {
                runBlocking { scope.async { store.request(Command.ReadLinked(sessionID, request), LinkedData.serializer(), 60_000) }.await() }
            } catch (e: CancellationException) {
                throw IOException("The page is closed.")
            } catch (e: IOException) {
                throw e
            } catch (e: Exception) {
                throw IOException(e.message ?: "Couldn't reach your computer.")
            }
        })
    }
    var web by remember { mutableStateOf<WebView?>(null) }
    var pageTitle by remember { mutableStateOf<String?>(null) }
    var canGoBack by remember { mutableStateOf(false) }
    var progress by remember { mutableIntStateOf(0) }
    DisposableEffect(origin) {
        onDispose {
            server.close()
            scope.cancel()
            web?.let { w ->
                w.stopLoading()
                w.clearHistory()
                w.clearCache(true)
                w.destroy()
            }
            // Nothing a page stores stays: the app's web views only ever show pages like this.
            WebStorage.getInstance().deleteAllData()
            CookieManager.getInstance().removeAllCookies(null)
        }
    }
    val fallbackTitle = title ?: HostPath.name(LinkAddress.filePath(address) ?: address.substringBefore('?')).ifEmpty { LinkText.host(address) }
    Dialog({ if (canGoBack) web?.goBack() else onClose() }, DialogProperties(usePlatformDefaultWidth = false)) {
        Column(Modifier.fillMaxSize().background(c.bg).safeDrawingPadding()) {
            Row(Modifier.fillMaxWidth().padding(horizontal = 8.dp), verticalAlignment = Alignment.CenterVertically) {
                if (canGoBack) TextButton({ web?.goBack() }) { Text("Back", color = c.accent, fontWeight = FontWeight.SemiBold) }
                Text(pageTitle?.takeIf { it.isNotBlank() } ?: fallbackTitle, Modifier.weight(1f).padding(start = 12.dp), color = c.text, fontSize = 17.sp,
                    fontWeight = FontWeight.SemiBold, maxLines = 1, overflow = TextOverflow.Ellipsis)
                TextButton({ web?.reload() }) { Text("Reload", color = c.accent, fontWeight = FontWeight.SemiBold) }
                TextButton(onClose) { Text("Done", color = c.accent, fontWeight = FontWeight.SemiBold) }
            }
            if (progress in 1..99) LinearProgressIndicator(progress = { progress / 100f }, Modifier.fillMaxWidth(), color = c.accent)
            Box(Modifier.fillMaxSize()) {
                AndroidView({ ctx ->
                    WebView(ctx).apply {
                        settings.javaScriptEnabled = true
                        settings.domStorageEnabled = true
                        settings.allowFileAccess = false
                        settings.allowContentAccess = false
                        @Suppress("DEPRECATION") run {
                            settings.allowFileAccessFromFileURLs = false
                            settings.allowUniversalAccessFromFileURLs = false
                        }
                        settings.cacheMode = WebSettings.LOAD_NO_CACHE
                        settings.mixedContentMode = WebSettings.MIXED_CONTENT_NEVER_ALLOW
                        settings.setSupportMultipleWindows(false)
                        settings.javaScriptCanOpenWindowsAutomatically = false
                        settings.setGeolocationEnabled(false)
                        settings.mediaPlaybackRequiresUserGesture = true
                        settings.useWideViewPort = true
                        settings.loadWithOverviewMode = true
                        settings.builtInZoomControls = true
                        settings.displayZoomControls = false
                        CookieManager.getInstance().setAcceptCookie(false)
                        CookieManager.getInstance().setAcceptThirdPartyCookies(this, false)
                        webChromeClient = object : WebChromeClient() {
                            override fun onReceivedTitle(view: WebView, t: String?) { pageTitle = t }
                            override fun onProgressChanged(view: WebView, p: Int) { progress = p }
                        }
                        webViewClient = object : WebViewClient() {
                            override fun shouldInterceptRequest(view: WebView, request: WebResourceRequest): WebResourceResponse? {
                                val served = server.serve(PageRequest(request.method ?: "GET", request.url.toString(), request.requestHeaders.orEmpty(), request.isForMainFrame))
                                    ?: return null
                                return WebResourceResponse(served.mediaType, served.encoding, served.status, served.reason, served.headers, served.body)
                            }

                            override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean {
                                val url = request.url.toString()
                                if (origin.owns(url)) {
                                    val target = origin.addressFor(url) ?: return true
                                    if (!origin.isFile || staysInPage(target)) return false
                                    opener?.openAddress(target)
                                    return true
                                }
                                // Frames of a page may load web content; a tap that leaves the page does not.
                                if (!request.isForMainFrame) return !LinkAddress.isWebSafe(url)
                                when {
                                    LinkAddress.isWebSafe(url) -> opener?.browse(url)
                                    LinkAddress.isLocal(url) || LinkAddress.scheme(url) == "file" -> opener?.openAddress(url)
                                }
                                return true
                            }

                            override fun onPageStarted(view: WebView, url: String?, favicon: Bitmap?) { canGoBack = view.canGoBack() }
                            override fun onPageFinished(view: WebView, url: String?) { canGoBack = view.canGoBack() }
                            override fun doUpdateVisitedHistory(view: WebView, url: String?, isReload: Boolean) { canGoBack = view.canGoBack() }
                        }
                        web = this
                        loadUrl(origin.startUrl)
                    }
                }, Modifier.fillMaxSize())
            }
        }
    }
}
