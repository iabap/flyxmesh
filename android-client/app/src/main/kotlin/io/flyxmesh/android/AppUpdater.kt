package io.flyxmesh.android

import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.provider.Settings
import androidx.core.content.FileProvider
import androidx.core.net.toUri
import io.flyxmesh.android.core.AppUpdateInfo
import io.flyxmesh.android.core.HttpCancellation
import io.flyxmesh.android.core.UpdateFailure
import io.flyxmesh.android.core.UpdateManifestParser
import io.flyxmesh.android.core.UpdatePackage
import io.flyxmesh.android.core.readLimited
import java.io.File
import java.net.HttpURLConnection
import java.net.URL

enum class UpdatePhase {
    IDLE, CHECKING, AVAILABLE, UP_TO_DATE, DOWNLOADING, VERIFYING, READY, ERROR, DOWNLOAD_FAILED
}

data class AppUpdateState(
    val phase: UpdatePhase = UpdatePhase.IDLE,
    val info: AppUpdateInfo? = null,
    val downloadedBytes: Long = 0L,
    val totalBytes: Long = 0L,
    val apkPath: String? = null,
    val error: String? = null,
    val dismissed: Boolean = false,
    val olderManifest: Boolean = false,
    val checkedAt: Long = 0
) {
    val inProgress get() = phase == UpdatePhase.CHECKING || phase == UpdatePhase.DOWNLOADING || phase == UpdatePhase.VERIFYING
    val hasUpdate get() = info != null && phase != UpdatePhase.IDLE && phase != UpdatePhase.CHECKING &&
        phase != UpdatePhase.UP_TO_DATE && phase != UpdatePhase.ERROR
}

internal object AppUpdater {
    private const val MAX_METADATA_BYTES = 4 * 1024 * 1024

    fun checkForUpdates(transfer: HttpCancellation): AppUpdateState {
        if (!UpdateManifestParser.isValidVersion(BuildConfig.VERSION_NAME)) {
            throw UpdateFailure("无法识别已安装的版本，请查看发布页")
        }
        val manifestUrl = BuildConfig.UPDATE_MANIFEST_URL
        val manifestBody = runCatching { fetchText(manifestUrl, transfer) }.getOrNull()
        transfer.ensureActive()
        var older = false
        val info = UpdateManifestParser.resolveAndroidUpdate(
            manifestBody, BuildConfig.HAS_FLYX_CORE, BuildConfig.FLYX_ABI, manifestUrl, onStale = { older = true }
        ) { fetchText(UpdateManifestParser.DEFAULT_RELEASES_API, transfer) }
        transfer.ensureActive()
        if (info == null) throw UpdateFailure("未找到有效的 Android 版本信息，请稍后重试或查看发布页")
        val newer = UpdateManifestParser.isNewer(BuildConfig.VERSION_NAME, BuildConfig.VERSION_CODE, info.version, info.versionCode)
        if (older && !newer) throw UpdateFailure("仅获取到旧清单，暂时无法确认最新版本")
        return AppUpdateState(
            phase = if (newer) UpdatePhase.AVAILABLE else UpdatePhase.UP_TO_DATE,
            info = info, totalBytes = info.size, olderManifest = older, checkedAt = System.currentTimeMillis()
        )
    }

    fun downloadAndVerify(
        context: Context, info: AppUpdateInfo, transfer: HttpCancellation, onProgress: (Long, Long, Boolean) -> Unit
    ): File {
        UpdatePackage.blockedReason(info, BuildConfig.VERSION_CODE)?.let { throw UpdateFailure(it) }
        val url = info.downloadUrl ?: throw UpdateFailure("缺少 APK 下载地址")
        val directory = File(context.cacheDir, "updates")
        // Do not invalidate an installer intent or a second download still in progress.
        val cutoff = System.currentTimeMillis() - 24 * 60 * 60 * 1000L
        directory.listFiles()?.forEach {
            if (it.isFile && it.extension in setOf("apk", "part") && it.lastModified() < cutoff) it.delete()
        }
        return request(url, BuildConfig.UPDATE_MANIFEST_URL, transfer, download = true) { connection ->
            connection.inputStream.use { input ->
                UpdatePackage.receive(directory, info, input, connection.contentLengthLong, transfer, onProgress) { file ->
                    verifyArchive(context, info, file)
                }
            }
        }
    }

