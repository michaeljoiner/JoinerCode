package com.joinercode.android.ui

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.pdf.PdfRenderer
import android.os.ParcelFileDescriptor
import android.util.Base64
import com.joinercode.android.protocol.DaemonFeature
import com.joinercode.android.protocol.LinkAddress
import android.util.LruCache
import android.webkit.WebResourceRequest
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.animation.core.animate
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.calculatePan
import androidx.compose.foundation.gestures.calculateZoom
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.pager.HorizontalPager
import androidx.compose.foundation.pager.rememberPagerState
import androidx.compose.ui.input.pointer.positionChanged
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.unit.IntSize
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.ui.text.style.TextAlign
import kotlinx.coroutines.launch
import kotlin.math.abs
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import com.joinercode.android.protocol.Command
import com.joinercode.android.protocol.FilePreview
import com.joinercode.android.protocol.ReadableImage
import com.joinercode.android.protocol.ReadableImageData
import com.joinercode.android.store.ClientStore
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.io.File

/** Transcript images, fetched on demand with `readableImage`, decoded downsampled and kept in a small memory cache. */
object Images {
    private val cache = object : LruCache<String, Bitmap>(24 * 1024 * 1024) {
        override fun sizeOf(key: String, value: Bitmap) = value.allocationByteCount
    }
    private val failed = HashSet<String>()

    fun key(sessionID: String, subagentID: String?, imageID: String) = "$sessionID/${subagentID ?: ""}/$imageID"
    fun cached(key: String): Bitmap? = cache.get(key)

    suspend fun load(store: ClientStore, sessionID: String, subagentID: String?, image: ReadableImage, maxPixels: Int = 1600): Bitmap? {
        val k = key(sessionID, subagentID, image.id)
        cache.get(k)?.let { return it }
        if (k in failed) return null
        val data = runCatching {
            store.request(Command.ReadableImageCmd(sessionID, subagentID, image.id), ReadableImageData.serializer(), 30_000)
        }.getOrNull()
        val bmp = data?.let { withContext(Dispatchers.Default) { decode(it.data, maxPixels) } }
        if (bmp == null) failed.add(k) else cache.put(k, bmp)
        return bmp
    }

    fun decode(base64: String, maxPixels: Int): Bitmap? = runCatching {
        val bytes = Base64.decode(base64, Base64.DEFAULT)
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeByteArray(bytes, 0, bytes.size, bounds)
        var sample = 1
        while (maxOf(bounds.outWidth, bounds.outHeight) / sample > maxPixels) sample *= 2
        BitmapFactory.decodeByteArray(bytes, 0, bytes.size, BitmapFactory.Options().apply { inSampleSize = sample })
    }.getOrNull()
}

/** The pictures a turn carries, side by side; tap one to see it full screen, with every picture of the thread to swipe through. */
@Composable
fun ImageStrip(store: ClientStore, sessionID: String, subagentID: String?, images: List<ReadableImage>, gallery: List<ReadableImage> = images) {
    var open by remember { mutableStateOf<ReadableImage?>(null) }
    Row(Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        for (img in images) {
            val k = Images.key(sessionID, subagentID, img.id)
            var bmp by remember(k) { mutableStateOf(Images.cached(k)) }
            var done by remember(k) { mutableStateOf(bmp != null) }
            LaunchedEffect(k) { if (bmp == null) { bmp = Images.load(store, sessionID, subagentID, img); done = true } }
            val ratio = if ((img.width ?: 0) > 0 && (img.height ?: 0) > 0) img.width!!.toFloat() / img.height!! else 1.3f
            Box(Modifier.height(180.dp).aspectRatio(ratio.coerceIn(0.4f, 2.5f)).clip(RoundedCornerShape(12.dp)).background(JC.c.surface)
                .clickable(enabled = bmp != null) { open = img }, contentAlignment = Alignment.Center) {
                val b = bmp
                when {
                    b != null -> Image(b.asImageBitmap(), null, Modifier.fillMaxSize(), contentScale = ContentScale.Crop)
                    !done -> CircularProgressIndicator(Modifier.size(20.dp), strokeWidth = 2.dp, color = JC.c.text2)
                    else -> Text("Image unavailable", color = JC.c.text2, fontSize = 12.sp)
                }
            }
        }
    }
    open?.let { tapped ->
        val all = if (gallery.any { it.id == tapped.id }) gallery else images
        ImageViewer(store, sessionID, subagentID, all, all.indexOfFirst { it.id == tapped.id }.coerceAtLeast(0)) { open = null }
    }
}

