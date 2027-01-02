package io.github.minecraftzb.tuomeng

import android.Manifest
import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.media.AudioAttributes
import android.media.AudioManager
import android.media.MediaDataSource
import android.media.MediaPlayer
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.PowerManager
import android.provider.Settings
import android.util.Log
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * 《托梦》Android 主入口 Activity，统一挂载平台原生 MethodChannel / EventChannel：
 * - 麦克风权限检查、请求、永久拒绝识别与跳系统设置页恢复；
 * - 语音通话前台服务启停与锁屏/后台保活；
 * - 通信音频焦点、来电打断监听与蓝牙/有线/听筒/扬声器切换；
 * - Deep Link（tuomeng://join）邀请链接捕获；
 * - 已验签 APK 的 FileProvider 系统覆盖安装拉起。
 */
class MainActivity : FlutterActivity() {

    private lateinit var audioController: TuoMengAudioController
    private lateinit var apkInstaller: TuoMengApkInstaller
    private var network: TuoMengNetwork? = null
    private var chatSave: ChatSave? = null
    private var chatClipboard: TuoMengChatClipboard? = null
    private var screenShare: TuoMengScreenShare? = null

    private var methodChannel: MethodChannel? = null
    private var eventChannel: EventChannel? = null
    private var pendingMicPermissionResult: MethodChannel.Result? = null
    private var pendingDeepLink: String? = null
    private var channelCue: MediaPlayer? = null
    private var resumed = false
    private var resumeGeneration = 0
    private val sessionCleanup = CallSessionCleanup()

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        captureDeepLinkFromIntent(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        captureDeepLinkFromIntent(intent)
    }

    override fun onResume() {
        super.onResume()
        resumed = true
        val generation = ++resumeGeneration
        if (::audioController.isInitialized) {
            audioController.recheckCallMode()
            if (audioController.isCallSessionActive) TuoMengVoiceService.refresh(this)
        }
        val ready = {
            if (resumed && generation == resumeGeneration) {
                TuoMengEventBridge.emitLifecycleEvent(
                    type = "appResumed",
                    reason = "activity_resumed",
                )
            }
        }
        network?.resumed(ready) ?: ready()
    }

    override fun onPause() {
        resumed = false
        super.onPause()
    }

    override fun onStop() {
        super.onStop()
        TuoMengEventBridge.emitLifecycleEvent(
            type = "appEnteredBackground",
            reason = "activity_stopped",
        )
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        audioController = TuoMengAudioController(applicationContext) { speaking ->
            volumeControlStream = if (speaking) AudioManager.STREAM_VOICE_CALL
                else AudioManager.USE_DEFAULT_STREAM_TYPE
        }
        audioController.startMonitoring()
        sessionCleanup.attach()
        apkInstaller = TuoMengApkInstaller(this)

        val messenger = flutterEngine.dartExecutor.binaryMessenger
        screenShare = TuoMengScreenShare(this, messenger)
        network = TuoMengNetwork(applicationContext, messenger)
        chatClipboard = TuoMengChatClipboard(applicationContext, messenger)
        chatSave = ChatSave(this, messenger)
        eventChannel = EventChannel(messenger, EVENT_CHANNEL_NAME).apply {
            setStreamHandler(TuoMengEventBridge)
        }
        methodChannel = MethodChannel(messenger, METHOD_CHANNEL_NAME).apply {
            setMethodCallHandler(::handleMethodCall)
        }
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        stopEngineCall()
        chatSave?.close()
        chatSave = null
        chatClipboard?.close()
        chatClipboard = null
        network?.close()
        network = null
        if (::apkInstaller.isInitialized) apkInstaller.cancelPendingInstall()
        channelCue?.release()
        channelCue = null
        methodChannel?.setMethodCallHandler(null)
        methodChannel = null
        eventChannel?.setStreamHandler(null)
        eventChannel = null
        if (::audioController.isInitialized) {
            audioController.stopMonitoring()
        }
        pendingMicPermissionResult?.success(evaluateMicrophonePermissionState())
        pendingMicPermissionResult = null
        super.cleanUpFlutterEngine(flutterEngine)
    }

    override fun onDestroy() {
        stopEngineCall()
        super.onDestroy()
    }

