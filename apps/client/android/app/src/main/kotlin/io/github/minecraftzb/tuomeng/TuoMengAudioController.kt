package io.github.minecraftzb.tuomeng

import android.Manifest
import android.bluetooth.BluetoothHeadset
import android.bluetooth.BluetoothProfile
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.media.AudioAttributes
import android.media.AudioDeviceCallback
import android.media.AudioDeviceInfo
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import androidx.core.content.ContextCompat
import io.github.minecraftzb.tuomeng.CallAudioFocus.Change
import io.github.minecraftzb.tuomeng.CallAudioFocus.Event
import io.github.minecraftzb.tuomeng.CallAudioFocus.MediaDecision

/**
 * Android 原生通信音频会话、音频焦点（来电打断/恢复）与音频输出路由控制器。
 *
 * - API 31+（Android 12+）：使用 AudioManager.availableCommunicationDevices / setCommunicationDevice
 *   及 OnCommunicationDeviceChangedListener / OnModeChangedListener；
 * - API 24~30（Android 7~11）：使用 Bluetooth SCO + isSpeakerphoneOn 回退策略；
 * - 隐私最小化：通过 AudioFocusRequest 与 AudioManager.mode 识别系统来电打断，不索要 READ_PHONE_STATE；
 * - 安全约束：恢复音频焦点或设备热插拔后，仅上报生命周期事件，绝不绕过 Dart 层手动静音锁。
 */
