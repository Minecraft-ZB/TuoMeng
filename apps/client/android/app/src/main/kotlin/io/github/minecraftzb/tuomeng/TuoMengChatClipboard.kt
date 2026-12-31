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
import java.io.File
import java.io.RandomAccessFile
import java.util.concurrent.ConcurrentHashMap
import java.io.InputStream
import java.util.concurrent.atomic.AtomicReference

/** One explicit paste request. Never observe, coerce or persist clipboard content. */
internal class TuoMengChatClipboard(context: Context, messenger: BinaryMessenger) {
    private val app = context.applicationContext
    private val resolver = app.contentResolver
    private val clipboard = app.getSystemService(ClipboardManager::class.java)
    private val cancel = CancellationSignal()
    private val drafts = ConcurrentHashMap<String, File>()
    private val folder = File(app.cacheDir, "chat-drafts")
    private val reading = AtomicReference<InputStream?>()
    private val channel = MethodChannel(
        messenger, "tuomeng/chat_clipboard", StandardMethodCodec.INSTANCE,
        messenger.makeBackgroundTaskQueue(),
    )

    init {
        // The engine's serial background queue handles both provider I/O and
        // binary encoding. No Activity reference or private executor survives detach.
        channel.setMethodCallHandler { call, result ->
            val files = try {
                cancel.throwIfCanceled()
                when (call.method) {
                    "read" -> read(call.arguments)
                    "readPart" -> {
                        val item = drafts[call.argument<String>("id") ?: ""]
                            ?: throw ClipboardFailure("unavailable")
                        val pos = call.argument<Number>("offset")?.toLong() ?: -1L
                        RandomAccessFile(item, "r").use { src ->
                            if (pos < 0 || pos >= src.length()) throw ClipboardFailure("unavailable")
                            src.seek(pos)
                            val bytes = ByteArray(minOf(262144L, src.length() - pos).toInt())
                            src.readFully(bytes)
                            bytes
                        }
                    }
                    "release" -> {
                        drafts.remove(call.arguments as? String ?: "")?.delete()
                        null
                    }
                    else -> {
                        result.notImplemented()
                        return@setMethodCallHandler
                    }
                }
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
        folder.mkdirs()
        // Providers may supply a pipe with no length and only a transient grant.
        // Snapshot in app-private cache, stream it, remove on send/drop/detach.
        val staged = mutableListOf<File>()
        if (drafts.isEmpty()) folder.listFiles()?.filter {
            it.name.startsWith("paste-") && it.lastModified() < System.currentTimeMillis() - 86400000
        }?.forEach { it.delete() }
        try {
            return items.mapIndexed { index, uri ->
                cancel.throwIfCanceled()
                val (name, declared) = metadata(uri)
                val safeName = clipboardName(name, index + 1) {
                    val mimeType = runCatching { resolver.getType(uri) }.getOrNull()
                    MimeTypeMap.getSingleton().getExtensionFromMimeType(mimeType)
                }
                val file = File.createTempFile("paste-", ".part", folder)
                staged.add(file)
                val fd = resolver.openAssetFileDescriptor(uri, "r", cancel)
                    ?: throw ClipboardFailure("unavailable")
                fd.use {
                    val expected = if (fd.length >= 0) fd.length else declared ?: -1
                    if (expected > folder.usableSpace - 67108864L) throw ClipboardFailure("storage")
                    fd.createInputStream().use { input ->
                        reading.set(input)
                        try {
                            file.outputStream().use { out ->
                                val buffer = ByteArray(65536)
                                var checkAt = 0L
                                while (true) {
                                    cancel.throwIfCanceled()
                                    val count = input.read(buffer)
                                    if (count == -1) break
                                    if (count == 0) throw ClipboardFailure("unavailable")
                                    if (checkAt <= 0) {
                                        if (folder.usableSpace < 67108864L) throw ClipboardFailure("storage")
                                        checkAt = 4194304L
                                    }
                                    out.write(buffer, 0, count)
                                    checkAt -= count
                                }
                            }
                        } finally {
                            reading.compareAndSet(input, null)
                        }
                    }
                }
                if (file.length() == 0L) throw ClipboardFailure("unsupported")
                drafts[file.name] = file
                cancel.throwIfCanceled()
                mapOf("name" to safeName, "native" to file.name, "size" to file.length())
            }
        } catch (failure: Exception) {
            staged.forEach { drafts.remove(it.name); it.delete() }
            throw failure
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
        drafts.values.forEach { it.delete() }
        drafts.clear()
        runCatching { reading.getAndSet(null)?.close() }
    }
}

internal class ClipboardFailure(val code: String) : Exception()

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
