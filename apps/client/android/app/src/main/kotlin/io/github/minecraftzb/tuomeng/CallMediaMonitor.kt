package io.github.minecraftzb.tuomeng

import android.media.AudioAttributes
import android.media.AudioManager
import android.media.AudioPlaybackConfiguration
import android.media.AudioRecordingConfiguration
import android.media.MediaRecorder
import android.os.Build
import android.os.Handler

/** Only observes public activity flags during a voice call. Never reads audio,
 * media metadata or application identities. No callbacks outside a focus loss. */
internal class CallMediaMonitor(
    private val audio: AudioManager,
    private val handler: Handler,
    private val changed: () -> Unit,
) {
    data class Signal(val playing: Boolean, val blocked: Boolean, val silenced: Boolean = false)

    private var playback: AudioManager.AudioPlaybackCallback? = null
    private var recording: AudioManager.AudioRecordingCallback? = null
    private var listening = false
    private val poll = object : Runnable {
        override fun run() {
            if (!listening) return
            changed()
            if (listening) handler.postDelayed(this, 900)
        }
    }

    fun start() {
        if (listening) return
        listening = true
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val listener = object : AudioManager.AudioPlaybackCallback() {
                override fun onPlaybackConfigChanged(configs: MutableList<AudioPlaybackConfiguration>?) {
                    if (playback === this) changed()
                }
            }
            try {
                audio.registerAudioPlaybackCallback(listener, handler)
                playback = listener
            } catch (_: RuntimeException) { /* fall back to a bounded polling rate */ }
        }
        val recorder = object : AudioManager.AudioRecordingCallback() {
            override fun onRecordingConfigChanged(configs: MutableList<AudioRecordingConfiguration>?) {
                if (recording === this) changed()
            }
        }
        try {
            audio.registerAudioRecordingCallback(recorder, handler)
            recording = recorder
        } catch (_: RuntimeException) { /* as above */ }
        if (playback == null || recording == null) handler.postDelayed(poll, 900)
    }

    fun stop() {
        listening = false
        handler.removeCallbacks(poll)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            playback?.let {
                try { audio.unregisterAudioPlaybackCallback(it) } catch (_: RuntimeException) { android.util.Log.w("DreamLink", "listener.release.playback") }
            }
            playback = null
        }
        recording?.let {
            try { audio.unregisterAudioRecordingCallback(it) } catch (_: RuntimeException) { android.util.Log.w("DreamLink", "listener.release.recording") }
        }
        recording = null
    }

    fun signal(retrying: Boolean = false): Signal {
        try {
            // One WebRTC VOICE_COMMUNICATION recorder is expected. A competing
            // recorder or a silenced input is never positive evidence of video.
            val inputs = audio.activeRecordingConfigurations.map {
                CallInputs.Input(
                    communication = it.clientAudioSource == MediaRecorder.AudioSource.VOICE_COMMUNICATION,
                    hotword = it.clientAudioSource == CallInputs.SYSTEM_HOTWORD,
                    silenced = Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q && it.isClientSilenced,
                )
            }
            if (CallInputs.blocked(inputs, retrying)) {
                return Signal(false, true, inputs.any { it.silenced })
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                // Our join/leave cues also use USAGE_VOICE_COMMUNICATION but
                // CONTENT_TYPE_SONIFICATION. They are not a second phone call.
                val usages = audio.activePlaybackConfigurations.mapNotNull {
                    val attrs = it.audioAttributes
                    attrs.usage.takeUnless { usage ->
                        usage == AudioAttributes.USAGE_VOICE_COMMUNICATION &&
                            attrs.contentType == AudioAttributes.CONTENT_TYPE_SONIFICATION
                    }
                }
                if (usages.count { it == AudioAttributes.USAGE_VOICE_COMMUNICATION } > 1 ||
                    usages.any {
                        it == AudioAttributes.USAGE_NOTIFICATION_RINGTONE ||
                            it == AudioAttributes.USAGE_ALARM ||
                            it == AudioAttributes.USAGE_VOICE_COMMUNICATION_SIGNALLING
                    }
                ) return Signal(false, true)
                if (usages.any {
                    it == AudioAttributes.USAGE_MEDIA || it == AudioAttributes.USAGE_GAME
                }) return Signal(true, false)
                if (usages.any {
                    it != AudioAttributes.USAGE_UNKNOWN && it != AudioAttributes.USAGE_VOICE_COMMUNICATION
                }) return Signal(false, false)
            }
            return Signal(audio.isMusicActive, false)
        } catch (_: RuntimeException) {
            return Signal(false, true)
        }
    }
}
