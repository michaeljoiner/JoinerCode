package com.joinercode.android.ui

import android.content.ContentResolver
import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.ImageDecoder
import android.net.Uri
import android.provider.OpenableColumns
import android.util.Base64
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.foundation.Canvas as ComposeCanvas
import com.joinercode.android.feed.ReadableAttachments
import com.joinercode.android.protocol.AttachmentUpload
import com.joinercode.android.protocol.Command
import com.joinercode.android.store.ClientStore
import com.joinercode.android.store.RequestError
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.ByteArrayOutputStream
import java.util.UUID

/** One thing the owner is attaching to the next message: picked, prepared, uploaded to the Mac. */
class OutgoingAttachment(val id: UUID, val uri: Uri, name: String, val isImage: Boolean) {
    var name by mutableStateOf(name)
    var thumb by mutableStateOf<Bitmap?>(null)
    var status by mutableStateOf<Status>(Status.Uploading)
    /** What goes over the wire, kept so a retry needn't read the file again. Dropped once uploaded. */
    internal var payload: Pair<String, String>? = null

    sealed interface Status {
        data object Uploading : Status
        data class Done(val path: String) : Status
        data class Failed(val why: String, val canRetry: Boolean = true) : Status
    }
}

/**
 * The attachments under the message field. Each uploads as soon as it is picked (`uploadAttachment`), photos
 * shrunk first. The message is sent afterwards with the Mac's paths after the text ([suffix]).
 */
class OutgoingAttachments(private val appContext: Context, private val store: ClientStore, private val scope: CoroutineScope) {
    val items = mutableStateListOf<OutgoingAttachment>()
    /** A line about something that couldn't be added at all (too big, unreadable). */
    var notice by mutableStateOf<String?>(null)

    val uploading get() = items.any { it.status is OutgoingAttachment.Status.Uploading }
    val failed get() = items.any { it.status is OutgoingAttachment.Status.Failed }
    val donePaths get() = items.mapNotNull { (it.status as? OutgoingAttachment.Status.Done)?.path }
    val isEmpty get() = items.isEmpty()

    fun add(uris: List<Uri>, cleanup: java.io.File? = null) {
        notice = null
        for (uri in uris) {
            val (name, mime) = describe(appContext.contentResolver, uri)
            val image = mime?.startsWith("image/") == true && mime != "image/gif" && mime != "image/svg+xml"
            val item = OutgoingAttachment(UUID.randomUUID(), uri, name, image)
            items.add(item)
            scope.launch {
                prepareAndUpload(item)
                // A camera shot is a temporary file of ours: once its upload is ready (or has failed for good) it can go.
                cleanup?.delete()
            }
        }
    }

    fun remove(item: OutgoingAttachment) { items.remove(item) }
    fun clear() { items.clear(); notice = null }

    fun retry(item: OutgoingAttachment) {
        item.status = OutgoingAttachment.Status.Uploading
        scope.launch { if (item.payload == null) prepareAndUpload(item) else upload(item) }
    }

    private suspend fun prepareAndUpload(item: OutgoingAttachment) {
        val prepared = withContext(Dispatchers.IO) { runCatching { prepare(item) } }
        prepared.onFailure { e ->
            if (e is kotlinx.coroutines.CancellationException) throw e
            val why = e.message ?: "Couldn't read this file."
            if (e is TooBig) { items.remove(item); notice = why } else item.status = OutgoingAttachment.Status.Failed(why)
            return
        }
        if (item in items) upload(item)
    }

    private fun prepare(item: OutgoingAttachment) {
        val bytes: ByteArray
        if (item.isImage) {
            val (jpeg, thumb) = shrinkPhoto(appContext.contentResolver, item.uri)
            bytes = jpeg
            item.thumb = thumb
            item.name = jpegName(item.name)
        } else {
            val input = appContext.contentResolver.openInputStream(item.uri) ?: error("Couldn't read this file.")
            bytes = input.use { readLimited(it, AttachmentUpload.MAX_BYTES) } ?: throw TooBig(item.name)
        }
        if (bytes.size > AttachmentUpload.MAX_BYTES) throw TooBig(item.name)
        item.payload = safeName(item.name) to Base64.encodeToString(bytes, Base64.NO_WRAP)
    }

