package io.github.minecraftzb.tuomeng

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.provider.Settings
import android.util.Log
import androidx.core.content.FileProvider
import java.io.File
import java.io.IOException

/**
 * 已验签 APK 的系统覆盖安装拉起器（遵守 Android 系统确认流程，不做静默安装）。
 *
 * 安全边界：
 * 1. 仅允许安装位于本应用私有存储目录下的 .apk 文件（防路径穿越与外部篡改目录）；
 * 2. 校验 APK 解析出的 packageName 必须等于当前应用 ID（io.github.minecraftzb.tuomeng）；
 * 3. Android 8+ 先检查 REQUEST_INSTALL_PACKAGES 授权，未授权时引导跳转系统授权设置页；
 * 4. 通过作用域受限的 FileProvider 生成 content:// URI 并拉起 ACTION_VIEW 系统安装器。
 */
class TuoMengApkInstaller(private val context: Activity) {

    // 只接续本次用户点击。Activity 销毁时丢弃，普通切回前台不会触发安装。
    private data class PendingInstall(
        val file: File,
        val size: Long,
        val modified: Long,
        val reply: (Map<String, Any?>) -> Unit,
    )

    private var pending: PendingInstall? = null

    fun prepareVerifiedApk(apkPath: String?, reply: (Map<String, Any?>) -> Unit) {
        if (pending != null) {
            return reply(failure("正在等待安装授权，请先返回《托梦》"))
        }
        prepareInstall(apkPath, reply, preflight = true)?.let(reply)
    }

    fun installVerifiedApk(apkPath: String?, reply: (Map<String, Any?>) -> Unit) {
        // The only code that may launch the system installer runs after Dart
        // re-verifies the file and confirms that the original call has ended.
        prepareInstall(apkPath, null, preflight = false)?.let(reply)
    }

    fun onPermissionResult() {
        val request = pending ?: return
        pending = null
        val file = request.file
        if (file.length() != request.size || file.lastModified() != request.modified) {
            return request.reply(failure("等待授权时安装包已变化，请重新更新"))
        }
        // 系统设置页的返回值因机型而异，重新读取权限。拒绝时不要再次打开设置。
        prepareInstall(file.path, null, preflight = true)?.let(request.reply)
    }

    fun cancelPendingInstall() {
        val request = pending ?: return
        pending = null
        request.reply(failure("更新已暂停，请重新点击更新"))
    }

    private fun prepareInstall(
        apkPath: String?,
        permissionReply: ((Map<String, Any?>) -> Unit)?,
        preflight: Boolean,
    ): Map<String, Any?>? {
        if (!preflight && TuoMengVoiceService.isRunning) {
            return failure("正在通话，请离开语音后再更新")
        }
        val rawPath = apkPath?.trim().orEmpty()
        if (rawPath.isEmpty()) {
            return failure("缺少已校验的 APK 安装包路径")
        }

        val sourceFile = File(rawPath)
        val canonicalFile = try {
            sourceFile.canonicalFile
        } catch (e: IOException) {
            Log.w(TAG, "Failed to resolve canonical APK path", e)
            return failure("APK 路径无效，无法读取安装文件")
        }

        if (!canonicalFile.isFile || canonicalFile.length() <= 0L) {
            return failure("未找到有效的 APK 安装文件")
        }

        if (!canonicalFile.name.endsWith(".apk", ignoreCase = true)) {
            return failure("更新文件格式无效（仅允许 .apk 安装包）")
        }

        if (!isInUpdateDirectory(canonicalFile)) {
            return failure("仅允许安装保存在应用私有更新目录中的 APK")
        }

        val archivePackageName = readApkPackageName(canonicalFile)
        if (archivePackageName == null) {
            return failure("APK 文件已损坏或无法解析，已取消安装")
        }
        if (archivePackageName != context.packageName) {
            return failure("安装包应用标识与《托梦》不匹配，已拒绝覆盖安装")
        }

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
            !context.packageManager.canRequestPackageInstalls()
        ) {
            if (permissionReply != null) {
                pending = PendingInstall(
                    canonicalFile, canonicalFile.length(), canonicalFile.lastModified(), permissionReply,
                )
                if (openUnknownSourcesSettings()) return null
                pending = null
                return failure("无法打开系统授权页，请在设置中允许《托梦》安装未知应用后重试")
            }
            return mapOf(
                "launched" to false,
                "needsInstallPermission" to true,
                "message" to "未获得安装权限，已取消更新。可在系统设置中允许《托梦》安装未知应用后重试",
            )
        }

        val authority = "${context.packageName}.fileprovider"
        val contentUri = try {
            FileProvider.getUriForFile(context, authority, canonicalFile)
        } catch (e: IllegalArgumentException) {
            Log.e(TAG, "FileProvider rejected APK path", e)
            return failure("生成安全安装 URI 失败，请重试更新")
        }

        val installIntent = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(contentUri, APK_MIME_TYPE)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        if (preflight) return mapOf("ready" to true)

        return try {
            context.startActivity(installIntent)
            mapOf(
                "launched" to true,
                "needsInstallPermission" to false,
                "message" to "已唤起系统安装器，请在系统界面确认覆盖升级",
            )
        } catch (e: ActivityNotFoundException) {
            Log.e(TAG, "No package installer activity found", e)
            failure("当前设备未找到可用的系统应用安装器")
        } catch (e: SecurityException) {
            Log.e(TAG, "SecurityException launching package installer", e)
            failure("系统拒绝启动安装器，请检查安装未知应用权限后重试")
        } catch (e: RuntimeException) {
            Log.e(TAG, "Unexpected error launching package installer", e)
            failure("启动系统安装器失败，请稍后重试")
        }
    }

    @Suppress("DEPRECATION") // FlutterActivity uses Activity.onActivityResult.
    private fun openUnknownSourcesSettings(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return false
        val intent = Intent(
            Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
            Uri.parse("package:${context.packageName}"),
        )
        return try {
            context.startActivityForResult(intent, REQUEST_INSTALL_PERMISSION)
            true
        } catch (e: RuntimeException) {
            Log.w(TAG, "Failed to open unknown app sources settings", e)
            false
        }
    }

    private fun readApkPackageName(apkFile: File): String? {
        return try {
            val info = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                context.packageManager.getPackageArchiveInfo(
                    apkFile.absolutePath,
                    PackageManager.PackageInfoFlags.of(0),
                )
            } else {
                @Suppress("DEPRECATION")
                context.packageManager.getPackageArchiveInfo(apkFile.absolutePath, 0)
            }
            info?.packageName
        } catch (e: RuntimeException) {
            Log.w(TAG, "Failed to inspect APK archive metadata", e)
            null
        }
    }

    private fun isInUpdateDirectory(file: File): Boolean {
        // AndroidPlatformBridge 使用 files/profiles/<profileId>/updates/。
        // 直接授权这一份已验签文件，不复制到公共下载目录，也无需存储权限。
        val directory = file.parentFile ?: return false
        if (directory.name != "updates") return false
        val parent = directory.parentFile ?: return false
        return try {
            val files = context.filesDir.canonicalFile
            parent == files || parent == context.cacheDir.canonicalFile ||
                parent.parentFile == File(files, "profiles")
        } catch (_: IOException) {
            false
        }
    }

    private fun failure(message: String): Map<String, Any?> {
        return mapOf(
            "launched" to false,
            "needsInstallPermission" to false,
            "message" to message,
        )
    }

    companion object {
        const val REQUEST_INSTALL_PERMISSION = 41103
        private const val TAG = "TuoMengApkInstaller"
        private const val APK_MIME_TYPE = "application/vnd.android.package-archive"
    }
}
