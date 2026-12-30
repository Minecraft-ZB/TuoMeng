package io.github.minecraftzb.tuomeng

import android.content.ActivityNotFoundException
import android.content.Context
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
class TuoMengApkInstaller(private val context: Context) {

    fun installVerifiedApk(apkPath: String?): Map<String, Any?> {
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

        if (!isInsideAppPrivateStorage(canonicalFile)) {
            return failure("出于安全限制，仅允许安装已验签并保存在应用私有目录中的 APK")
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
            openUnknownSourcesSettings()
            return mapOf(
                "launched" to false,
                "needsInstallPermission" to true,
                "message" to "请先在系统设置中允许《托梦》安装应用更新，开启后返回重试",
            )
        }

        val stagedFile = try {
            ensureFileProviderAccessible(canonicalFile)
        } catch (e: IOException) {
            Log.e(TAG, "Failed to stage APK into FileProvider directory", e)
            return failure("准备系统安装文件失败，请检查存储空间后重试")
        }

        val authority = "${context.packageName}.fileprovider"
        val contentUri = try {
            FileProvider.getUriForFile(context, authority, stagedFile)
        } catch (e: IllegalArgumentException) {
            Log.e(TAG, "FileProvider rejected staged APK path", e)
            return failure("生成安全安装 URI 失败，请重试更新")
        }

        val installIntent = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(contentUri, APK_MIME_TYPE)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }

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

    private fun openUnknownSourcesSettings() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val intent = Intent(
            Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
            Uri.parse("package:${context.packageName}"),
        ).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        try {
            context.startActivity(intent)
        } catch (e: RuntimeException) {
            Log.w(TAG, "Failed to open unknown app sources settings", e)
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

    private fun isInsideAppPrivateStorage(file: File): Boolean {
        val allowedRoots = listOfNotNull(
            context.filesDir,
            context.cacheDir,
            context.getExternalFilesDir(null),
            context.externalCacheDir,
            context.getDir("flutter", Context.MODE_PRIVATE),
        )
        val filePath = file.path
        return allowedRoots.any { root ->
            val rootPath = try {
                root.canonicalPath
            } catch (_: IOException) {
                return@any false
            }
            filePath == rootPath || filePath.startsWith("$rootPath${File.separator}")
        }
    }

    private fun ensureFileProviderAccessible(canonicalFile: File): File {
        val directExposedDirs = listOfNotNull(
            File(context.cacheDir, "updates"),
            File(context.filesDir, "updates"),
            File(context.filesDir, "profiles"),
            context.getExternalFilesDir(null)?.let { File(it, "updates") },
            context.externalCacheDir?.let { File(it, "updates") },
        )

        val alreadyExposed = directExposedDirs.any { dir ->
            val dirPath = try {
                dir.canonicalPath
            } catch (_: IOException) {
                return@any false
            }
            canonicalFile.path.startsWith("$dirPath${File.separator}")
        }
        if (alreadyExposed) {
            return canonicalFile
        }

        val stagingDir = File(context.cacheDir, "updates")
        if (!stagingDir.exists() && !stagingDir.mkdirs()) {
            throw IOException("Cannot create cache updates staging directory")
        }
        val stagedFile = File(stagingDir, "tuomeng_verified_update.apk")
        canonicalFile.copyTo(stagedFile, overwrite = true)
        return stagedFile
    }

    private fun failure(message: String): Map<String, Any?> {
        return mapOf(
            "launched" to false,
            "needsInstallPermission" to false,
            "message" to message,
        )
    }

    companion object {
        private const val TAG = "TuoMengApkInstaller"
        private const val APK_MIME_TYPE = "application/vnd.android.package-archive"
    }
}
