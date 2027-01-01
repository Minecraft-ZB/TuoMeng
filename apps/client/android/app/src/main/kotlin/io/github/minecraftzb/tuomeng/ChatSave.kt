package io.github.minecraftzb.tuomeng

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.provider.DocumentsContract
import android.util.Log
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMethodCodec
import java.io.OutputStream

/** The system picker grants one output. No storage permission or sender-supplied path. */
internal class ChatSave(private val activity: Activity, messenger: BinaryMessenger) {
    companion object { const val REQUEST = 18534 }
    private val channel = MethodChannel(
        messenger, "tuomeng/chat_save", StandardMethodCodec.INSTANCE, messenger.makeBackgroundTaskQueue()
    )
    @Volatile private var pending: MethodChannel.Result? = null
    @Volatile private var target: Uri? = null
    @Volatile private var closed = false
    private var output: OutputStream? = null

    init {
        channel.setMethodCallHandler { call, result ->
            try {
                check(!closed)
                when (call.method) {
                    "select" -> {
                        check(target == null && pending == null)
                        pending = result
                        val name = call.arguments as String
                        activity.runOnUiThread {
                            if (closed) return@runOnUiThread
                            try {
                                val pick = Intent(Intent.ACTION_CREATE_DOCUMENT)
                                    .addCategory(Intent.CATEGORY_OPENABLE)
                                    .setType("application/octet-stream")
                                    .putExtra(Intent.EXTRA_TITLE, name)
                                activity.startActivityForResult(pick, REQUEST)
                            } catch (_: Exception) {
                                pending = null
                                result.error("save", null, null)
                            }
                        }
                    }
                    "write" -> {
                        synchronized(this) {
                            check(!closed)
                            if (output == null) output = activity.contentResolver.openOutputStream(checkNotNull(target), "w")
                            checkNotNull(output).write(call.arguments as ByteArray)
                        }
                        result.success(null)
                    }
                    "finish", "cancel" -> {
                        finish(call.method == "finish")
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            } catch (_: Exception) {
                result.error("save", null, null)
            }
        }
    }

    fun selected(uri: Uri?) {
        val result = pending ?: return
        target = uri?.takeIf { it.scheme == "content" }
        pending = null
        result.success(target != null)
    }

    @Synchronized private fun finish(success: Boolean) {
        val stream = output
        val document = target
        output = null
        target = null
        var complete = false
        try {
            stream?.close()
            complete = success && stream != null
        } finally {
            if (!complete && document != null) {
                // ACTION_CREATE_DOCUMENT always creates a new document rather
                // than returning an existing file. Never delete arbitrary URIs.
                val resolver = activity.contentResolver
                val removed = runCatching {
                    DocumentsContract.deleteDocument(resolver, document)
                }.getOrDefault(false) || runCatching {
                    resolver.delete(document, null, null) > 0
                }.getOrDefault(false)
                if (!removed) Log.w("TuoMengChatSave", "Provider refused to remove partial document")
            }
        }
    }

    fun close() {
        closed = true
        channel.setMethodCallHandler(null)
        pending?.success(false)
        pending = null
        runCatching { finish(false) }
    }
}