private const val MAX_ZOOM = 6f
private const val DOUBLE_TAP_ZOOM = 2.5f

/**
 * Full screen over every picture of the thread: swipe sideways between them, pinch or double tap to zoom
 * (paging waits while zoomed), swipe down or tap beside the picture to close. Only the shown picture and its
 * neighbours are composed, so only those are held at full size.
 */
@Composable
fun ImageViewer(store: ClientStore, sessionID: String, subagentID: String?, images: List<ReadableImage>, start: Int, onClose: () -> Unit) {
    Dialog(onClose, DialogProperties(usePlatformDefaultWidth = false)) {
        val pager = rememberPagerState(initialPage = start.coerceIn(0, (images.size - 1).coerceAtLeast(0))) { images.size }
        var zoomed by remember { mutableStateOf(false) }
        var dragY by remember { mutableFloatStateOf(0f) }
        var height by remember { mutableFloatStateOf(1f) }
        val scope = rememberCoroutineScope()
        LaunchedEffect(pager.currentPage) { zoomed = false }
        Box(Modifier.fillMaxSize().onSizeChanged { height = it.height.toFloat().coerceAtLeast(1f) }
            .background(QI.Dark.bg.copy(alpha = (1f - abs(dragY) / height * 1.5f).coerceIn(0.2f, 1f)))) {
            HorizontalPager(pager, Modifier.fillMaxSize().graphicsLayer { translationY = dragY },
                userScrollEnabled = !zoomed, beyondViewportPageCount = 1, key = { images[it].id }) { page ->
                ViewerPage(store, sessionID, subagentID, images[page], onClose,
                    onZoom = { z -> if (page == pager.currentPage) zoomed = z },
                    onDismissDrag = { dragY += it },
                    onDismissEnd = {
                        if (abs(dragY) > height * 0.15f) onClose()
                        else scope.launch { animate(dragY, 0f) { v, _ -> dragY = v } }
                    })
            }
            if (images.size > 1) {
                Text("${pager.currentPage + 1} of ${images.size}", Modifier.align(Alignment.TopCenter).safeDrawingPadding().padding(top = 8.dp)
                    .clip(RoundedCornerShape(50)).background(QI.Dark.bg.copy(alpha = 0.5f)).padding(horizontal = 12.dp, vertical = 5.dp),
                    color = QI.Dark.text, fontSize = 13.sp, fontWeight = FontWeight.SemiBold)
            }
        }
    }
}

