package io.github.minecraftzb.tuomeng

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat

/** Independent of TuoMengVoiceService. Never acquires focus or changes an audio route. */
class TuoMengDisplayService : Service() {
    private var owned: Session? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val target = session
        if (target == null || intent == null || intent.getIntExtra(ID, -1) != target.id) {
            if (target == null) stopSelf(startId)
            return START_NOT_STICKY
        }
        if (intent.action == STOP) {
            target.onStopped()
            return START_NOT_STICKY
        }
        if (owned === target) return START_NOT_STICKY
        owned = target
        try {
            if (Build.VERSION.SDK_INT >= 26) {
                getSystemService(NotificationManager::class.java).createNotificationChannel(
                    NotificationChannel(CHANNEL, "屏幕共享", NotificationManager.IMPORTANCE_LOW)
                        .apply { setShowBadge(false) },
                )
            }
            val open = PendingIntent.getActivity(
                this, 42001, Intent(this, MainActivity::class.java)
                    .addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP),
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
            )
            val stop = PendingIntent.getService(
                this, target.id,
                Intent(this, TuoMengDisplayService::class.java).setAction(STOP).putExtra(ID, target.id),
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
            )
            val notification = NotificationCompat.Builder(this, CHANNEL)
                .setSmallIcon(R.drawable.ic_stat_tuomeng_call)
                .setContentTitle("托梦正在共享屏幕")
                .setContentText("点此返回频道，结束共享不会退出语音")
                .setContentIntent(open)
                .setOngoing(true).setSilent(true).setOnlyAlertOnce(true)
                .addAction(0, "结束共享", stop)
                .build()
            val type = if (Build.VERSION.SDK_INT >= 29)
                ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION else 0
            ServiceCompat.startForeground(this, 42001, notification, type)
            target.onReady()
        } catch (_: RuntimeException) {
            target.onStopped()
        }
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        val target = owned
        owned = null
        if (target != null && session === target) target.onStopped()
        super.onDestroy()
    }

    private class Session(val id: Int, val onReady: () -> Unit, val onStopped: () -> Unit)

    companion object {
        private const val CHANNEL = "tuomeng_display"
        private const val ID = "shareId"
        private const val STOP = "io.github.minecraftzb.tuomeng.STOP_DISPLAY"
        private var session: Session? = null

        fun start(context: Context, id: Int, onReady: () -> Unit, onStopped: () -> Unit) {
            if (session != null) return onStopped()
            session = Session(id, onReady, onStopped)
            try {
                ContextCompat.startForegroundService(
                    context, Intent(context, TuoMengDisplayService::class.java).putExtra(ID, id),
                )
            } catch (_: RuntimeException) {
                onStopped()
            }
        }

        fun stop(context: Context, id: Int) {
            if (session?.id != id) return
            session = null
            context.stopService(Intent(context, TuoMengDisplayService::class.java))
        }
    }
}