    private suspend fun upload(item: OutgoingAttachment) {
        val (name, base64) = item.payload ?: return
        val result = runCatching { store.request(Command.UploadAttachment(name, base64), 120_000) }
        val reply = result.getOrNull()?.let { runCatching { com.joinercode.android.protocol.JoinerWire.json.decodeFromString(AttachmentUpload.serializer(), it) }.getOrNull() }
        if (item !in items) return
        item.status = when {
            reply != null -> { item.payload = null; OutgoingAttachment.Status.Done(reply.path) }
            else -> OutgoingAttachment.Status.Failed(failureWords(result.exceptionOrNull()))
        }
    }

    internal class TooBig(name: String) : Exception("$name is over 12 MB, which is the most that can be sent.")

    companion object {
        const val UPDATE_MAC = "Update JoinerCode on the computer to send attachments."

        /**
         * The words for a failed upload. A dropped link says so. A Mac too old to know the command never
         * answers it (it can't read the request id), so a timeout means update. A refusal from the Mac
         * (too big, read-only phone) carries its own words.
         */
        fun failureWords(e: Throwable?): String = when {
            e?.message == RequestError.LOST -> "Couldn't reach the computer."
            e?.message == RequestError.TIMEOUT -> UPDATE_MAC
            e is RequestError && !e.message.isNullOrBlank() -> e.message ?: UPDATE_MAC
            else -> UPDATE_MAC
        }

        /**
         * The text to send: the message, then each uploaded path ready for the computer's shell (escaped on a
         * Mac, quoted when needed on Windows), space separated.
         */
        fun compose(text: String, paths: List<String>, hostOS: String? = null): String =
            (listOf(text.trim()).filter { it.isNotEmpty() } + paths.map { com.joinercode.android.protocol.HostPath.forShell(it, hostOS) }).joinToString(" ")

        fun safeName(name: String): String {
            val cleaned = name.map { if (it.isLetterOrDigit() || it == '.' || it == '-' || it == '_') it else '-' }.joinToString("").trim('-', '.')
            return cleaned.take(80).ifEmpty { "file" }
        }

        fun jpegName(name: String): String = safeName(name.substringBeforeLast('.', name)).let { if (it == "file") "photo" else it } + ".jpg"

        /** Reads at most [limit] bytes; null when the stream has more. */
        fun readLimited(input: java.io.InputStream, limit: Int): ByteArray? {
            val out = ByteArrayOutputStream()
            val buf = ByteArray(64 * 1024)
            while (true) {
                val n = input.read(buf)
                if (n < 0) break
                if (out.size() + n > limit) return null
                out.write(buf, 0, n)
            }
            return out.toByteArray()
        }

        fun describe(resolver: ContentResolver, uri: Uri): Pair<String, String?> {
            var name: String? = null
            runCatching {
                resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { c ->
                    if (c.moveToFirst()) name = c.getString(0)
                }
            }
            return (name ?: uri.lastPathSegment?.substringAfterLast('/') ?: "file") to resolver.getType(uri)
        }

        /** A photo as JPEG at most [maxEdge] px on its longest side (EXIF rotation applied), plus a small thumbnail. */
        fun shrinkPhoto(resolver: ContentResolver, uri: Uri, maxEdge: Int = 2048, quality: Int = 80): Pair<ByteArray, Bitmap?> {
            val decoded = ImageDecoder.decodeBitmap(ImageDecoder.createSource(resolver, uri)) { decoder, info, _ ->
                decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
                val longest = maxOf(info.size.width, info.size.height)
                if (longest > maxEdge) {
                    val f = maxEdge.toFloat() / longest
                    decoder.setTargetSize(maxOf(1, (info.size.width * f).toInt()), maxOf(1, (info.size.height * f).toInt()))
                }
            }
            // JPEG has no transparency: a see-through picture goes on white instead of black.
            val flat = if (decoded.hasAlpha()) {
                Bitmap.createBitmap(decoded.width, decoded.height, Bitmap.Config.ARGB_8888).also {
                    Canvas(it).apply { drawColor(android.graphics.Color.WHITE); drawBitmap(decoded, 0f, 0f, null) }
                }.also { decoded.recycle() }
            } else decoded
            val out = ByteArrayOutputStream()
            flat.compress(Bitmap.CompressFormat.JPEG, quality, out)
            val jpeg = out.toByteArray()
            flat.recycle()
            val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            BitmapFactory.decodeByteArray(jpeg, 0, jpeg.size, bounds)
            var sample = 1
            while (maxOf(bounds.outWidth, bounds.outHeight) / (sample * 2) >= 160) sample *= 2
            val thumb = BitmapFactory.decodeByteArray(jpeg, 0, jpeg.size, BitmapFactory.Options().apply { inSampleSize = sample })
            return jpeg to thumb
        }
    }
}