@Composable
private fun ViewerPage(store: ClientStore, sessionID: String, subagentID: String?, image: ReadableImage, onClose: () -> Unit,
                       onZoom: (Boolean) -> Unit, onDismissDrag: (Float) -> Unit, onDismissEnd: () -> Unit) {
    val k = Images.key(sessionID, subagentID, image.id)
    var bmp by remember(k) { mutableStateOf(Images.cached(k)) }
    var failed by remember(k) { mutableStateOf(false) }
    LaunchedEffect(k) { if (bmp == null) { bmp = Images.load(store, sessionID, subagentID, image); failed = bmp == null } }
    var scale by remember { mutableFloatStateOf(1f) }
    var offset by remember { mutableStateOf(Offset.Zero) }
    var box by remember { mutableStateOf(IntSize.Zero) }
    val b = bmp
    // The picture as laid out at scale 1 (ContentScale.Fit), for keeping pans in bounds and telling a tap on it from one beside it.
    val fit = if (b == null || box.width == 0) Size.Zero else {
        val f = minOf(box.width.toFloat() / b.width, box.height.toFloat() / b.height)
        Size(b.width * f, b.height * f)
    }
    fun clamp(o: Offset, s: Float): Offset {
        val mx = maxOf(0f, (fit.width * s - box.width) / 2f)
        val my = maxOf(0f, (fit.height * s - box.height) / 2f)
        return Offset(o.x.coerceIn(-mx, mx), o.y.coerceIn(-my, my))
    }
    fun setZoom(s: Float, o: Offset) {
        scale = s; offset = if (s <= 1f) Offset.Zero else clamp(o, s); onZoom(s > 1f)
    }
    Box(Modifier.fillMaxSize().onSizeChanged { box = it }
        .pointerInput(fit) {
            detectTapGestures(
                onTap = { p ->
                    val c = Offset(box.width / 2f, box.height / 2f) + offset
                    val hw = fit.width * scale / 2f
                    val hh = fit.height * scale / 2f
                    val onPicture = b != null && abs(p.x - c.x) <= hw && abs(p.y - c.y) <= hh
                    if (!onPicture) onClose()
                },
                onDoubleTap = { p ->
                    if (b == null) return@detectTapGestures
                    if (scale > 1f) setZoom(1f, Offset.Zero)
                    else setZoom(DOUBLE_TAP_ZOOM, (p - Offset(box.width / 2f, box.height / 2f)) * (1f - DOUBLE_TAP_ZOOM))
                },
            )
        }
        .pointerInput(fit) {
            awaitEachGesture {
                awaitFirstDown(requireUnconsumed = false)
                var total = Offset.Zero
                // Undecided until the finger moves past the touch slop; then vertical (dismiss) or left to the pager.
                var vertical: Boolean? = null
                do {
                    val event = awaitPointerEvent()
                    if (event.changes.any { it.isConsumed }) break
                    val multi = event.changes.count { it.pressed } >= 2
                    if (multi || scale > 1f) {
                        val zoom = event.calculateZoom()
                        val pan = event.calculatePan()
                        val s = (scale * zoom).coerceIn(1f, MAX_ZOOM)
                        setZoom(s, offset + pan)
                        event.changes.forEach { if (it.positionChanged()) it.consume() }
                    } else if (scale <= 1f) {
                        total += event.calculatePan()
                        if (vertical == null && total.getDistance() > viewConfiguration.touchSlop) vertical = abs(total.y) > abs(total.x)
                        if (vertical == true) {
                            onDismissDrag(event.calculatePan().y)
                            event.changes.forEach { if (it.positionChanged()) it.consume() }
                        }
                    }
                } while (event.changes.any { it.pressed })
                if (vertical == true) onDismissEnd()
            }
        }, contentAlignment = Alignment.Center) {
        when {
            b != null -> Image(b.asImageBitmap(), "Image", Modifier.fillMaxSize().graphicsLayer {
                scaleX = scale; scaleY = scale; translationX = offset.x; translationY = offset.y
            }, contentScale = ContentScale.Fit)
            failed -> Text("Image unavailable", color = QI.Dark.text.copy(alpha = 0.7f), fontSize = 14.sp)
            else -> CircularProgressIndicator(Modifier.size(28.dp), strokeWidth = 2.dp, color = QI.Dark.text)
        }
    }
}

/** Files a reply mentions; each opens in a preview fetched from the Mac with `readFile`. */
@Composable
fun FileChips(store: ClientStore, sessionID: String, paths: List<String>) {
    var open by remember { mutableStateOf<String?>(null) }
    Row(Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        for (p in paths) {
            Row(Modifier.clip(RoundedCornerShape(50)).background(JC.c.surface).clickable { open = p }.padding(horizontal = 12.dp, vertical = 7.dp),
                verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                FileGlyph(JC.c.accent, 14.dp)
                Text(com.joinercode.android.protocol.HostPath.name(p), color = JC.c.accent, fontSize = 13.sp, fontWeight = FontWeight.Medium, maxLines = 1, overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.widthIn(max = 220.dp))
            }
        }
    }
    open?.let { FilePreviewDialog(store, sessionID, it) { open = null } }
}

