package io.github.minecraftzb.tuomeng

import android.content.ClipboardManager
import android.content.ContentResolver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.CancellationSignal
import android.os.Process
import android.provider.OpenableColumns
import android.webkit.MimeTypeMap
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMethodCodec
import java.io.ByteArrayOutputStream
import java.io.InputStream
import java.util.concurrent.atomic.AtomicReference

/** One explicit paste request. Never observe, coerce or persist clipboard content. */
internal class TuoMengChatClipboard(context: Context, messenger: BinaryMessenger) {
    private val app = context.applicationContext
    private val resolver = app.contentResolver
    private val clipboard = app.getSystemService(ClipboardManager::class.java)
    private val cancel = CancellationSignal()
    private val reading = AtomicReference<InputStream?>()
    private val channel = MethodChannel(
        messenger, "tuomeng/chat_clipboard", StandardMethodCodec.INSTANCE,
        messenger.makeBackgroundTaskQueue(),
    )

    init {
        // The engine's serial background queue handles both provider I/O and
        // binary encoding. No Activity reference or private executor survives detach.
        channel.setMethodCallHandler { call, result ->
            if (call.method != "read") {
                result.notImplemented()
                return@setMethodCallHandler
            }
            val files = try {
                cancel.throwIfCanceled()
                read(call.arguments)
            } catch (error: ClipboardFailure) {
                result.error(error.code, null, null)
                return@setMethodCallHandler
            } catch (_: Exception) {
                // Provider errors can contain paths and grants. Never forward them.
                result.error("unavailable", null, null)
                return@setMethodCallHandler
            }
            if (cancel.isCanceled) result.error("unavailable", null, null)
            else result.success(files)
        }
    }

    private fun read(arguments: Any?): List<Map<String, Any>>? {
        val items = mutableListOf<Uri>()
        if (arguments == null) {
            val clip = clipboard?.primaryClip ?: return null
            for (index in 0 until clip.itemCount) {
                val uri = clip.getItemAt(index).uri ?: continue
                // Never turn text, links, intents, or file paths into attachments.
                if (uri.scheme != ContentResolver.SCHEME_CONTENT) continue
                if (items.size >= ClipboardBatch.MAX_COUNT) throw ClipboardFailure("too_many")
                items.add(uri)
            }
        } else {
            // An IME may supply just a content URI. If its transient grant
            // has expired, never substitute the user's unrelated clipboard.
            val raw = (arguments as? Map<*, *>)?.get("uri") as? String
                ?: throw ClipboardFailure("unsupported")
            val uri = Uri.parse(raw)
            if (uri.scheme != ContentResolver.SCHEME_CONTENT) throw ClipboardFailure("unsupported")
            items.add(uri)
        }
        for (uri in items) {
            if (uri.authority.isNullOrBlank() ||
                app.checkUriPermission(uri, Process.myPid(), Process.myUid(),
                    Intent.FLAG_GRANT_READ_URI_PERMISSION) != PackageManager.PERMISSION_GRANTED
            ) throw ClipboardFailure("unavailable")
        }
        if (items.isEmpty()) return null
        val batch = ClipboardBatch()
        return items.mapIndexed { index, uri ->
            cancel.throwIfCanceled()
            val (name, declared) = metadata(uri)
            val safeName = clipboardName(name, index + 1) {
                val mimeType = runCatching { resolver.getType(uri) }.getOrNull()
                MimeTypeMap.getSingleton().getExtensionFromMimeType(mimeType)
            }
            batch.checkSize(declared)
            val fd = resolver.openAssetFileDescriptor(uri, "r", cancel)
                ?: throw ClipboardFailure("unavailable")
            val bytes = fd.use {
                batch.checkSize(fd.length)
                fd.createInputStream().use { input ->
                    reading.set(input)
                    try {
                        batch.read(input) { cancel.throwIfCanceled() }
                    } finally {
                        reading.compareAndSet(input, null)
                    }
                }
            }
            mapOf("name" to safeName, "bytes" to bytes)
        }
    }

    private fun metadata(uri: Uri): Pair<String?, Long?> {
        val fields = arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE)
        try {
            resolver.query(uri, fields, null, null, null, cancel)?.use { row ->
                if (row.moveToFirst()) {
                    val name = row.getColumnIndex(fields[0])
                    val size = row.getColumnIndex(fields[1])
                    return (if (name >= 0) row.getString(name) else null) to
                        (if (size >= 0 && !row.isNull(size)) row.getLong(size) else null)
                }
            }
        } catch (_: IllegalArgumentException) {
            // Some providers support opening a stream but no metadata columns.
        } catch (_: UnsupportedOperationException) {
            // Stream limits remain enforced even without a size hint.
        }
        return null to null
    }

    fun close() {
        channel.setMethodCallHandler(null)
        cancel.cancel()
        runCatching { reading.getAndSet(null)?.close() }
    }
}

internal class ClipboardFailure(val code: String) : Exception()

internal class ClipboardBatch {
    companion object {
        const val MAX_COUNT = 5
        private const val MAX_FILE = 10 * 1024 * 1024
        private const val MAX_TOTAL = 20 * 1024 * 1024
    }

    private var used = 0
    private val buffer = ByteArray(64 * 1024)

    fun checkSize(size: Long?) {
        if (size != null && size > minOf(MAX_FILE, MAX_TOTAL - used)) {
            throw ClipboardFailure("too_large")
        }
    }

    fun read(input: InputStream, checkCancelled: () -> Unit): ByteArray {
        val limit = minOf(MAX_FILE, MAX_TOTAL - used)
        val output = ByteArrayOutputStream()
        while (true) {
            checkCancelled()
            val count = input.read(buffer, 0, minOf(buffer.size, limit - output.size() + 1))
            if (count < 0) break
            if (count == 0) throw ClipboardFailure("unavailable")
            if (output.size() + count > limit) throw ClipboardFailure("too_large")
            output.write(buffer, 0, count)
        }
        if (output.size() == 0) throw ClipboardFailure("unsupported")
        used += output.size()
        return output.toByteArray()
    }
}

private val unsafeCharacters = Regex("[<>:\"/\\\\|?*\\x00-\\x1f\\x7f\\u202a-\\u202e\\u2066-\\u2069]")
private val reserved = Regex("^(con|prn|aux|nul|com[1-9]|lpt[1-9])(?:\\.|$)", RegexOption.IGNORE_CASE)

internal fun clipboardName(raw: String?, index: Int, inferExtension: () -> String?): String {
    val name = raw.orEmpty().substringAfterLast('/').substringAfterLast('\\')
        .replace(unsafeCharacters, "_").trim().trimEnd(' ', '.')
    if (name.isNotEmpty() && name.toByteArray().size <= 240 && !reserved.containsMatchIn(name)) {
        return name
    }
    val extension = inferExtension()?.takeIf { it.matches(Regex("[a-zA-Z0-9]{1,12}")) } ?: "bin"
    return "粘贴文件-$index.$extension"
}