    private fun stopEngineCall() {
        ++resumeGeneration
        screenShare?.close()
        screenShare = null
        sessionCleanup.close(
            stopAudio = { if (::audioController.isInitialized) audioController.stopCallSession() },
            stopService = { TuoMengVoiceService.stop(this) },
        )
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (screenShare?.onActivityResult(requestCode, resultCode, data) == true) return
        if (requestCode == ChatSave.REQUEST) {
            chatSave?.selected(if (resultCode == RESULT_OK) data?.data else null)
            return
        }
        if (requestCode == TuoMengApkInstaller.REQUEST_INSTALL_PERMISSION) {
            if (::apkInstaller.isInitialized) apkInstaller.onPermissionResult()
            return
        }
        super.onActivityResult(requestCode, resultCode, data)
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (screenShare?.onRecordPermission(requestCode, grantResults) == true) return
        when (requestCode) {
            REQ_RECORD_AUDIO -> {
                val pending = pendingMicPermissionResult
                pendingMicPermissionResult = null
                val granted = grantResults.isNotEmpty() &&
                    grantResults[0] == PackageManager.PERMISSION_GRANTED
                val state = if (granted) {
                    "granted"
                } else if (ActivityCompat.shouldShowRequestPermissionRationale(
                        this,
                        Manifest.permission.RECORD_AUDIO,
                    )
                ) {
                    "denied"
                } else {
                    "permanentlyDenied"
                }
                if (granted && resumed && audioController.isCallSessionActive) {
                    TuoMengVoiceService.refresh(this)
                }
                pending?.success(state)
            }

            REQ_AUX_PERMISSIONS -> {
                // 通知 / 蓝牙连接为可选增强权限，授权结果不阻断通话。
                if (::audioController.isInitialized) {
                    if (audioController.isCallSessionActive) TuoMengVoiceService.refresh(this)
                    TuoMengEventBridge.emitLifecycleEvent(
                        type = "audioRouteChanged",
                        reason = "auxiliary_permission_updated",
                        activeRoute = audioController.getCurrentAudioOutputRoute(),
                    )
                }
            }
        }
    }