@Composable
fun FilePreviewDialog(store: ClientStore, sessionID: String, path: String, onClose: () -> Unit) {
    // A session's HTML file loads on demand as a page, with its pictures, when the computer can serve them.
    if (path.startsWith("/") && LinkAddress.extension(path) in LinkOpener.HTML && store.state.value.supports(DaemonFeature.LINKS)) {
        LinkedPageDialog(store, sessionID, LinkAddress.fileUrl(path), null, LocalLinkOpener.current, onClose)
    } else {
        SessionFilePreview(store, sessionID, path, onClose)
    }
}

@Composable
private fun SessionFilePreview(store: ClientStore, sessionID: String, path: String, onClose: () -> Unit) =
    FilePreviewDialog(com.joinercode.android.protocol.HostPath.name(path), path,
        load = { store.request(Command.ReadFile(sessionID, path), FilePreview.serializer(), 30_000) }, onClose)

/**
 * Shows whatever [load] returns the way its kind reads best. It loads again when [key] changes, keeping what is
 * on screen until the new one is there. [actions] sit in the title row, [banner] under it. [onLink] gets the
 * address of a tapped link in an HTML page; without it links do nothing.
 */
@Composable
fun FilePreviewDialog(title: String, key: String, load: suspend () -> FilePreview, onClose: () -> Unit,
                      actions: @Composable RowScope.() -> Unit = {}, banner: @Composable () -> Unit = {},
                      onLink: ((String) -> Unit)? = null) {
    val c = JC.c
    val context = LocalContext.current
    var file by remember { mutableStateOf<FilePreview?>(null) }
    var error by remember { mutableStateOf<String?>(null) }
    var loading by remember { mutableStateOf(true) }
    var openFailed by remember { mutableStateOf(false) }
    val linkHandler by rememberUpdatedState(onLink)
    LaunchedEffect(key) {
        loading = true
        runCatching { load() }
            .onSuccess { file = it; error = null }
            .onFailure { if (it is kotlinx.coroutines.CancellationException) throw it; error = it.message ?: "Couldn't open the file." }
        loading = false
    }
    Dialog(onClose, DialogProperties(usePlatformDefaultWidth = false)) {
        Column(Modifier.fillMaxSize().background(c.bg).safeDrawingPadding()) {
            Row(Modifier.fillMaxWidth().padding(horizontal = 8.dp), verticalAlignment = Alignment.CenterVertically) {
                Text(title, Modifier.weight(1f).padding(start = 12.dp), color = c.text, fontSize = 17.sp,
                    fontWeight = FontWeight.SemiBold, maxLines = 1, overflow = TextOverflow.Ellipsis)
                actions()
                val opened = file
                if (opened != null && (opened.data != null || opened.text != null)) {
                    TextButton({
                        if (!OpenIn.open(context, opened)) openFailed = true
                    }) { Text("Open in…", color = c.accent, fontWeight = FontWeight.SemiBold) }
                }
                TextButton(onClose) { Text("Done", color = c.accent, fontWeight = FontWeight.SemiBold) }
            }
            banner()
            val f = file
            if (loading && f != null) LinearProgressIndicator(Modifier.fillMaxWidth(), color = c.accent, trackColor = c.line)
            when {
                f == null && error != null -> Text(error!!, Modifier.padding(24.dp), color = c.text2)
                f == null -> Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) { CircularProgressIndicator(color = c.accent) }
                f.kind == "image" && f.data != null -> {
                    val bmp = remember(f) { Images.decode(f.data, 2400) }
                    if (bmp != null) Image(bmp.asImageBitmap(), f.path, Modifier.fillMaxSize(), contentScale = ContentScale.Fit)
                    else Text("Couldn't show this picture.", Modifier.padding(24.dp), color = c.text2)
                }
                f.kind == "pdf" && f.data != null -> PdfPages(f.data, context.cacheDir)
                f.kind == "html" && f.text != null -> AndroidView({ ctx ->
                    WebView(ctx).apply {
                        // A page an agent wrote. Scripts run and may load from the web (reports often pull a chart
                        // library from a CDN), as on iOS, but the page can't reach the phone's files and nothing may
                        // navigate away from it: a tapped link goes to [onLink], which opens it outside the page.
                        settings.javaScriptEnabled = true
                        settings.allowFileAccess = false
                        settings.allowContentAccess = false
                        settings.blockNetworkLoads = false
                        settings.setSupportMultipleWindows(false)
                        webViewClient = object : WebViewClient() {
                            override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean {
                                val url = request.url.toString()
                                // A jump inside the page itself.
                                if (url.startsWith("about:blank#")) return false
                                // Only a touch goes anywhere; a script in the page can't.
                                if (request.isForMainFrame && request.hasGesture()) linkHandler?.invoke(url)
                                return true
                            }
                        }
                    }
                }, Modifier.fillMaxSize(), update = { web ->
                    if (web.tag !== f) {
                        web.tag = f
                        web.loadDataWithBaseURL(null, f.text, f.mediaType.ifEmpty { "text/html" }, "utf-8", null)
                    }
                })
                f.kind == FilePreview.KIND_FILE -> Column(Modifier.fillMaxSize().padding(32.dp), horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.Center) {
                    FileGlyph(c.accent, 40.dp)
                    Text(com.joinercode.android.protocol.HostPath.name(f.path), Modifier.padding(top = 12.dp), color = c.text, fontSize = 16.sp,
                        fontWeight = FontWeight.SemiBold, textAlign = TextAlign.Center)
                    Text("This kind of file opens in another app.", Modifier.padding(top = 4.dp, bottom = 12.dp), color = c.text2, fontSize = 14.sp, textAlign = TextAlign.Center)
                    TextButton({ if (!OpenIn.open(context, f)) openFailed = true }) { Text("Open in…", color = c.accent, fontWeight = FontWeight.SemiBold) }
                }
                f.kind == "markdown" && f.text != null -> MarkdownText(f.text, Modifier.verticalScroll(rememberScrollState()).padding(20.dp))
                else -> Text(f.text ?: "", Modifier.verticalScroll(rememberScrollState()).horizontalScroll(rememberScrollState()).padding(16.dp),
                    color = c.text, fontFamily = FontFamily.Monospace, fontSize = 13.sp)
            }
            if (f != null && error != null) Text(error!!, Modifier.padding(12.dp), color = c.text2, fontSize = 13.sp)
            if (f?.truncated == true) Text("Only the start of the file came over.", Modifier.padding(12.dp), color = c.text2, fontSize = 13.sp)
            if (openFailed) Text("Couldn't open this file.", Modifier.padding(12.dp), color = c.red, fontSize = 13.sp)
        }
    }
}

