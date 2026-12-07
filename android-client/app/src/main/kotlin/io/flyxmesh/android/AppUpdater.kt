package io.flyxmesh.android

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.provider.Settings
import androidx.core.content.FileProvider
import io.flyxmesh.android.core.AppUpdateInfo
import io.flyxmesh.android.core.UpdateManifestParser
import java.io.File
import java.io.FileOutputStream
import java.net.HttpURLConnection
import java.net.URL
import java.security.MessageDigest

enum class UpdatePhase {
    IDLE, CHECKING, AVAILABLE, UP_TO_DATE, DOWNLOADING, VERIFYING, READY, ERROR
}

data class AppUpdateState(
    val phase: UpdatePhase = UpdatePhase.IDLE,
    val info: AppUpdateInfo? = null,
    val downloadedBytes: Long = 0L,
    val totalBytes: Long = 0L,
    val apkPath: String? = null,
    val error: String? = null,
    val dismissed: Boolean = false
)

internal object AppUpdater {
    private const val MAX_APK_BYTES = 350L * 1024L * 1024L

    fun checkForUpdates(): AppUpdateInfo? {
        val manifestUrl = BuildConfig.UPDATE_MANIFEST_URL
        val manifestBody = runCatching { fetchText(manifestUrl) }.getOrNull()
        if (manifestBody != null) {
            UpdateManifestParser.parseAndroidManifest(manifestBody, BuildConfig.HAS_FLYX_CORE, BuildConfig.FLYX_ABI, manifestUrl)
                ?.let { return it }
        }
        val releasesBody = fetchText(UpdateManifestParser.DEFAULT_RELEASES_API)
        return UpdateManifestParser.parseGitHubAndroidReleases(releasesBody, BuildConfig.HAS_FLYX_CORE, BuildConfig.FLYX_ABI)
    }

    fun isUpdateAvailable(info: AppUpdateInfo): Boolean =
        UpdateManifestParser.isNewer(BuildConfig.VERSION_NAME, BuildConfig.VERSION_CODE, info.version, info.versionCode)

    fun downloadAndVerify(context: Context, info: AppUpdateInfo, onProgress: (Long, Long) -> Unit): File {
        val downloadUrl = info.downloadUrl ?: error("未找到匹配当前设备的 APK 安装包")
        if (!UpdateManifestParser.isTrustedDownloadUrl(downloadUrl, BuildConfig.UPDATE_MANIFEST_URL)) {
            error("安装包下载地址不受信任")
        }
        val updatesDir = File(context.cacheDir, "updates").apply {
            if (exists()) listFiles()?.forEach { it.delete() }
            mkdirs()
        }
        val safeName = (info.assetName ?: "FlyxMesh-${info.version}.apk").replace(Regex("[^A-Za-z0-9._-]"), "_")
        val tempFile = File(updatesDir, "$safeName.part")
        val targetFile = File(updatesDir, safeName)

        val connection = openConnection(downloadUrl, connectTimeoutMs = 15_000, readTimeoutMs = 60_000)
        try {
            val code = connection.responseCode
            if (code !in 200..299) error("下载失败（HTTP $code）")
            val total = connection.contentLengthLong.takeIf { it > 0 } ?: info.size
            if (total > MAX_APK_BYTES) error("安装包大小超出安全限制")

            val digest = MessageDigest.getInstance("SHA-256")
            var downloaded = 0L
            var lastEmit = 0L
            connection.inputStream.use { input ->
                FileOutputStream(tempFile).use { output ->
                    val buffer = ByteArray(64 * 1024)
                    while (true) {
                        val read = input.read(buffer)
                        if (read <= 0) break
                        downloaded += read
                        if (downloaded > MAX_APK_BYTES) error("安装包大小超出安全限制")
                        output.write(buffer, 0, read)
                        digest.update(buffer, 0, read)
                        val now = System.currentTimeMillis()
                        if (now - lastEmit >= 120L) {
                            onProgress(downloaded, total)
                            lastEmit = now
                        }
                    }
                    output.fd.sync()
                }
            }
            onProgress(downloaded, total.coerceAtLeast(downloaded))
            val actualSha = digest.digest().joinToString("") { "%02x".format(it) }
            val expectedSha = info.sha256
            if (!expectedSha.isNullOrBlank() && !actualSha.equals(expectedSha, ignoreCase = true)) {
                tempFile.delete()
                error("安装包 SHA-256 校验失败，已中止安装")
            }
            if (targetFile.exists()) targetFile.delete()
            if (!tempFile.renameTo(targetFile)) {
                tempFile.copyTo(targetFile, overwrite = true)
                tempFile.delete()
            }
            return targetFile
        } finally {
            connection.disconnect()
        }
    }

    /** Returns true if system installer was launched, false if user was redirected to allow unknown app installs. */
    fun launchInstaller(context: Context, apkFile: File): Boolean {
        if (!context.packageManager.canRequestPackageInstalls()) {
            val intent = Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, Uri.parse("package:${context.packageName}"))
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            context.startActivity(intent)
            return false
        }
        val uri = FileProvider.getUriForFile(context, "${context.packageName}.fileprovider", apkFile)
        val intent = Intent(Intent.ACTION_VIEW)
            .setDataAndType(uri, "application/vnd.android.package-archive")
            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
        context.startActivity(intent)
        return true
    }

    fun openReleasePage(context: Context, url: String) {
        val intent = Intent(Intent.ACTION_VIEW, Uri.parse(url)).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        context.startActivity(intent)
    }

    private fun fetchText(rawUrl: String): String {
        val connection = openConnection(rawUrl, connectTimeoutMs = 10_000, readTimeoutMs = 15_000)
        try {
            val code = connection.responseCode
            if (code !in 200..299) error("检查更新失败（HTTP $code）")
            return connection.inputStream.bufferedReader().use { it.readText() }
        } finally {
            connection.disconnect()
        }
    }

    private fun openConnection(rawUrl: String, connectTimeoutMs: Int, readTimeoutMs: Int): HttpURLConnection {
        var current = rawUrl
        repeat(6) {
            val conn = (URL(current).openConnection() as HttpURLConnection).apply {
                instanceFollowRedirects = false
                connectTimeout = connectTimeoutMs
                readTimeout = readTimeoutMs
                setRequestProperty("User-Agent", "FlyxMesh-Android/${BuildConfig.VERSION_NAME}")
                setRequestProperty("Accept", "application/vnd.github+json, application/json, */*")
            }
            val code = conn.responseCode
            if (code in 300..399) {
                val next = conn.getHeaderField("Location")
                conn.disconnect()
                if (next.isNullOrBlank()) error("无效的重定向地址")
                current = URL(URL(current), next).toString()
            } else {
                return conn
            }
        }
        error("重定向次数过多")
    }
}
