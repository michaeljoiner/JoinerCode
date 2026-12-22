package com.joinercode.android.app

import android.annotation.SuppressLint
import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.pdf.PdfRenderer
import android.os.ParcelFileDescriptor
import android.util.LruCache
import android.view.View
import android.webkit.RenderProcessGoneDetail
import android.webkit.WebResourceRequest
import android.webkit.WebView
import android.webkit.WebViewClient
import com.joinercode.android.protocol.Command
import com.joinercode.android.protocol.FilePreview
import com.joinercode.android.protocol.JoinerWire
import com.joinercode.android.protocol.SavedPage
import com.joinercode.android.ui.Images
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import java.io.File

/**
 * Small pictures of Showcase pages for the gallery, drawn on this phone from the page itself. Kept in memory and
 * in the cache folder, named for the page's version, so each is drawn once. Drawn one at a time: a web view is
 * heavy, and the gallery only asks for the tiles on screen.
 */
class PageThumbnails(private val context: Context) {
    private val memory = object : LruCache<String, Bitmap>(24 * 1024) {
        override fun sizeOf(key: String, value: Bitmap) = value.byteCount / 1024
    }
    private val turn = Mutex()
    private val dir = File(context.cacheDir, "page-thumbnails")
    /** Pages that gave no picture this launch, so scrolling back doesn't try again. */
    private val failed = mutableSetOf<String>()

    fun held(computerID: String, page: SavedPage): Bitmap? = memory.get(key(computerID, page))

    /** The picture, or null when the page can't be had or drawn. Call on the main thread. */
    suspend fun thumbnail(model: AppModel, link: MacLink, page: SavedPage): Bitmap? {
        val key = key(link.id, page)
        memory.get(key)?.let { return it }
        withContext(Dispatchers.IO) { BitmapFactory.decodeFile(File(dir, key).path) }?.let { memory.put(key, it); return it }
        if (key in failed) return null
        val file = try { content(model, link, page) } catch (e: CancellationException) { throw e } catch (_: Exception) { null } ?: return null
        val bitmap = turn.withLock {
            try { draw(file) } catch (e: CancellationException) { throw e } catch (_: Exception) { null }
        }
        if (bitmap == null) { failed += key; return null }
        memory.put(key, bitmap)
        if (!model.demo) withContext(Dispatchers.IO) {
            runCatching { dir.mkdirs(); File(dir, key).outputStream().use { bitmap.compress(Bitmap.CompressFormat.JPEG, 80, it) } }
        }
        return bitmap
    }

    /** From this phone's copy, else from the computer. A fetched one is kept, so it also opens at once and offline. */
    private suspend fun content(model: AppModel, link: MacLink, page: SavedPage): FilePreview? {
        val cache = model.pageCache(link.id)
        val json = withContext(Dispatchers.IO) { cache.content(page) } ?: run {
            if (!link.transport.connected.value || page.size > MAX_FETCH_BYTES) return null
            val fresh = link.store.request(Command.ReadPage(page.id), 60_000) ?: return null
            if (!model.demo) withContext(Dispatchers.IO) { cache.save(fresh, page) }
            fresh
        }
        return withContext(Dispatchers.Default) { JoinerWire.json.decodeFromString(FilePreview.serializer(), json) }
    }

    private suspend fun draw(file: FilePreview): Bitmap? = when {
        file.kind == "html" && file.text != null -> drawPage(file.text)
        file.kind == "image" && file.data != null -> withContext(Dispatchers.Default) { Images.decode(file.data, 700) }
        file.kind == "pdf" && file.data != null -> withContext(Dispatchers.IO) { drawPdf(file.data) }
        else -> null
    }

    /** The top of the page in a web view that is never on screen, with the page viewer's limits. */
    @SuppressLint("SetJavaScriptEnabled")
    private suspend fun drawPage(html: String): Bitmap? = withContext(Dispatchers.Main) {
        val density = context.resources.displayMetrics.density
        val w = (WIDTH_DP * density).toInt()
        val h = (HEIGHT_DP * density).toInt()
        val done = CompletableDeferred<Boolean>()
        val web = WebView(context)
        try {
            web.settings.javaScriptEnabled = true
            web.settings.allowFileAccess = false
            web.settings.allowContentAccess = false
            web.settings.setSupportMultipleWindows(false)
            // Drawn into a bitmap without a window, which only the software path does.
            web.setLayerType(View.LAYER_TYPE_SOFTWARE, null)
            web.isVerticalScrollBarEnabled = false
            web.webViewClient = object : WebViewClient() {
                override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest) = true
                override fun onPageFinished(view: WebView, url: String?) { done.complete(true) }
                override fun onRenderProcessGone(view: WebView, detail: RenderProcessGoneDetail): Boolean { done.complete(false); return true }
            }
            web.measure(View.MeasureSpec.makeMeasureSpec(w, View.MeasureSpec.EXACTLY), View.MeasureSpec.makeMeasureSpec(h, View.MeasureSpec.EXACTLY))
            web.layout(0, 0, w, h)
            web.loadDataWithBaseURL(null, html, "text/html", "utf-8", null)
            // A page that never finishes loading is drawn as it is.
            if (withTimeoutOrNull(6_000) { done.await() } == false) return@withContext null
            delay(300)   // Charts and fonts settle just after the load.
            val scale = PIXELS_WIDE.toFloat() / w
            val bitmap = Bitmap.createBitmap(PIXELS_WIDE, (h * scale).toInt(), Bitmap.Config.RGB_565)
            Canvas(bitmap).apply { drawColor(Color.WHITE); scale(scale, scale); web.draw(this) }
            bitmap.takeUnless(::isBlank)
        } finally {
            web.stopLoading()
            web.destroy()
        }
    }

    private fun drawPdf(base64: String): Bitmap? {
        val file = File.createTempFile("thumb", ".pdf", context.cacheDir)
        return try {
            file.writeBytes(java.util.Base64.getDecoder().decode(base64))
            PdfRenderer(ParcelFileDescriptor.open(file, ParcelFileDescriptor.MODE_READ_ONLY)).use { pdf ->
                if (pdf.pageCount == 0) null else pdf.openPage(0).use { p ->
                    Bitmap.createBitmap(PIXELS_WIDE, (PIXELS_WIDE.toFloat() * p.height / p.width).toInt().coerceIn(1, PIXELS_WIDE * 3), Bitmap.Config.ARGB_8888).also {
                        it.eraseColor(Color.WHITE)
                        p.render(it, null, null, PdfRenderer.Page.RENDER_MODE_FOR_DISPLAY)
                    }
                }
            }
        } finally { file.delete() }
    }

    /** One color all over: the web view gave nothing, and the type's icon says more. */
    private fun isBlank(b: Bitmap): Boolean {
        val first = b.getPixel(0, 0)
        for (y in 0 until b.height step 6) for (x in 0 until b.width step 6) if (b.getPixel(x, y) != first) return false
        return true
    }

    companion object {
        /** Bigger pages get their type's icon unless they were opened here before. */
        const val MAX_FETCH_BYTES = 4L shl 20
        private const val WIDTH_DP = 390
        private const val HEIGHT_DP = 488
        private const val PIXELS_WIDE = 540

        fun key(computerID: String, page: SavedPage) =
            computerID.filter { it.isLetterOrDigit() || it == '-' } + "-" + PageCache.fileName(page).removeSuffix(".json") + ".jpg"
    }
}