/** The first pages of a PDF, rendered with the platform's PdfRenderer from a cache file removed afterwards. */
@Composable
private fun PdfPages(base64: String, cacheDir: File) {
    var pages by remember { mutableStateOf<List<Bitmap>?>(null) }
    LaunchedEffect(base64) {
        pages = withContext(Dispatchers.IO) {
            runCatching {
                val tmp = File.createTempFile("preview", ".pdf", cacheDir)
                try {
                    tmp.writeBytes(Base64.decode(base64, Base64.DEFAULT))
                    ParcelFileDescriptor.open(tmp, ParcelFileDescriptor.MODE_READ_ONLY).use { fd ->
                        PdfRenderer(fd).use { r ->
                            (0 until minOf(r.pageCount, 12)).map { i ->
                                r.openPage(i).use { page ->
                                    val w = 1200
                                    val bmp = Bitmap.createBitmap(w, w * page.height / page.width, Bitmap.Config.ARGB_8888)
                                    bmp.eraseColor(android.graphics.Color.WHITE)
                                    page.render(bmp, null, null, PdfRenderer.Page.RENDER_MODE_FOR_DISPLAY)
                                    bmp
                                }
                            }
                        }
                    }
                } finally { tmp.delete() }
            }.getOrNull() ?: emptyList()
        }
    }
    val p = pages
    if (p == null) Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) { CircularProgressIndicator() }
    else Column(Modifier.verticalScroll(rememberScrollState()).padding(12.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
        if (p.isEmpty()) Text("Couldn't show this PDF.", color = JC.c.text2)
        p.forEach { Image(it.asImageBitmap(), null, Modifier.fillMaxWidth().widthIn(max = 900.dp).heightIn(min = 100.dp), contentScale = ContentScale.FillWidth) }
    }
}
