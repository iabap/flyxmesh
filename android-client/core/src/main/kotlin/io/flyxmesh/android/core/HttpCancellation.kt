package io.flyxmesh.android.core

import java.net.HttpURLConnection
import java.util.concurrent.CancellationException
import java.util.concurrent.Executor

/** One request may have several HTTP streams (including parallel subscription formats).
 * The caller owns this handle only until the download is handed off for local validation. */
class HttpCancellation {
    private val connections = mutableSetOf<HttpURLConnection>()
    @Volatile private var cancelled = false

    fun ensureActive() {
        if (cancelled) throw CancellationException("已取消下载")
    }

    @Synchronized
    fun register(connection: HttpURLConnection) {
        ensureActive()
        connections.add(connection)
    }

    @Synchronized
    fun release(connection: HttpURLConnection) {
        connections.remove(connection)
    }

    // disconnect() can block in Android's network stack. Do not call it on the UI thread.
    fun cancel(executor: Executor) {
        val pending = synchronized(this) {
            if (cancelled) return
            cancelled = true
            connections.toList().also { connections.clear() }
        }
        pending.forEach { connection -> executor.execute { runCatching { connection.disconnect() } } }
    }
}
