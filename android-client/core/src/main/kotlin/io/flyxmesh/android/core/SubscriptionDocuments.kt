package io.flyxmesh.android.core

import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.util.UUID

/**
 * Online variants share one immutable revision. Only the atomic config
 * update publishes it. An older config never resolves to a newer document.
 * Writers are serialized by FlyxState, including periodic background sync.
 */
class SubscriptionDocuments(private val root: File) {
    private val safeID = Regex("[A-Za-z0-9_-]{1,128}")
    private val revisionID = Regex("[a-fA-F0-9]{8}(?:-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12}")

    private fun directory(id: String): File {
        require(safeID.matches(id)) { "订阅存储标识无效" }
        return File(root, id)
    }

    fun file(feed: SubscriptionFeed, format: SubscriptionFormat): File {
        val folder = directory(feed.id)
        val revision = feed.bodyRevision ?: return File(folder, format.key)
        require(revisionID.matches(revision)) { "订阅缓存版本无效" }
        return File(File(folder, "rev-$revision"), format.key)
    }

    fun contains(feed: SubscriptionFeed, format: SubscriptionFormat): Boolean =
        file(feed, format).let { it.isFile && it.length() > 0 }

    fun publish(download: SubscriptionImport, save: (SubscriptionImport) -> AppConfig): AppConfig {
        require(!download.feed.url.isNullOrBlank() && download.bodies.isNotEmpty()) { "无可保存的订阅内容" }
        val folder = directory(download.feed.id)
        val revision = UUID.randomUUID().toString()
        val staged = download.copy(feed = download.feed.copy(bodyRevision = revision))
        val next = File(folder, "rev-$revision")
        check(next.mkdirs()) { "无法创建订阅目录" }
        var published = false
        try {
            for ((format, body) in staged.bodies) {
                val bytes = body.encodeToByteArray()
                require(bytes.size <= format.limit) { "订阅文件过大" }
                val destination = file(staged.feed, format)
                try {
                    FileOutputStream(destination).use { stream ->
                        stream.write(bytes)
                        stream.fd.sync()
                    }
                } catch (_: IOException) {
                    error("无法保存 ${format.label} 订阅，请检查可用空间")
                }
            }
            val saved = save(staged)
            check(saved.feeds.any { it.id == staged.feed.id && it.bodyRevision == revision }) {
                "订阅未更新，已保留上次配置"
            }
            published = true
            // A previous process may have stopped between writing documents
            // and replacing config.json. Reclaim only our own revisions.
            runCatching {
                for (entry in folder.listFiles().orEmpty()) {
                    if (entry.name.startsWith("rev-") && revisionID.matches(entry.name.removePrefix("rev-")) && entry != next) {
                        entry.deleteRecursively()
                    }
                }
                for (format in SubscriptionFormat.entries) {
                    for (suffix in listOf("", ".bak", ".new")) File(folder, format.key + suffix).delete()
                }
            }
            return saved
        } finally {
            if (!published) next.deleteRecursively()
        }
    }
}