    @Suppress("DEPRECATION")
    private fun verifyArchive(context: Context, info: AppUpdateInfo, file: File) {
        val manager = context.packageManager
        val flags = if (Build.VERSION.SDK_INT >= 28) PackageManager.GET_SIGNING_CERTIFICATES else PackageManager.GET_SIGNATURES
        val archive = manager.getPackageArchiveInfo(file.absolutePath, flags)
            ?: throw UpdateFailure("无法读取安装包，请在发布页确认系统要求")
        val code = if (Build.VERSION.SDK_INT >= 28) archive.longVersionCode else archive.versionCode.toLong()
        val version = archive.versionName.orEmpty()
        if (archive.packageName != context.packageName ||
            !UpdateManifestParser.isValidVersion(version) ||
            UpdateManifestParser.compareVersion(version, info.version) != 0 ||
            (info.versionCode?.toLong()?.let { code != it } == true) ||
            code < BuildConfig.VERSION_CODE || code > Int.MAX_VALUE ||
            !UpdateManifestParser.isNewer(BuildConfig.VERSION_NAME, BuildConfig.VERSION_CODE, version, code.toInt())
        ) throw UpdateFailure("安装包的应用标识或版本不匹配，请重新检查更新")

        val installed = manager.getPackageInfo(context.packageName, flags)
        val compatible = if (Build.VERSION.SDK_INT >= 28) {
            val old = installed.signingInfo?.apkContentsSigners.orEmpty().toSet()
            val next = archive.signingInfo
            val signers = next?.apkContentsSigners.orEmpty().toSet()
            old.isNotEmpty() && (old == signers || (old.size == 1 && signers.size == 1 &&
                next?.signingCertificateHistory.orEmpty().contains(old.first())))
        } else {
            val old = installed.signatures.orEmpty().toSet()
            old.isNotEmpty() && old == archive.signatures.orEmpty().toSet()
        }
        if (!compatible) throw UpdateFailure("签名与当前应用不匹配，无法覆盖安装。请使用原安装来源的更新。")
    }

    /** Returns true if system installer was launched, false if user was redirected to allow unknown app installs. */
    fun launchInstaller(context: Context, apkFile: File): Boolean {
        if (!context.packageManager.canRequestPackageInstalls()) {
            val intent = Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, "package:${context.packageName}".toUri())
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

    fun openReleasePage(context: Context, url: String): Boolean {
        val target = url.takeIf { UpdateManifestParser.isTrustedDownloadUrl(it, BuildConfig.UPDATE_MANIFEST_URL) }
            ?: UpdateManifestParser.DEFAULT_RELEASES_PAGE
        return runCatching {
            context.startActivity(Intent(Intent.ACTION_VIEW, target.toUri()).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        }.isSuccess
    }

    private fun fetchText(url: String, transfer: HttpCancellation): String =
        request(url, url, transfer, download = false) { connection ->
            if (connection.contentLengthLong > MAX_METADATA_BYTES) throw UpdateFailure("版本信息过大，请查看发布页")
            connection.inputStream.use { it.readLimited(MAX_METADATA_BYTES, transfer).decodeToString() }
        }

    private fun <T> request(
        url: String, trustedOrigin: String, transfer: HttpCancellation, download: Boolean,
        receive: (HttpURLConnection) -> T
    ): T {
        var current = url
        repeat(6) {
            transfer.ensureActive()
            if (!UpdateManifestParser.isTrustedDownloadUrl(current, trustedOrigin)) {
                throw UpdateFailure("已拦截不受信任的更新地址")
            }
            val connection = (URL(current).openConnection() as HttpURLConnection).apply {
                instanceFollowRedirects = false
                useCaches = false
                connectTimeout = if (download) 15_000 else 10_000
                readTimeout = if (download) 60_000 else 15_000
                setRequestProperty("User-Agent", "FlyxMesh-Android/${BuildConfig.VERSION_NAME}")
                setRequestProperty("Accept", if (download) "application/octet-stream" else "application/vnd.github+json, application/json")
                if (download) setRequestProperty("Accept-Encoding", "identity")
            }
            try {
                transfer.register(connection)
                val code = connection.responseCode
                if (code == 200) return receive(connection)
                if (code !in setOf(301, 302, 303, 307, 308)) {
                    val action = if (download) "下载失败" else "检查更新失败"
                    throw UpdateFailure("$action（HTTP $code）")
                }
                val next = connection.getHeaderField("Location")
                if (next.isNullOrBlank()) throw UpdateFailure("更新地址无效，请查看发布页")
                current = URL(URL(current), next).toString()
            } finally {
                transfer.release(connection)
                runCatching { connection.disconnect() }
            }
        }
        throw UpdateFailure("更新地址重定向过多，请查看发布页")
    }
}