    private fun handleMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "moveCallToBackground" -> result.success(resumed && moveTaskToBack(true))
            "batteryUnrestricted" -> result.success(
                getSystemService(PowerManager::class.java)?.isIgnoringBatteryOptimizations(packageName),
            )
            "openBackgroundSettings" -> {
                val opened = try {
                    startActivity(Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS))
                    true
                } catch (_: RuntimeException) {
                    openAppSettingsPage()
                }
                result.success(opened)
            }

            "playChannelSound" -> {
                playChannelSound(call.arguments as? ByteArray)
                result.success(null)
            }

            "checkMicrophonePermission" -> {
                result.success(evaluateMicrophonePermissionState())
            }

            "requestMicrophonePermission" -> {
                handleRequestMicrophonePermission(result)
            }

            "openAppSettings" -> {
                result.success(openAppSettingsPage())
            }

            "startCallBackgroundSession" -> {
                val roomName = call.argument<String>("roomName")?.trim().orEmpty()
                val statusText = call.argument<String>("statusText")?.trim().orEmpty()
                val isMuted = call.argument<Boolean>("isMuted") ?: false
                val isDeafened = call.argument<Boolean>("isDeafened") ?: false
                val memberCount = call.argument<Int>("memberCount") ?: 1

                audioController.startCallSession(allowFocus = resumed)

                val started = TuoMengVoiceService.startOrUpdate(
                    context = this,
                    allowStart = resumed,
                    roomName = roomName,
                    statusText = statusText,
                    isMuted = isMuted,
                    isDeafened = isDeafened,
                    memberCount = memberCount,
                )
                if (resumed) maybeRequestAuxiliaryCallPermissions()
                result.success(started)
            }

            "resumeCallAudio" -> {
                // Only a visible, user-initiated action may retry after permanent loss.
                result.success(resumed && hasWindowFocus() && audioController.resumeCallAudio())
            }

            "updateCallBackgroundSession" -> {
                val roomName = call.argument<String>("roomName")?.trim().orEmpty()
                val statusText = call.argument<String>("statusText")?.trim().orEmpty()
                val isMuted = call.argument<Boolean>("isMuted") ?: false
                val isDeafened = call.argument<Boolean>("isDeafened") ?: false
                val memberCount = call.argument<Int>("memberCount") ?: 1

                val updated = TuoMengVoiceService.startOrUpdate(
                    context = this,
                    allowStart = resumed && audioController.isCallSessionActive,
                    roomName = roomName,
                    statusText = statusText,
                    isMuted = isMuted,
                    isDeafened = isDeafened,
                    memberCount = memberCount,
                )
                result.success(updated)
            }

            "stopCallBackgroundSession" -> {
                TuoMengVoiceService.stop(this)
                audioController.stopCallSession()
                result.success(true)
            }

            "isBackgroundCallActive" -> {
                result.success(TuoMengVoiceService.isRunning)
            }

            "listAudioDevices" -> {
                result.success(audioController.listAudioDevices())
            }

            "getCurrentAudioOutputRoute" -> {
                result.success(audioController.getCurrentAudioOutputRoute())
            }

            "setAudioOutputRoute" -> {
                val route = call.argument<String>("route").orEmpty()
                if (route == TuoMengAudioController.ROUTE_BLUETOOTH) {
                    maybeRequestBluetoothPermissionOnce()
                }
                result.success(audioController.setAudioOutputRoute(route))
            }

            "selectAudioOutputDevice" -> {
                val deviceId = call.argument<String>("deviceId").orEmpty()
                result.success(audioController.selectAudioOutputDevice(deviceId))
            }

            "isUpdateOnWifi" -> {
                // Voice routing can bind this process to a different network
                // from the system default. Never infer Wi-Fi from a VPN alone.
                val wifi = runCatching {
                    val cm = getSystemService(ConnectivityManager::class.java)
                        ?: return@runCatching false
                    val route = cm.boundNetworkForProcess ?: cm.activeNetwork
                        ?: return@runCatching false
                    val caps = cm.getNetworkCapabilities(route) ?: return@runCatching false
                    caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) &&
                        !caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR)
                }.getOrDefault(false)
                result.success(wifi)
            }

            "updateFreeBytes" -> result.success(filesDir.usableSpace)
            "mention" -> result.success(TuoMengMentions.show(this))

            "prepareApk" -> {
                val apkPath = call.argument<String>("apkPath")
                apkInstaller.prepareVerifiedApk(apkPath) { result.success(it) }
            }

            "installApk" -> {
                val apkPath = call.argument<String>("apkPath")
                apkInstaller.installVerifiedApk(apkPath) { result.success(it) }
            }

            "openExternalUrl" -> {
                val url = call.argument<String>("url")
                result.success(openExternalHttpUrl(url))
            }

            "getInitialDeepLink" -> {
                result.success(pendingDeepLink)
            }

            "consumePendingDeepLink" -> {
                val link = pendingDeepLink
                pendingDeepLink = null
                result.success(link)
            }

            else -> result.notImplemented()
        }
    }

    // Playback only. Do not request focus, change communication mode or
    // restart the microphone when another participant joins the room.
    private fun playChannelSound(wave: ByteArray?) {
        if (wave == null || wave.isEmpty()) return
        channelCue?.release()
        val player = MediaPlayer()
        channelCue = player
        fun release() {
            if (channelCue === player) {
                channelCue = null
                player.release()
            }
        }
        try {
            val usage = if (TuoMengVoiceService.isRunning) {
                AudioAttributes.USAGE_VOICE_COMMUNICATION
            } else {
                AudioAttributes.USAGE_ASSISTANCE_SONIFICATION
            }
            player.setAudioAttributes(AudioAttributes.Builder()
                .setUsage(usage)
                .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                .build())
            player.setDataSource(object : MediaDataSource() {
                override fun getSize(): Long = wave.size.toLong()
                override fun close() {}
                override fun readAt(position: Long, buffer: ByteArray, offset: Int, size: Int): Int {
                    if (position < 0 || position >= wave.size) return -1
                    val start = position.toInt()
                    val count = minOf(size, wave.size - start)
                    wave.copyInto(buffer, offset, start, start + count)
                    return count
                }
            })
            player.setOnPreparedListener {
                if (channelCue === player) {
                    try { it.start() } catch (_: IllegalStateException) { release() }
                }
            }
            player.setOnCompletionListener { release() }
            player.setOnErrorListener { _, _, _ -> release(); true }
            player.prepareAsync()
        } catch (_: Exception) {
            release()
        }
    }

    private fun permissionPrefs() =
        getSharedPreferences(PREFS_PERMISSIONS, Context.MODE_PRIVATE)

    private fun evaluateMicrophonePermissionState(): String {
        if (ContextCompat.checkSelfPermission(this, Manifest.permission.RECORD_AUDIO) ==
            PackageManager.PERMISSION_GRANTED
        ) {
            return "granted"
        }
        val askedBefore = permissionPrefs().getBoolean(KEY_MIC_REQUESTED, false)
        if (!askedBefore) {
            return "denied"
        }
        return if (ActivityCompat.shouldShowRequestPermissionRationale(
                this,
                Manifest.permission.RECORD_AUDIO,
            )
        ) {
            "denied"
        } else {
            "permanentlyDenied"
        }
    }

    private fun handleRequestMicrophonePermission(result: MethodChannel.Result) {
        if (ContextCompat.checkSelfPermission(this, Manifest.permission.RECORD_AUDIO) ==
            PackageManager.PERMISSION_GRANTED
        ) {
            result.success("granted")
            return
        }

        // 防止重复并发请求挂起旧 Future
        pendingMicPermissionResult?.success("denied")
        pendingMicPermissionResult = result

        permissionPrefs().edit().putBoolean(KEY_MIC_REQUESTED, true).apply()
        ActivityCompat.requestPermissions(
            this,
            arrayOf(Manifest.permission.RECORD_AUDIO),
            REQ_RECORD_AUDIO,
        )
    }

    private fun maybeRequestAuxiliaryCallPermissions() {
        val toRequest = mutableListOf<String>()
        val prefs = permissionPrefs()
        val editor = prefs.edit()
        var dirty = false

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            ContextCompat.checkSelfPermission(this, Manifest.permission.POST_NOTIFICATIONS) !=
            PackageManager.PERMISSION_GRANTED &&
            !prefs.getBoolean(KEY_NOTIF_REQUESTED, false)
        ) {
            toRequest.add(Manifest.permission.POST_NOTIFICATIONS)
            editor.putBoolean(KEY_NOTIF_REQUESTED, true)
            dirty = true
        }

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
            ContextCompat.checkSelfPermission(this, Manifest.permission.BLUETOOTH_CONNECT) !=
            PackageManager.PERMISSION_GRANTED &&
            !prefs.getBoolean(KEY_BT_REQUESTED, false)
        ) {
            toRequest.add(Manifest.permission.BLUETOOTH_CONNECT)
            editor.putBoolean(KEY_BT_REQUESTED, true)
            dirty = true
        }

        if (dirty) {
            editor.apply()
        }
        if (toRequest.isNotEmpty() && pendingMicPermissionResult == null) {
            ActivityCompat.requestPermissions(this, toRequest.toTypedArray(), REQ_AUX_PERMISSIONS)
        }
    }

    private fun maybeRequestBluetoothPermissionOnce() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return
        if (ContextCompat.checkSelfPermission(this, Manifest.permission.BLUETOOTH_CONNECT) ==
            PackageManager.PERMISSION_GRANTED
        ) {
            return
        }
        val prefs = permissionPrefs()
        if (prefs.getBoolean(KEY_BT_REQUESTED, false) || pendingMicPermissionResult != null) {
            return
        }
        prefs.edit().putBoolean(KEY_BT_REQUESTED, true).apply()
        ActivityCompat.requestPermissions(
            this,
            arrayOf(Manifest.permission.BLUETOOTH_CONNECT),
            REQ_AUX_PERMISSIONS,
        )
    }

    private fun openAppSettingsPage(): Boolean {
        val intent = Intent(
            Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
            Uri.fromParts("package", packageName, null),
        ).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        return try {
            startActivity(intent)
            true
        } catch (e: RuntimeException) {
            Log.w(TAG, "Failed to open app settings", e)
            false
        }
    }

    private fun openExternalHttpUrl(rawUrl: String?): Boolean {
        val trimmed = rawUrl?.trim().orEmpty()
        if (trimmed.isEmpty()) return false
        val uri = try {
            Uri.parse(trimmed)
        } catch (_: RuntimeException) {
            return false
        }
        val scheme = uri.scheme?.lowercase()
        if (scheme != "http" && scheme != "https") {
            return false
        }
        val intent = Intent(Intent.ACTION_VIEW, uri).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        return try {
            startActivity(intent)
            true
        } catch (e: ActivityNotFoundException) {
            Log.w(TAG, "No activity available for external URL", e)
            false
        } catch (e: RuntimeException) {
            Log.w(TAG, "Failed to open external URL", e)
            false
        }
    }

    private fun captureDeepLinkFromIntent(intent: Intent?) {
        if (intent?.action != Intent.ACTION_VIEW) return
        val data = intent.data ?: return
        if (data.scheme.equals("tuomeng", ignoreCase = true) &&
            data.host.equals("join", ignoreCase = true)
        ) {
            pendingDeepLink = data.toString()
        }
    }

    companion object {
        private const val TAG = "TuoMengMainActivity"
        private const val METHOD_CHANNEL_NAME = "io.github.minecraftzb.tuomeng/platform"
        private const val EVENT_CHANNEL_NAME = "io.github.minecraftzb.tuomeng/platform_events"

        private const val PREFS_PERMISSIONS = "tuomeng_permission_state"
        private const val KEY_MIC_REQUESTED = "mic_permission_requested"
        private const val KEY_NOTIF_REQUESTED = "notif_permission_requested"
        private const val KEY_BT_REQUESTED = "bt_permission_requested"

        private const val REQ_RECORD_AUDIO = 41101
        private const val REQ_AUX_PERMISSIONS = 41102
    }
}
