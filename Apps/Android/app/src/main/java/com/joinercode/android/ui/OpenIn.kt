package com.joinercode.android.ui

import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.util.Base64
import androidx.core.content.FileProvider
import com.joinercode.android.protocol.FilePreview
import java.io.File

/**
 * Hands a previewed file to another app: the bytes go to the app's cache (the `shared` folder, the only one the
 * FileProvider exposes besides the camera's), then ACTION_VIEW with the media type; if no app takes it, a share sheet.
 */
object OpenIn {
    /** A safe file name from the Mac path: its last part, with anything but letters, digits and `._- ` replaced. */
    fun safeName(path: String, fallback: String = "file"): String {
        val last = path.substringAfterLast('/').substringAfterLast('\\')
        val clean = last.map { if (it.isLetterOrDigit() || it in "._- ") it else '_' }.joinToString("").trim().trimStart('.')
        return clean.ifEmpty { fallback }.take(96)
    }

    fun mediaType(f: FilePreview): String = f.mediaType.ifBlank { "application/octet-stream" }

    fun bytes(f: FilePreview): ByteArray? = when {
        f.data != null -> runCatching { Base64.decode(f.data, Base64.DEFAULT) }.getOrNull()
        f.text != null -> f.text.toByteArray(Charsets.UTF_8)
        else -> null
    }

    /** True when an app (or the share sheet) was started. */
    fun open(context: Context, f: FilePreview): Boolean {
        val bytes = bytes(f) ?: return false
        val type = mediaType(f)
        return runCatching {
            val dir = File(context.cacheDir, "shared").apply { mkdirs() }
            // Only the file being opened stays; earlier ones go.
            dir.listFiles()?.forEach { it.delete() }
            val file = File(dir, safeName(f.path))
            file.writeBytes(bytes)
            val uri = FileProvider.getUriForFile(context, context.packageName + ".fileprovider", file)
            val view = Intent(Intent.ACTION_VIEW).setDataAndType(uri, type)
                .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
            try {
                context.startActivity(view)
            } catch (_: ActivityNotFoundException) {
                val send = Intent(Intent.ACTION_SEND).setType(type).putExtra(Intent.EXTRA_STREAM, uri)
                    .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                context.startActivity(Intent.createChooser(send, "Open in").addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
            }
            true
        }.getOrDefault(false)
    }
}
