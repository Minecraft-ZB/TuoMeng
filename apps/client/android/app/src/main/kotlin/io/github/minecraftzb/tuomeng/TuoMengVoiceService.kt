package io.github.minecraftzb.tuomeng

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.IBinder
import android.os.PowerManager
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat

/**
 * 《托梦》Android 语音通话前台保活服务（foregroundServiceType="microphone"）。
 *
 * 职责：
 * 1. 进房时展示常驻通话通知，确保切到手游、返回桌面或锁屏后持续通话不断麦；
 * 2. 持有并在离房/销毁/划掉任务时规范释放 PARTIAL_WAKE_LOCK 与低延迟 WifiLock；
 * 3. 通知栏快捷按钮仅向 Dart 层上报意图事件，绝不绕过 Dart 层手动静音最高优先级。
 */
class TuoMengVoiceService : Service() {

    private var wakeLock: PowerManager.WakeLock? = null
    private var wifiLock: WifiManager.WifiLock? = null
    private var currentNotification: Notification? = null
    private var usesMicrophone = false
    private val handler = Handler(Looper.getMainLooper())
    private val renewal = Runnable {
        if (foreground === this) acquireLocks()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        ensureNotificationChannel()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_STOP -> {
                stopAndCleanup()
                return START_NOT_STICKY
            }

            ACTION_TOGGLE_MUTE -> {
                TuoMengEventBridge.emitLifecycleEvent(
                    type = "notificationToggleMute",
                    reason = "notification_action",
                    bufferIfDetached = true,
                )
                return START_NOT_STICKY
            }

            ACTION_TOGGLE_DEAFEN -> {
                TuoMengEventBridge.emitLifecycleEvent(
                    type = "notificationToggleDeafen",
                    reason = "notification_action",
                    bufferIfDetached = true,
                )
                return START_NOT_STICKY
            }

            ACTION_LEAVE_ROOM -> {
                TuoMengEventBridge.emitLifecycleEvent(
                    type = "notificationLeaveRoom",
                    reason = "notification_action",
                    bufferIfDetached = true,
                )
                return START_NOT_STICKY
            }

            ACTION_START_OR_UPDATE -> {
                val roomName = intent?.getStringExtra(EXTRA_ROOM_NAME)
                    ?.trim()
                    .orEmpty()
                    .ifEmpty { getString(R.string.tuomeng_default_room_name) }
                val statusText = intent?.getStringExtra(EXTRA_STATUS_TEXT)?.trim().orEmpty()
                val isMuted = intent?.getBooleanExtra(EXTRA_IS_MUTED, false) ?: false
                val isDeafened = intent?.getBooleanExtra(EXTRA_IS_DEAFENED, false) ?: false
                val memberCount = intent?.getIntExtra(EXTRA_MEMBER_COUNT, 1) ?: 1

                val notification = buildCallNotification(
                    roomName = roomName,
                    statusText = statusText,
                    isMuted = isMuted,
                    isDeafened = isDeafened,
                    memberCount = memberCount,
                )

                // Two requests can arrive before the first onStartCommand.
                // Never promote an existing microphone service a second time.
                if (foreground === this) {
                    refreshNotification(notification)
                    return START_NOT_STICKY
                }
                val promoted = promoteToForeground(notification)
                if (!promoted) {
                    stopAndCleanup()
                    return START_NOT_STICKY
                }

                acquireLocks()
                foreground = this
                return START_NOT_STICKY
            }

            else -> return START_NOT_STICKY
        }
    }

    override fun onTaskRemoved(rootIntent: Intent?) {
        // 用户从最近任务划掉应用时立即释放锁与音频焦点，避免残留僵尸通话通知。
        TuoMengAudioController.stopSharedSession()
        stopAndCleanup()
        super.onTaskRemoved(rootIntent)
    }

    override fun onDestroy() {
        releaseLocks()
        if (foreground === this) foreground = null
        super.onDestroy()
    }

    private fun refreshNotification(notification: Notification): Boolean {
        currentNotification = notification
        return try {
            val manager = getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
                ?: return false
            manager.notify(NOTIFICATION_ID, notification)
            true
        } catch (e: RuntimeException) {
            // A rejected notification refresh must not tear down an active call.
            Log.w(TAG, "Could not refresh call notification", e)
            false
        }
    }

    private fun promoteToForeground(notification: Notification): Boolean {
        return try {
            val canRecord = hasRecordAudioPermission(this)
            val fgsType = when {
                canRecord && Build.VERSION.SDK_INT >= Build.VERSION_CODES.R ->
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE
                Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q ->
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK
                else -> 0
            }
            ServiceCompat.startForeground(this, NOTIFICATION_ID, notification, fgsType)
            usesMicrophone = canRecord
            currentNotification = notification
            true
        } catch (sec: SecurityException) {
            Log.e(TAG, "Failed to start microphone foreground service", sec)
            false
        } catch (e: RuntimeException) {
            Log.e(TAG, "Unexpected error starting foreground service", e)
            false
        }
    }

    private fun stopAndCleanup() {
        releaseLocks()
        if (foreground === this) foreground = null
        try {
            ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE)
        } catch (e: RuntimeException) {
            Log.w(TAG, "stopForeground failed", e)
        }
        stopSelf()
    }

    private fun acquireLocks() {
        handler.removeCallbacks(renewal)
        handler.postDelayed(renewal, 8 * 60_000L)
        try {
            if (wakeLock == null) {
                val pm = getSystemService(Context.POWER_SERVICE) as? PowerManager
                wakeLock = pm?.newWakeLock(
                    PowerManager.PARTIAL_WAKE_LOCK,
                    WAKE_LOCK_TAG,
                )?.apply {
                    setReferenceCounted(false)
                }
            }
            // Renew only while this service owns the live call.
            wakeLock?.acquire(10 * 60_000L)
        } catch (e: RuntimeException) {
            Log.w(TAG, "Failed to acquire PARTIAL_WAKE_LOCK", e)
        }

        try {
            if (wifiLock == null) {
                val wm = applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
                val lockType = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    WifiManager.WIFI_MODE_FULL_LOW_LATENCY
                } else {
                    @Suppress("DEPRECATION")
                    WifiManager.WIFI_MODE_FULL_HIGH_PERF
                }
                wifiLock = wm?.createWifiLock(lockType, WIFI_LOCK_TAG)?.apply {
                    setReferenceCounted(false)
                }
            }
            if (wifiLock?.isHeld == false) {
                wifiLock?.acquire()
            }
        } catch (e: RuntimeException) {
            Log.w(TAG, "Failed to acquire WifiLock", e)
        }
    }

    private fun releaseLocks() {
        handler.removeCallbacks(renewal)
        try {
            if (wakeLock?.isHeld == true) {
                wakeLock?.release()
            }
        } catch (e: RuntimeException) {
            Log.w(TAG, "Failed to release WakeLock", e)
        } finally {
            wakeLock = null
        }

        try {
            if (wifiLock?.isHeld == true) {
                wifiLock?.release()
            }
        } catch (e: RuntimeException) {
            Log.w(TAG, "Failed to release WifiLock", e)
        } finally {
            wifiLock = null
        }
    }

    private fun ensureNotificationChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager ?: return
        val existing = nm.getNotificationChannel(CHANNEL_ID)
        if (existing != null) return

        val channel = NotificationChannel(
            CHANNEL_ID,
            getString(R.string.tuomeng_voice_channel_name),
            NotificationManager.IMPORTANCE_DEFAULT,
        ).apply {
            description = getString(R.string.tuomeng_voice_channel_description)
            setShowBadge(false)
            lockscreenVisibility = Notification.VISIBILITY_PUBLIC
            setSound(null, null)
            enableVibration(false)
        }
        nm.createNotificationChannel(channel)
    }

    private fun buildCallNotification(
        roomName: String,
        statusText: String,
        isMuted: Boolean,
        isDeafened: Boolean,
        memberCount: Int,
    ): Notification {
        val openAppIntent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val contentPendingIntent = PendingIntent.getActivity(
            this,
            REQ_OPEN_APP,
            openAppIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val stateSummary = when {
            isDeafened -> "已闭耳静音"
            isMuted -> "麦克风已静音"
            statusText.isNotBlank() -> statusText
            else -> "语音连接中"
        }
        val countSummary = if (memberCount > 0) " · ${memberCount}人在房" else ""

        val muteActionIntent = serviceActionPendingIntent(ACTION_TOGGLE_MUTE, REQ_TOGGLE_MUTE)
        val deafenActionIntent = serviceActionPendingIntent(ACTION_TOGGLE_DEAFEN, REQ_TOGGLE_DEAFEN)
        val leaveActionIntent = serviceActionPendingIntent(ACTION_LEAVE_ROOM, REQ_LEAVE_ROOM)

        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_stat_tuomeng_call)
            .setContentTitle("《托梦》语音通话中 · $roomName")
            .setContentText("$stateSummary$countSummary")
            .setContentIntent(contentPendingIntent)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setCategory(NotificationCompat.CATEGORY_CALL)
            .setPriority(NotificationCompat.PRIORITY_DEFAULT)
            .setSilent(true)
            .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
            .addAction(0, if (isMuted) "取消静音" else "静音", muteActionIntent)
            .addAction(0, if (isDeafened) "取消闭耳" else "闭耳", deafenActionIntent)
            .addAction(0, "离房", leaveActionIntent)
            .build()
    }

    private fun serviceActionPendingIntent(action: String, requestCode: Int): PendingIntent {
        val intent = Intent(this, TuoMengVoiceService::class.java).apply {
            this.action = action
        }
        return PendingIntent.getService(
            this,
            requestCode,
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
    }

    companion object {
        private const val TAG = "TuoMengVoiceService"
        private const val CHANNEL_ID = "tuomeng_voice_call"
        private const val NOTIFICATION_ID = 41001
        private const val WAKE_LOCK_TAG = "io.github.minecraftzb.tuomeng:VoiceCallWakeLock"
        private const val WIFI_LOCK_TAG = "io.github.minecraftzb.tuomeng:VoiceCallWifiLock"

        private const val REQ_OPEN_APP = 1001
        private const val REQ_TOGGLE_MUTE = 1002
        private const val REQ_TOGGLE_DEAFEN = 1003
        private const val REQ_LEAVE_ROOM = 1004

        const val ACTION_START_OR_UPDATE = "io.github.minecraftzb.tuomeng.action.START_OR_UPDATE_CALL"
        const val ACTION_STOP = "io.github.minecraftzb.tuomeng.action.STOP_CALL"
        const val ACTION_TOGGLE_MUTE = "io.github.minecraftzb.tuomeng.action.TOGGLE_MUTE"
        const val ACTION_TOGGLE_DEAFEN = "io.github.minecraftzb.tuomeng.action.TOGGLE_DEAFEN"
        const val ACTION_LEAVE_ROOM = "io.github.minecraftzb.tuomeng.action.LEAVE_ROOM"

        const val EXTRA_ROOM_NAME = "roomName"
        const val EXTRA_STATUS_TEXT = "statusText"
        const val EXTRA_IS_MUTED = "isMuted"
        const val EXTRA_IS_DEAFENED = "isDeafened"
        const val EXTRA_MEMBER_COUNT = "memberCount"

        // MethodChannel and Service callbacks run on the main thread. Clear
        // this reference before a rapid rejoin can update a stopping service.
        @Volatile private var foreground: TuoMengVoiceService? = null
        val isRunning: Boolean get() = foreground != null

        fun refresh(context: Context) {
            val service = foreground ?: return
            val notification = service.currentNotification ?: return
            if (service.usesMicrophone != hasRecordAudioPermission(context)) {
                service.promoteToForeground(notification)
            } else {
                service.refreshNotification(notification)
            }
        }

        fun hasRecordAudioPermission(context: Context): Boolean {
            return ContextCompat.checkSelfPermission(
                context,
                Manifest.permission.RECORD_AUDIO,
            ) == PackageManager.PERMISSION_GRANTED
        }

        fun startOrUpdate(
            context: Context,
            allowStart: Boolean,
            roomName: String,
            statusText: String,
            isMuted: Boolean,
            isDeafened: Boolean,
            memberCount: Int,
        ): Boolean {
            foreground?.let { service ->
                return service.refreshNotification(
                    service.buildCallNotification(roomName, statusText, isMuted, isDeafened, memberCount),
                )
            }
            // A background update is not permission to create a microphone service.
            if (!allowStart) return false
            val intent = Intent(context, TuoMengVoiceService::class.java).apply {
                action = ACTION_START_OR_UPDATE
                putExtra(EXTRA_ROOM_NAME, roomName)
                putExtra(EXTRA_STATUS_TEXT, statusText)
                putExtra(EXTRA_IS_MUTED, isMuted)
                putExtra(EXTRA_IS_DEAFENED, isDeafened)
                putExtra(EXTRA_MEMBER_COUNT, memberCount)
            }
            return try {
                ContextCompat.startForegroundService(context, intent)
                true
            } catch (e: RuntimeException) {
                Log.e(TAG, "Unable to start TuoMengVoiceService", e)
                false
            }
        }

        fun stop(context: Context) {
            val service = foreground
            if (service != null) {
                service.stopAndCleanup()
            } else {
                // Leaving immediately after join can race a queued first start.
                context.stopService(Intent(context, TuoMengVoiceService::class.java))
            }
        }
    }
}
