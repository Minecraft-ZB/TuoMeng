package io.github.minecraftzb.tuomeng

import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.EventChannel
import java.util.ArrayDeque

/**
 * 线程安全的 Android 原生 -> Flutter EventChannel 生命周期事件桥。
 * 统一在主线程投递事件，支持短时断连期间缓存通知栏关键操作事件。
 */
object TuoMengEventBridge : EventChannel.StreamHandler {
    private const val MAX_BUFFERED_EVENTS = 8

    private val mainHandler = Handler(Looper.getMainLooper())
    private val lock = Any()
    private val pendingNotificationEvents = ArrayDeque<Map<String, Any?>>()

    @Volatile
    private var eventSink: EventChannel.EventSink? = null

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        val toFlush = mutableListOf<Map<String, Any?>>()
        synchronized(lock) {
            eventSink = events
            if (events != null) {
                while (pendingNotificationEvents.isNotEmpty()) {
                    toFlush.add(pendingNotificationEvents.removeFirst())
                }
            }
        }
        if (events != null && toFlush.isNotEmpty()) {
            mainHandler.post {
                for (payload in toFlush) {
                    eventSink?.success(payload)
                }
            }
        }
    }

    override fun onCancel(arguments: Any?) {
        synchronized(lock) {
            eventSink = null
        }
    }

    fun emitLifecycleEvent(
        type: String,
        reason: String? = null,
        shouldResumeAudio: Boolean = true,
        activeRoute: String? = null,
        bufferIfDetached: Boolean = false,
    ) {
        val payload = linkedMapOf<String, Any?>(
            "type" to type,
            "timestampMs" to System.currentTimeMillis(),
            "shouldResumeAudio" to shouldResumeAudio,
        )
        if (!reason.isNullOrBlank()) {
            payload["reason"] = reason
        }
        if (!activeRoute.isNullOrBlank()) {
            payload["activeRoute"] = activeRoute
        }

        val currentSink = synchronized(lock) {
            val sink = eventSink
            if (sink == null && bufferIfDetached) {
                while (pendingNotificationEvents.size >= MAX_BUFFERED_EVENTS) {
                    pendingNotificationEvents.removeFirst()
                }
                pendingNotificationEvents.addLast(payload)
            }
            sink
        }

        if (currentSink != null) {
            mainHandler.post {
                synchronized(lock) { eventSink }?.success(payload)
            }
        }
    }
}
