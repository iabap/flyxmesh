package io.flyxmesh.android.core

import java.io.File
import java.io.IOException
import java.io.InputStream
import java.security.MessageDigest

/** User-facing messages only. Transport failures can include signed URLs. */
class UpdateFailure(message: String) : IOException(message)

/** Hand an APK to the installer only after digest, length and package metadata all match. */
object UpdatePackage {
    const val MAX_BYTES = 350L * 1024L * 1024L
    private val checksum = Regex("[0-9a-fA-F]{64}")

    fun blockedReason(info: AppUpdateInfo, currentCode: Int): String? = when {
        info.versionCode != null && info.versionCode < currentCode ->
            "发布包的构建号低于已安装版本，无法覆盖安装。"
        info.downloadUrl == null -> "没有适合当前版本的安装包，请查看发布页。"
        info.size !in 0..MAX_BYTES -> "安装包大小异常，已暂停下载。"
        info.sha256 == null || !checksum.matches(info.sha256) ->
            "发布页未提供有效的 SHA-256 校验值，暂不支持应用内安装。"
        else -> null
    }

    fun receive(
        directory: File,
        info: AppUpdateInfo,
        input: InputStream,
        contentLength: Long,
        transfer: HttpCancellation,
        onProgress: (downloaded: Long, total: Long, verifying: Boolean) -> Unit,
        verifyArchive: (File) -> Unit
    ): File {
        transfer.ensureActive()
        val expected = info.sha256?.takeIf(checksum::matches) ?: throw UpdateFailure("缺少 SHA-256 校验值")
        if (info.size !in 0..MAX_BYTES || contentLength > MAX_BYTES) throw UpdateFailure("安装包超过大小限制")
        if (contentLength == 0L || (info.size > 0 && contentLength > 0 && info.size != contentLength)) {
            throw UpdateFailure("安装包大小与发布信息不符，请重新检查更新")
        }
        val total = contentLength.takeIf { it > 0 } ?: info.size
        if (!directory.isDirectory && !directory.mkdirs()) throw UpdateFailure("无法创建更新目录，请检查剩余空间")
        val partial = File.createTempFile("flyx-", ".part", directory)
        // The path must never depend on a remote asset name. Each attempt owns exactly one file.
        val target = File(directory, partial.nameWithoutExtension + ".apk")
        var complete = false
        try {
            val digest = MessageDigest.getInstance("SHA-256")
            val buffer = ByteArray(64 * 1024)
            var downloaded = 0L
            var lastEmit = 0L
            onProgress(0, total, false)
            partial.outputStream().use { output ->
                while (true) {
                    transfer.ensureActive()
                    val read = input.read(buffer)
                    if (read < 0) break
                    transfer.ensureActive()
                    downloaded += read
                    if (downloaded > MAX_BYTES || (total > 0 && downloaded > total)) {
                        throw UpdateFailure("安装包超出预期大小，请重新检查更新")
                    }
                    output.write(buffer, 0, read)
                    digest.update(buffer, 0, read)
                    val now = System.nanoTime()
                    if (now - lastEmit >= 120_000_000L) {
                        onProgress(downloaded, total, false)
                        lastEmit = now
                    }
                }
                transfer.ensureActive()
                if (downloaded == 0L || (total > 0 && downloaded != total)) {
                    throw UpdateFailure("安装包下载不完整，请重试")
                }
                onProgress(downloaded, downloaded, true)
                output.fd.sync()
            }
            transfer.ensureActive()
            val actual = digest.digest().joinToString("") { "%02x".format(it) }
            if (!actual.equals(expected, ignoreCase = true)) {
                throw UpdateFailure("SHA-256 校验失败，已删除本次下载的安装包")
            }
            if (target.exists() || !partial.renameTo(target)) throw UpdateFailure("无法保存下载，请检查剩余空间")
            try {
                transfer.ensureActive()
                verifyArchive(target)
                transfer.ensureActive()
                complete = true
                return target
            } finally {
                if (!complete) target.delete()
            }
        } finally {
            if (!complete) partial.delete()
        }
    }
}