class TuoMengAudioController(
    private val appContext: Context,
    private val onCallStream: (Boolean) -> Unit,
) {

    private val audioManager = appContext.getSystemService(Context.AUDIO_SERVICE) as AudioManager
    private val mainHandler = Handler(Looper.getMainLooper())

    @Volatile
    var isCallSessionActive: Boolean = false
        private set
    private var ownsMode = false
    private var audioFocusRequest: AudioFocusRequest? = null
    private var focus = CallAudioFocus()
    private var audioFocusListener: AudioManager.OnAudioFocusChangeListener? = null
    private val media = CallMediaMonitor(audioManager, mainHandler) { checkPlayback() }
    private var mediaLoss: Change? = null
    private var awaitingPlayback = false
    private var mediaPlaying = false
    private val playbackDeadline = Runnable { checkPlayback(deadline = true) }
    private var preferredRoute: String? = null
    private var scoStartedByUs: Boolean = false
    private var lastReportedRoute: String? = null
    private val selectedOutput = CallRoute()
    private fun lostOutput(route: String, id: Int? = null) {
        if (!isCallSessionActive || !selectedOutput.lost(route, id)) return
        preferredRoute = null
        TuoMengEventBridge.emitLifecycleEvent(
            type = "audioDeviceLost",
            reason = "当前通话耳机已断开，已自动安全静音",
            shouldResumeAudio = true,
            activeRoute = getCurrentAudioOutputRoute(),
        )
    }
    private var monitoringStarted: Boolean = false

    private var commDeviceListenerApi31: AudioManager.OnCommunicationDeviceChangedListener? = null
    private var modeChangedListenerApi31: AudioManager.OnModeChangedListener? = null

    private val audioDeviceCallback = object : AudioDeviceCallback() {
        override fun onAudioDevicesAdded(addedDevices: Array<out AudioDeviceInfo>) {
            if (addedDevices.any { isRelevantCommunicationDevice(it) }) {
                notifyRouteChanged("audio_device_added", force = true)
            }
        }

        override fun onAudioDevicesRemoved(removedDevices: Array<out AudioDeviceInfo>) {
            val removedExternal = removedDevices.filter { isExternalHeadsetOrBluetooth(it) }
            if (removedExternal.isNotEmpty()) {
                if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S &&
                    removedExternal.any { isBluetoothDeviceType(it.type) } &&
                    scoStartedByUs
                ) {
                    stopLegacyBluetoothSco()
                }
                for (device in removedExternal) {
                    if (device.isSink) lostOutput(mapDeviceTypeToRoute(device.type), device.id)
                }
                notifyRouteChanged("audio_device_removed", force = true)
            }
        }
    }

    private val routeBroadcastReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            val action = intent?.action ?: return
            when (action) {
                Intent.ACTION_HEADSET_PLUG -> {
                    val state = intent.getIntExtra("state", -1)
                    if (state == 0) {
                        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) lostOutput(ROUTE_WIRED_HEADSET)
                    }
                    notifyRouteChanged(
                        if (state == 1) "wired_headset_plugged" else "wired_headset_unplugged",
                        force = true,
                    )
                }

                AudioManager.ACTION_AUDIO_BECOMING_NOISY -> {
                    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) {
                        lostOutput(ROUTE_WIRED_HEADSET)
                        lostOutput(ROUTE_BLUETOOTH)
                    }
                    notifyRouteChanged("audio_becoming_noisy", force = true)
                }

                AudioManager.ACTION_SCO_AUDIO_STATE_UPDATED -> {
                    val state = intent.getIntExtra(
                        AudioManager.EXTRA_SCO_AUDIO_STATE,
                        AudioManager.SCO_AUDIO_STATE_ERROR,
                    )
                    if (state == AudioManager.SCO_AUDIO_STATE_DISCONNECTED && scoStartedByUs) {
                        scoStartedByUs = false
                        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) lostOutput(ROUTE_BLUETOOTH)
                    }
                    notifyRouteChanged("bluetooth_sco_state_$state", force = true)
                }

                BluetoothHeadset.ACTION_CONNECTION_STATE_CHANGED -> {
                    val state = intent.getIntExtra(
                        BluetoothProfile.EXTRA_STATE,
                        BluetoothProfile.STATE_DISCONNECTED,
                    )
                    if (state == BluetoothProfile.STATE_DISCONNECTED) {
                        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S && scoStartedByUs) {
                            stopLegacyBluetoothSco()
                        }
                        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) lostOutput(ROUTE_BLUETOOTH)
                    }
                    notifyRouteChanged("bluetooth_connection_state_$state", force = true)
                }
            }
        }
    }

    fun startMonitoring() {
        if (monitoringStarted) return
        monitoringStarted = true

        try {
            audioManager.registerAudioDeviceCallback(audioDeviceCallback, mainHandler)
        } catch (e: RuntimeException) {
            Log.w(TAG, "registerAudioDeviceCallback failed", e)
        }

        val filter = IntentFilter().apply {
            addAction(Intent.ACTION_HEADSET_PLUG)
            addAction(AudioManager.ACTION_AUDIO_BECOMING_NOISY)
            addAction(AudioManager.ACTION_SCO_AUDIO_STATE_UPDATED)
            addAction(BluetoothHeadset.ACTION_CONNECTION_STATE_CHANGED)
        }
        try {
            ContextCompat.registerReceiver(
                appContext,
                routeBroadcastReceiver,
                filter,
                ContextCompat.RECEIVER_NOT_EXPORTED,
            )
        } catch (e: RuntimeException) {
            Log.w(TAG, "registerReceiver failed", e)
        }

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            val executor = ContextCompat.getMainExecutor(appContext)
            val commListener = AudioManager.OnCommunicationDeviceChangedListener { device ->
                val route = device?.let { mapDeviceTypeToRoute(it.type) } ?: getCurrentAudioOutputRoute()
                notifyRouteChanged("communication_device_changed", explicitRoute = route)
            }
            commDeviceListenerApi31 = commListener
            try {
                audioManager.addOnCommunicationDeviceChangedListener(executor, commListener)
            } catch (e: RuntimeException) {
                Log.w(TAG, "addOnCommunicationDeviceChangedListener failed", e)
            }

            val modeListener = AudioManager.OnModeChangedListener { newMode ->
                handleAudioModeChanged(newMode)
            }
            modeChangedListenerApi31 = modeListener
            try {
                audioManager.addOnModeChangedListener(executor, modeListener)
            } catch (e: RuntimeException) {
                Log.w(TAG, "addOnModeChangedListener failed", e)
            }
        }
    }

    fun stopMonitoring() {
        if (!monitoringStarted) return
        monitoringStarted = false

        try {
            audioManager.unregisterAudioDeviceCallback(audioDeviceCallback)
        } catch (_: RuntimeException) { android.util.Log.w("DreamLink", "listener.release.device") }

        try {
            appContext.unregisterReceiver(routeBroadcastReceiver)
        } catch (_: RuntimeException) { android.util.Log.w("DreamLink", "listener.release.route") }

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            commDeviceListenerApi31?.let {
                try {
                    audioManager.removeOnCommunicationDeviceChangedListener(it)
                } catch (_: RuntimeException) { android.util.Log.w("DreamLink", "listener.release.communication") }
            }
            commDeviceListenerApi31 = null

            modeChangedListenerApi31?.let {
                try {
                    audioManager.removeOnModeChangedListener(it)
                } catch (_: RuntimeException) { android.util.Log.w("DreamLink", "listener.release.mode") }
            }
            modeChangedListenerApi31 = null
        }
    }

    fun startCallSession(allowFocus: Boolean) {
        // Retrying a missing foreground service is not a request to take audio
        // focus back from a video or phone call.
        if (isCallSessionActive) return
        activeSharedInstance = this
        startMonitoring()
        focus = CallAudioFocus()
        isCallSessionActive = true
        if (systemBusy()) {
            observeFocus(Change.LOSS, "system_phone_call", true)
        } else if (!allowFocus) {
            observeFocus(Change.LOSS, "audio_focus_denied", false)
        } else {
            when (requestVoiceAudioFocus(acceptDelayed = true)) {
                AudioManager.AUDIOFOCUS_REQUEST_GRANTED -> {
                    if (systemBusy()) observeFocus(Change.MODE, "system_phone_call", true)
                    else enterCommunicationMode()
                }
                AudioManager.AUDIOFOCUS_REQUEST_DELAYED ->
                    observeFocus(Change.TRANSIENT_LOSS, "audio_focus_delayed")
                else -> observeFocus(Change.LOSS, "audio_focus_denied")
            }
        }
        notifyRouteChanged("call_session_started", force = true)
    }

    fun recheckCallMode() {
        // Android 11 and earlier lack a mode listener. After a permanent
        // loss there may be no further focus callbacks either. Recheck the
        // mode on return, but never request focus simply for opening the app.
        if (isCallSessionActive && focus.paused) handleAudioModeChanged(currentMode())
        if (isCallSessionActive && mediaLoss != null) checkPlayback()
    }

    fun resumeCallAudio(): Boolean {
        if (!focus.canRetry(isCallSessionActive, systemBusy())) {
            Log.i(TAG, "audio_resume_rejected: phone_or_inactive")
            return false
        }
        abandonVoiceAudioFocus()
        if (requestVoiceAudioFocus(acceptDelayed = false) != AudioManager.AUDIOFOCUS_REQUEST_GRANTED) {
            observeFocus(Change.LOSS, "audio_focus_denied")
            return false
        }
        if (systemBusy()) {
            abandonVoiceAudioFocus()
            observeFocus(Change.LOSS, "system_phone_call", true)
            return false
        }
        enterCommunicationMode()
        val signal = media.signal(retrying = true)
        if (systemBusy() || signal.blocked) {
            Log.i(TAG, "audio_resume_rejected: busy, silenced=${signal.silenced}")
            releaseCommunicationMode()
            abandonVoiceAudioFocus()
            observeFocus(Change.LOSS, "audio_focus_loss")
            return false
        }
        observeFocus(Change.RETRY_GRANTED, "audio_focus_regained", false)
        return !focus.paused
    }

    fun stopCallSession() {
        if (!isCallSessionActive) return
        isCallSessionActive = false
        stopPlaybackChecks()
        preferredRoute = null
        selectedOutput.update(null, null)
        releaseCommunicationMode()
        abandonVoiceAudioFocus()
        if (activeSharedInstance === this) activeSharedInstance = null
    }

    private fun releaseCommunicationMode() {
        onCallStream(false)
        if (!ownsMode && !scoStartedByUs) return

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            try {
                audioManager.clearCommunicationDevice()
            } catch (e: RuntimeException) {
                Log.w(TAG, "clearCommunicationDevice failed", e)
            }
        } else {
            stopLegacyBluetoothSco()
            try {
                @Suppress("DEPRECATION")
                audioManager.isSpeakerphoneOn = false
            } catch (e: RuntimeException) {
                Log.w(TAG, "Failed to reset speakerphone", e)
            }
        }

        try {
            // Release our own communication-mode request, never request a
            // system-owned mode saved during an incoming call.
            if (ownsMode) audioManager.mode = AudioManager.MODE_NORMAL
        } catch (e: RuntimeException) {
            Log.w(TAG, "Failed to restore audio mode", e)
        } finally {
            ownsMode = false
        }

    }

    fun listAudioDevices(): List<Map<String, Any?>> {
        val result = mutableListOf<Map<String, Any?>>()
        val currentRoute = getCurrentAudioOutputRoute()

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            val activeDeviceId = try {
                audioManager.communicationDevice?.id
            } catch (_: RuntimeException) {
                null
            }
            val commDevices = try {
                audioManager.availableCommunicationDevices
            } catch (e: RuntimeException) {
                Log.w(TAG, "availableCommunicationDevices failed", e)
                emptyList()
            }
            val seenIds = HashSet<Int>()
            for (device in commDevices) {
                if (!seenIds.add(device.id)) continue
                val route = mapDeviceTypeToRoute(device.type)
                if (route == ROUTE_UNKNOWN) continue
                result.add(
                    mapOf(
                        "id" to "android_out_${device.id}",
                        "label" to resolveDeviceLabel(device, route),
                        "kind" to "output",
                        "route" to route,
                        "isDefault" to (route == ROUTE_EARPIECE || route == ROUTE_SPEAKER),
                        "isActive" to (activeDeviceId == device.id || (activeDeviceId == null && route == currentRoute)),
                    ),
                )
            }
        } else {
            val outputDevices = audioManager.getDevices(AudioManager.GET_DEVICES_OUTPUTS)
            val seenRoutes = HashSet<String>()
            for (device in outputDevices) {
                val route = mapDeviceTypeToRoute(device.type)
                if (route == ROUTE_UNKNOWN || !seenRoutes.add(route)) continue
                result.add(
                    mapOf(
                        "id" to "android_out_${device.id}",
                        "label" to resolveDeviceLabel(device, route),
                        "kind" to "output",
                        "route" to route,
                        "isDefault" to (route == ROUTE_EARPIECE),
                        "isActive" to (route == currentRoute),
                    ),
                )
            }
        }

        // 枚举输入麦克风设备供状态诊断与设备展示使用
        val inputDevices = audioManager.getDevices(AudioManager.GET_DEVICES_INPUTS)
        for (device in inputDevices) {
            val route = mapInputDeviceRoute(device.type)
            if (route == ROUTE_UNKNOWN) continue
            result.add(
                mapOf(
                    "id" to "android_in_${device.id}",
                    "label" to resolveInputLabel(device, route),
                    "kind" to "input",
                    "route" to route,
                    "isDefault" to (device.type == AudioDeviceInfo.TYPE_BUILTIN_MIC),
                    "isActive" to (route == currentRoute || (currentRoute == ROUTE_SPEAKER && device.type == AudioDeviceInfo.TYPE_BUILTIN_MIC)),
                ),
            )
        }

        return result
    }

    fun getCurrentAudioOutputRoute(): String {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            val active = try {
                audioManager.communicationDevice
            } catch (_: RuntimeException) {
                null
            }
            if (active != null) {
                val mapped = mapDeviceTypeToRoute(active.type)
                if (mapped != ROUTE_UNKNOWN) {
                    return mapped
                }
            }
        }

        @Suppress("DEPRECATION")
        if (audioManager.isBluetoothScoOn) {
            return ROUTE_BLUETOOTH
        }

        @Suppress("DEPRECATION")
        if (audioManager.isSpeakerphoneOn) {
            return ROUTE_SPEAKER
        }

        val outputs = audioManager.getDevices(AudioManager.GET_DEVICES_OUTPUTS)
        if (outputs.any { isWiredHeadsetType(it.type) }) {
            return ROUTE_WIRED_HEADSET
        }
        if (outputs.any { it.type == AudioDeviceInfo.TYPE_BUILTIN_EARPIECE }) {
            return ROUTE_EARPIECE
        }
        if (outputs.any { it.type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER }) {
            return ROUTE_SPEAKER
        }
        return ROUTE_UNKNOWN
    }

    fun setAudioOutputRoute(route: String): Boolean {
        if (!isCallSessionActive || route !in VALID_OUTPUT_ROUTES ||
            focus.paused || systemBusy()) {
            return false
        }

        enterCommunicationMode()

        val switched = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            setRouteApi31(route)
        } else {
            setRouteLegacy(route)
        }

        if (switched) {
            preferredRoute = route
            notifyRouteChanged("route_requested", force = true)
        }
        return switched
    }

    fun selectAudioOutputDevice(deviceId: String): Boolean {
        if (!isCallSessionActive || focus.paused || systemBusy()) return false
        if (!deviceId.startsWith("android_out_")) return false
        val numericId = deviceId.removePrefix("android_out_").toIntOrNull() ?: return false

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            val target = try {
                audioManager.availableCommunicationDevices.firstOrNull { it.id == numericId }
            } catch (_: RuntimeException) {
                null
            } ?: return false
            val ok = try {
                audioManager.setCommunicationDevice(target)
            } catch (e: RuntimeException) {
                Log.w(TAG, "setCommunicationDevice($deviceId) failed", e)
                false
            }
            if (ok) {
                val route = mapDeviceTypeToRoute(target.type)
                preferredRoute = route
                notifyRouteChanged("device_selected", force = true)
            }
            return ok
        }

        val target = audioManager.getDevices(AudioManager.GET_DEVICES_OUTPUTS)
            .firstOrNull { it.id == numericId } ?: return false
        val route = mapDeviceTypeToRoute(target.type)
        return setAudioOutputRoute(route)
    }

    private fun setRouteApi31(route: String): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return false
        val available = try {
            audioManager.availableCommunicationDevices
        } catch (e: RuntimeException) {
            Log.w(TAG, "availableCommunicationDevices failed", e)
            return false
        }

        val target = when (route) {
            ROUTE_SPEAKER -> available.firstOrNull { it.type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER }
            ROUTE_EARPIECE -> available.firstOrNull { it.type == AudioDeviceInfo.TYPE_BUILTIN_EARPIECE }
            ROUTE_BLUETOOTH -> available.firstOrNull { it.type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO }
                ?: available.firstOrNull { it.type == AudioDeviceInfo.TYPE_BLE_HEADSET }
                ?: available.firstOrNull { isBluetoothDeviceType(it.type) }

            ROUTE_WIRED_HEADSET -> available.firstOrNull { it.type == AudioDeviceInfo.TYPE_WIRED_HEADSET }
                ?: available.firstOrNull { it.type == AudioDeviceInfo.TYPE_USB_HEADSET }
                ?: available.firstOrNull { isWiredHeadsetType(it.type) }

            else -> null
        } ?: return false

        return try {
            audioManager.setCommunicationDevice(target)
        } catch (sec: SecurityException) {
            Log.w(TAG, "Permission error calling setCommunicationDevice($route)", sec)
            false
        } catch (e: RuntimeException) {
            Log.w(TAG, "setCommunicationDevice($route) failed", e)
            false
        }
    }

    @Suppress("DEPRECATION")
    private fun setRouteLegacy(route: String): Boolean {
        return try {
            when (route) {
                ROUTE_BLUETOOTH -> {
                    val hasBluetooth = audioManager.getDevices(AudioManager.GET_DEVICES_OUTPUTS)
                        .any { isBluetoothDeviceType(it.type) }
                    if (!hasBluetooth || !audioManager.isBluetoothScoAvailableOffCall) {
                        return false
                    }
                    audioManager.isSpeakerphoneOn = false
                    audioManager.startBluetoothSco()
                    audioManager.isBluetoothScoOn = true
                    scoStartedByUs = true
                    true
                }

                ROUTE_SPEAKER -> {
                    stopLegacyBluetoothSco()
                    audioManager.isSpeakerphoneOn = true
                    true
                }

                ROUTE_WIRED_HEADSET -> {
                    val hasWired = audioManager.getDevices(AudioManager.GET_DEVICES_OUTPUTS)
                        .any { isWiredHeadsetType(it.type) }
                    if (!hasWired) {
                        return false
                    }
                    stopLegacyBluetoothSco()
                    audioManager.isSpeakerphoneOn = false
                    true
                }

                ROUTE_EARPIECE -> {
                    stopLegacyBluetoothSco()
                    audioManager.isSpeakerphoneOn = false
                    true
                }

                else -> false
            }
        } catch (sec: SecurityException) {
            Log.w(TAG, "Permission error switching legacy route=$route", sec)
            false
        } catch (e: RuntimeException) {
            Log.w(TAG, "Error switching legacy route=$route", e)
            false
        }
    }

    @Suppress("DEPRECATION")
    private fun stopLegacyBluetoothSco() {
        try {
            if (audioManager.isBluetoothScoOn || scoStartedByUs) {
                audioManager.isBluetoothScoOn = false
                audioManager.stopBluetoothSco()
            }
        } catch (e: RuntimeException) {
            Log.w(TAG, "stopBluetoothSco failed", e)
        } finally {
            scoStartedByUs = false
        }
    }

    private fun requestVoiceAudioFocus(acceptDelayed: Boolean): Int {
        // Each request has its own listener. Ignore queued callbacks from a
        // previous channel or from before an explicit resume.
        val listener = object : AudioManager.OnAudioFocusChangeListener {
            override fun onAudioFocusChange(focusChange: Int) {
                if (audioFocusListener === this && isCallSessionActive) {
                    handleAudioFocusChange(focusChange)
                }
            }
        }
        audioFocusListener = listener
        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                val attrs = AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                    .build()
                val req = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN)
                    .setAudioAttributes(attrs)
                    .setAcceptsDelayedFocusGain(acceptDelayed)
                    .setWillPauseWhenDucked(false)
                    .setOnAudioFocusChangeListener(listener, mainHandler)
                    .build()
                audioFocusRequest = req
                audioManager.requestAudioFocus(req)
            } else {
                @Suppress("DEPRECATION")
                audioManager.requestAudioFocus(
                    listener,
                    AudioManager.STREAM_VOICE_CALL,
                    AudioManager.AUDIOFOCUS_GAIN,
                )
            }
        } catch (e: RuntimeException) {
            Log.w(TAG, "requestAudioFocus failed", e)
            AudioManager.AUDIOFOCUS_REQUEST_FAILED
        }
    }

    private fun abandonVoiceAudioFocus() {
        val listener = audioFocusListener ?: return
        audioFocusListener = null
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                audioFocusRequest?.let { audioManager.abandonAudioFocusRequest(it) }
            } else {
                @Suppress("DEPRECATION")
                audioManager.abandonAudioFocus(listener)
            }
        } catch (e: RuntimeException) {
            Log.w(TAG, "abandonAudioFocus failed", e)
        } finally {
            audioFocusRequest = null
        }
    }

    private fun currentMode(): Int = try {
        audioManager.mode
    } catch (_: RuntimeException) {
        AudioManager.MODE_INVALID
    }

    // Include call screening, call redirection, and unknown modes. A normal
    // focus loss alone does not identify the other app as a media player.
    private fun systemBusy(mode: Int = currentMode()) =
        mode != AudioManager.MODE_NORMAL && mode != AudioManager.MODE_IN_COMMUNICATION

    private fun enterCommunicationMode() {
        try {
            audioManager.mode = AudioManager.MODE_IN_COMMUNICATION
            ownsMode = true
            onCallStream(true)
        } catch (e: RuntimeException) {
            Log.w(TAG, "Failed to enter MODE_IN_COMMUNICATION", e)
        }
    }

    private fun handleAudioFocusChange(change: Int) {
        when (change) {
            AudioManager.AUDIOFOCUS_LOSS -> beginPlaybackCheck(Change.LOSS)
            AudioManager.AUDIOFOCUS_LOSS_TRANSIENT -> beginPlaybackCheck(Change.TRANSIENT_LOSS)
            AudioManager.AUDIOFOCUS_GAIN -> {
                if (focus.paused && !systemBusy() && media.signal().blocked) {
                    observeFocus(Change.LOSS, "audio_focus_loss")
                } else {
                    observeFocus(Change.GAIN, "audio_focus_regained")
                }
                stopPlaybackChecks()
            }
            AudioManager.AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK ->
                if (systemBusy()) observeFocus(Change.MODE, "system_phone_call", true)
        }
    }

    private fun beginPlaybackCheck(change: Change) {
        if (mediaLoss != Change.LOSS) mediaLoss = change
        if (!awaitingPlayback) {
            awaitingPlayback = true
            // A player commonly requests focus before the first output frame.
            // Repeated requests must not keep extending the decision window.
            mainHandler.postDelayed(playbackDeadline, CallAudioFocus.PLAYBACK_GRACE_MS)
        }
        media.start()
        checkPlayback()
    }

    private fun checkPlayback(deadline: Boolean = false) {
        val loss = mediaLoss ?: return
        val phone = systemBusy()
        val signal = media.signal()
        val blocked = phone || signal.blocked
        if (!awaitingPlayback && !blocked && !focus.paused) {
            // Permanent losses don't receive GAIN. Observe subsequent video
            // starts/stops without requesting focus or resuming a paused mic.
            notifyMediaPlayback(signal.playing)
            return
        }
        when (focus.mediaDecision(signal.playing, blocked, deadline)) {
            MediaDecision.WAIT -> Unit
            MediaDecision.MIX -> {
                awaitingPlayback = false
                mainHandler.removeCallbacks(playbackDeadline)
                notifyMediaPlayback(true)
            }
            MediaDecision.PAUSE -> {
                val reason = if (loss == Change.LOSS) "audio_focus_loss" else "audio_focus_loss_transient"
                observeFocus(loss, reason, phone)
                stopPlaybackChecks()
            }
        }
    }

    private fun notifyMediaPlayback(playing: Boolean) {
        if (mediaPlaying == playing) return
        mediaPlaying = playing
        if (!isCallSessionActive) return
        TuoMengEventBridge.emitLifecycleEvent(
            type = if (playing) "mediaPlaybackBegan" else "mediaPlaybackEnded",
            reason = if (playing) "media_playback_active" else "media_playback_inactive",
            shouldResumeAudio = false,
        )
    }

    private fun stopPlaybackChecks() {
        mediaLoss = null
        awaitingPlayback = false
        mainHandler.removeCallbacks(playbackDeadline)
        media.stop()
        notifyMediaPlayback(false)
    }

    private fun handleAudioModeChanged(newMode: Int) {
        if (!isCallSessionActive) return
        val reason = when (newMode) {
            AudioManager.MODE_RINGTONE -> "audio_mode_ringtone"
            AudioManager.MODE_IN_CALL -> "audio_mode_in_call"
            else -> "audio_mode_restored"
        }
        // The callback may already be stale by the time it runs.
        val phone = systemBusy(newMode) || systemBusy()
        if (phone) {
            observeFocus(mediaLoss ?: Change.MODE, reason, true)
            stopPlaybackChecks()
        } else if (focus.paused && media.signal().blocked) {
            observeFocus(Change.LOSS, "audio_focus_loss", false)
        } else {
            observeFocus(Change.MODE, reason, false)
        }
    }

    private fun observeFocus(change: Change, reason: String, phone: Boolean = systemBusy()) {
        val event = focus.observe(change, phone) ?: return
        if (event.resume) {
            enterCommunicationMode()
            restoreRouteAfterInterruption()
        } else {
            releaseCommunicationMode()
        }
        val eventReason = when {
            event == Event.PHONE_START && reason != "audio_mode_in_call" &&
                reason != "audio_mode_ringtone" -> "system_phone_call"
            event == Event.PAUSE && change == Change.MODE ->
                if (focus.needsUserResume) "audio_focus_loss" else "audio_focus_loss_transient"
            else -> reason
        }
        TuoMengEventBridge.emitLifecycleEvent(
            type = event.type,
            reason = eventReason,
            shouldResumeAudio = event.resume,
            activeRoute = if (event.resume) getCurrentAudioOutputRoute() else null,
        )
    }

    private fun restoreRouteAfterInterruption() {
        val route = preferredRoute ?: return
        // A headset may have been connected while focus belonged to a call.
        if (route == ROUTE_SPEAKER &&
            getCurrentAudioOutputRoute() in setOf(ROUTE_BLUETOOTH, ROUTE_WIRED_HEADSET)
        ) {
            preferredRoute = null
            return
        }
        setAudioOutputRoute(route)
    }

    private fun notifyRouteChanged(
        reason: String,
        explicitRoute: String? = null,
        force: Boolean = false,
    ) {
        val route = explicitRoute ?: getCurrentAudioOutputRoute()
        if (isCallSessionActive && !focus.paused) {
            val currentId = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                runCatching { audioManager.communicationDevice?.id }.getOrNull()
            } else null
            // Some OEMs report the changed communication device before the
            // physical removal. Preserve the safety signal in that order too.
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && route != lastReportedRoute) {
                val available = runCatching { audioManager.availableCommunicationDevices }.getOrNull()
                for (kind in listOf(ROUTE_WIRED_HEADSET, ROUTE_BLUETOOTH)) {
                    if (available != null && available.none { mapDeviceTypeToRoute(it.type) == kind }) {
                        lostOutput(kind)
                    }
                }
            }
            selectedOutput.update(route, currentId)
        }
        if (!force && route == lastReportedRoute) return
        lastReportedRoute = route
        TuoMengEventBridge.emitLifecycleEvent(
            type = "audioRouteChanged",
            reason = reason,
            shouldResumeAudio = true,
            activeRoute = route,
        )
    }

    private fun hasBluetoothConnectPermission(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return true
        return ContextCompat.checkSelfPermission(
            appContext,
            Manifest.permission.BLUETOOTH_CONNECT,
        ) == PackageManager.PERMISSION_GRANTED
    }

    private fun resolveDeviceLabel(device: AudioDeviceInfo, route: String): String {
        val fallback = when (route) {
            ROUTE_SPEAKER -> "扬声器"
            ROUTE_EARPIECE -> "听筒"
            ROUTE_BLUETOOTH -> "蓝牙耳机"
            ROUTE_WIRED_HEADSET -> "有线耳机"
            else -> "默认音频设备"
        }
        if (route == ROUTE_SPEAKER || route == ROUTE_EARPIECE) {
            return fallback
        }
        if (route == ROUTE_BLUETOOTH && !hasBluetoothConnectPermission()) {
            return fallback
        }
        val productName = try {
            device.productName?.toString()?.trim()
        } catch (_: SecurityException) {
            null
        }
        return if (!productName.isNullOrEmpty()) productName else fallback
    }

    private fun resolveInputLabel(device: AudioDeviceInfo, route: String): String {
        val fallback = when (route) {
            ROUTE_BLUETOOTH -> "蓝牙麦克风"
            ROUTE_WIRED_HEADSET -> "有线耳机麦克风"
            else -> "机身麦克风"
        }
        if (route == ROUTE_BLUETOOTH && !hasBluetoothConnectPermission()) {
            return fallback
        }
        val productName = try {
            device.productName?.toString()?.trim()
        } catch (_: SecurityException) {
            null
        }
        return if (!productName.isNullOrEmpty() && device.type != AudioDeviceInfo.TYPE_BUILTIN_MIC) {
            productName
        } else {
            fallback
        }
    }

    private fun mapDeviceTypeToRoute(type: Int): String {
        return when (type) {
            AudioDeviceInfo.TYPE_BUILTIN_SPEAKER -> ROUTE_SPEAKER
            AudioDeviceInfo.TYPE_BUILTIN_EARPIECE -> ROUTE_EARPIECE
            AudioDeviceInfo.TYPE_WIRED_HEADSET,
            AudioDeviceInfo.TYPE_WIRED_HEADPHONES,
            AudioDeviceInfo.TYPE_USB_HEADSET,
            AudioDeviceInfo.TYPE_USB_DEVICE,
            -> ROUTE_WIRED_HEADSET

            AudioDeviceInfo.TYPE_BLUETOOTH_SCO,
            AudioDeviceInfo.TYPE_BLUETOOTH_A2DP,
            AudioDeviceInfo.TYPE_HEARING_AID,
            AudioDeviceInfo.TYPE_BLE_HEADSET,
            -> ROUTE_BLUETOOTH

            else -> ROUTE_UNKNOWN
        }
    }

    private fun mapInputDeviceRoute(type: Int): String {
        return when (type) {
            AudioDeviceInfo.TYPE_BUILTIN_MIC -> ROUTE_EARPIECE
            AudioDeviceInfo.TYPE_WIRED_HEADSET,
            AudioDeviceInfo.TYPE_USB_HEADSET,
            AudioDeviceInfo.TYPE_USB_DEVICE,
            -> ROUTE_WIRED_HEADSET

            AudioDeviceInfo.TYPE_BLUETOOTH_SCO,
            AudioDeviceInfo.TYPE_BLE_HEADSET,
            -> ROUTE_BLUETOOTH

            else -> ROUTE_UNKNOWN
        }
    }

    private fun isWiredHeadsetType(type: Int): Boolean {
        return type == AudioDeviceInfo.TYPE_WIRED_HEADSET ||
            type == AudioDeviceInfo.TYPE_WIRED_HEADPHONES ||
            type == AudioDeviceInfo.TYPE_USB_HEADSET ||
            type == AudioDeviceInfo.TYPE_USB_DEVICE
    }

    private fun isBluetoothDeviceType(type: Int): Boolean {
        return type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO ||
            type == AudioDeviceInfo.TYPE_BLUETOOTH_A2DP ||
            type == AudioDeviceInfo.TYPE_HEARING_AID ||
            type == AudioDeviceInfo.TYPE_BLE_HEADSET
    }

    private fun isExternalHeadsetOrBluetooth(device: AudioDeviceInfo): Boolean {
        return isWiredHeadsetType(device.type) || isBluetoothDeviceType(device.type)
    }

    private fun isRelevantCommunicationDevice(device: AudioDeviceInfo): Boolean {
        return isExternalHeadsetOrBluetooth(device) ||
            device.type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER ||
            device.type == AudioDeviceInfo.TYPE_BUILTIN_EARPIECE
    }

    companion object {
        private const val TAG = "TuoMengAudioController"

        const val ROUTE_EARPIECE = "earpiece"
        const val ROUTE_SPEAKER = "speaker"
        const val ROUTE_BLUETOOTH = "bluetooth"
        const val ROUTE_WIRED_HEADSET = "wiredHeadset"
        const val ROUTE_UNKNOWN = "unknown"

        private val VALID_OUTPUT_ROUTES = setOf(
            ROUTE_EARPIECE,
            ROUTE_SPEAKER,
            ROUTE_BLUETOOTH,
            ROUTE_WIRED_HEADSET,
        )

        @Volatile
        private var activeSharedInstance: TuoMengAudioController? = null

        fun stopSharedSession() {
            activeSharedInstance?.stopCallSession()
        }
    }
}