/** A plain document outline, since the bundled icon set has none. */
@Composable
fun FileGlyph(color: Color, size: Dp = 16.dp) {
    ComposeCanvas(Modifier.size(size)) {
        val w = this.size.width
        val h = this.size.height
        val x0 = w * 0.2f; val x1 = w * 0.8f; val fold = w * 0.3f
        val p = Path().apply {
            moveTo(x0, h * 0.08f); lineTo(x1 - fold, h * 0.08f); lineTo(x1, h * 0.08f + fold); lineTo(x1, h * 0.92f); lineTo(x0, h * 0.92f); close()
            moveTo(x1 - fold, h * 0.08f); lineTo(x1 - fold, h * 0.08f + fold); lineTo(x1, h * 0.08f + fold)
        }
        drawPath(p, color, style = Stroke(width = w * 0.09f, join = StrokeJoin.Round))
    }
}

/** The pending attachments above the message field: a thumbnail or file chip each, with a remove button. */
@Composable
fun AttachmentChips(attachments: OutgoingAttachments, modifier: Modifier = Modifier) {
    val c = JC.c
    if (attachments.isEmpty && attachments.notice == null) return
    androidx.compose.foundation.layout.Column(modifier, verticalArrangement = Arrangement.spacedBy(6.dp)) {
        attachments.notice?.let { Text(it, color = c.red, fontSize = 12.sp, modifier = Modifier.padding(horizontal = 4.dp)) }
        Row(Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            for (a in attachments.items) AttachmentChip(a, attachments)
        }
        attachments.items.firstNotNullOfOrNull { it.status as? OutgoingAttachment.Status.Failed }?.let {
            Text(it.why, color = c.red, fontSize = 12.sp, modifier = Modifier.padding(horizontal = 4.dp))
        }
    }
}

@Composable
private fun AttachmentChip(a: OutgoingAttachment, owner: OutgoingAttachments) {
    val c = JC.c
    val status = a.status
    val failed = status is OutgoingAttachment.Status.Failed
    Box {
        val shape = RoundedCornerShape(12.dp)
        val thumb = a.thumb
        if (a.isImage && thumb != null) {
            Box(Modifier.size(64.dp).clip(shape).background(c.surface).clickable(enabled = failed) { owner.retry(a) }, contentAlignment = Alignment.Center) {
                Image(thumb.asImageBitmap(), a.name, Modifier.size(64.dp), contentScale = ContentScale.Crop)
                Overlay(status)
            }
        } else {
            Row(Modifier.clip(shape).background(c.surface).clickable(enabled = failed) { owner.retry(a) }.padding(start = 10.dp, end = 26.dp, top = 10.dp, bottom = 10.dp).widthIn(max = 200.dp),
                verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                if (status is OutgoingAttachment.Status.Uploading) CircularProgressIndicator(Modifier.size(16.dp), strokeWidth = 2.dp, color = c.text2)
                else if (failed) Icon(Icons.Filled.Refresh, "Try again", Modifier.size(16.dp), tint = c.red)
                else FileGlyph(c.accent)
                Text(a.name, color = if (failed) c.red else c.text, fontSize = 13.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
        }
        Box(Modifier.align(Alignment.TopEnd).padding(3.dp).size(20.dp).clip(CircleShape).background(Color.Black.copy(alpha = 0.55f))
            .clickable { owner.remove(a) }, contentAlignment = Alignment.Center) {
            Icon(Icons.Filled.Close, "Remove", Modifier.size(13.dp), tint = Color.White)
        }
    }
}

@Composable
private fun Overlay(status: OutgoingAttachment.Status) {
    when (status) {
        is OutgoingAttachment.Status.Uploading -> Box(Modifier.size(64.dp).background(Color.Black.copy(alpha = 0.4f)), contentAlignment = Alignment.Center) {
            CircularProgressIndicator(Modifier.size(22.dp), strokeWidth = 2.dp, color = Color.White)
        }
        is OutgoingAttachment.Status.Failed -> Box(Modifier.size(64.dp).background(Color.Black.copy(alpha = 0.55f)), contentAlignment = Alignment.Center) {
            Icon(Icons.Filled.Refresh, "Try again", Modifier.size(24.dp), tint = Color.White)
        }
        else -> {}
    }
}
