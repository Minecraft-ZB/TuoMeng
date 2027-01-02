package io.github.minecraftzb.tuomeng

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.media.projection.MediaProjectionManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import com.cloudwebrtc.webrtc.TuoMengProjection
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/** A request belongs to one channel session. A late dialog result cannot start another. */
internal class TuoMengScreenShare(
    private val activity: Activity,
    messenger: BinaryMessenger,
) : MethodChannel.MethodCallHandler {
    private val channel = MethodChannel(messenger, "tuomeng/android_screen_share")
    private var request: Request? = null

    private class Request(
        val id: Int, val width: Int, val height: Int, val fps: Int,
        val audio: Boolean,
        var result: MethodChannel.Result?,
    ) {
        val code = 0x5200 + (id and 0x0fff)
        val recordCode = 0x6300 + (id and 0x0fff)
        var projection: TuoMengProjection? = null
    }

    init {
        channel.setMethodCallHandler(this)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        if (call.method == "supportsAudio") return result.success(Build.VERSION.SDK_INT >= 29)
        val id = call.argument<Int>("id") ?: return result.success(false)
        when (call.method) {
            "start" -> {
                val width = call.argument<Int>("width") ?: 0
                val height = call.argument<Int>("height") ?: 0
                val fps = call.argument<Int>("fps") ?: 0
                if (request != null || activity.isFinishing || activity.isDestroyed ||
                    width !in 2..1920 || height !in 2..1920 || minOf(width, height) > 1080 ||
                    fps !in 1..60
                ) return result.success(false)
                val audio = call.argument<Boolean>("audio") == true
                if (audio && Build.VERSION.SDK_INT < 29) {
                    return result.error("playback_unsupported", "共享设备声音需要 Android 10 或更高版本", null)
                }
                val next = Request(id, width, height, fps, audio, result)
                request = next
                if (audio && activity.checkSelfPermission(Manifest.permission.RECORD_AUDIO) !=
                    PackageManager.PERMISSION_GRANTED
                ) {
                    try {
                        activity.requestPermissions(arrayOf(Manifest.permission.RECORD_AUDIO), next.recordCode)
                    } catch (_: RuntimeException) {
                        denied(next)
                    }
                } else {
                    askForProjection(next)
                }
            }
            "stop" -> {
                request?.takeIf { it.id == id }?.let { finish(it) }
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    fun onRecordPermission(code: Int, grants: IntArray): Boolean {
        val next = request ?: return false
        if (!next.audio || next.projection != null || next.recordCode != code) return false
        if (grants.firstOrNull() == PackageManager.PERMISSION_GRANTED) askForProjection(next)
        else denied(next)
        return true
    }

    private fun denied(next: Request) {
        next.result?.error("playback_permission", "共享设备声音需要系统录音权限，可关闭声音后只分享画面", null)
        next.result = null
        finish(next)
    }

    private fun askForProjection(next: Request) {
        try {
            val manager = activity.getSystemService(Context.MEDIA_PROJECTION_SERVICE)
                as MediaProjectionManager
            activity.startActivityForResult(manager.createScreenCaptureIntent(), next.code)
        } catch (_: RuntimeException) {
            finish(next)
        }
    }

    fun onActivityResult(code: Int, result: Int, data: Intent?): Boolean {
        val next = request ?: return false
        if (code != next.code || next.projection != null) return false
        if (result != Activity.RESULT_OK || data == null) {
            finish(next)
            return true
        }
        // Android 14+ requires consent, then foreground promotion, then one
        // getMediaProjection/createVirtualDisplay pair, in that exact order.
        val projection = TuoMengProjection(data, next.width, next.height, next.fps, next.audio, { status ->
            if (request === next) {
                channel.invokeMethod("audioStatus", mapOf("id" to next.id, "status" to status))
            }
        }) {
            finish(next, notify = true)
        }
        next.projection = projection
        TuoMengDisplayService.start(activity, next.id, onReady = {
            if (request === next) {
                projection.allowCapture()
                val reply = next.result
                next.result = null
                reply?.success(true)
            }
        }, onStopped = { finish(next, notify = true) })
        Handler(Looper.getMainLooper()).postDelayed({
            if (request === next && next.result != null) finish(next)
        }, 8000)
        return true
    }

    private fun finish(active: Request, notify: Boolean = false) {
        if (active !== request) return
        request = null
        if (active.projection != null) {
            runCatching { active.projection?.close() }
            TuoMengDisplayService.stop(activity, active.id)
        }
        if (active.result != null) active.result?.success(false)
        else if (notify) channel.invokeMethod("stopped", active.id)
        active.result = null
    }

    fun close() {
        request?.let { finish(it) }
        channel.setMethodCallHandler(null)
    }
}
