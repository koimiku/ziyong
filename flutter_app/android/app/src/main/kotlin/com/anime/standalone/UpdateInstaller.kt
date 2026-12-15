package com.anime.standalone

import android.app.Activity
import android.content.Intent
import android.content.pm.PackageInfo
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.provider.Settings
import androidx.core.content.FileProvider
import io.flutter.plugin.common.MethodChannel
import java.io.File
import kotlin.concurrent.thread

class UpdateFileProvider : FileProvider()

class UpdateInstaller(private val activity: Activity) {
    private val manager get() = activity.packageManager

    fun allowed(): Boolean = Build.VERSION.SDK_INT < Build.VERSION_CODES.O ||
        manager.canRequestPackageInstalls()

    @Suppress("DEPRECATION")
    private fun signers(info: PackageInfo): Set<String> {
        val signatures = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            info.signingInfo?.apkContentsSigners
        } else info.signatures
        return signatures.orEmpty().map { it.toCharsString() }.toSet()
    }

    @Suppress("DEPRECATION")
    private fun validUpdate(apk: File, version: String): Boolean {
        val flags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            PackageManager.GET_SIGNING_CERTIFICATES
        } else PackageManager.GET_SIGNATURES
        val installed = manager.getPackageInfo(activity.packageName, flags)
        val candidate = manager.getPackageArchiveInfo(apk.absolutePath, flags) ?: return false
        val newer = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            candidate.longVersionCode > installed.longVersionCode
        } else candidate.versionCode > installed.versionCode
        val trusted = signers(installed)
        return newer && candidate.packageName == activity.packageName &&
            candidate.versionName == version && trusted.isNotEmpty() && signers(candidate) == trusted
    }

    fun install(version: String, result: MethodChannel.Result) {
        // The caller cannot supply a path or URI. Only the app's private update is shared.
        val apk = File(activity.cacheDir, "updates/app-release.apk")
        thread(name = "verify-app-update") {
            val valid = runCatching { apk.isFile && validUpdate(apk, version) }.getOrDefault(false)
            activity.runOnUiThread {
                if (activity.isFinishing || activity.isDestroyed || !activity.hasWindowFocus()) {
                    result.error("inactive", "请返回应用并点击继续安装", null)
                    return@runOnUiThread
                }
                if (!valid) {
                    result.error("invalid", "安装包的签名、包名或版本不匹配，请重新下载", null)
                    return@runOnUiThread
                }
                try {
                    if (!allowed()) {
                        activity.startActivity(Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                            Uri.parse("package:" + activity.packageName)))
                        result.success(false)
                    } else {
                        val uri = FileProvider.getUriForFile(activity, activity.packageName + ".updates", apk)
                        activity.startActivity(Intent(Intent.ACTION_VIEW).apply {
                            setDataAndType(uri, "application/vnd.android.package-archive")
                            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                        })
                        result.success(true)
                    }
                } catch (_: Exception) {
                    result.error("installer", "无法打开系统安装界面，请检查安装权限", null)
                }
            }
        }
    }
}
