package io.flyxmesh.android.core

import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json

fun ConnectionRecord.matchesDestination(query: String): Boolean {
    val suffixes = when (query) {
        "淘宝" -> listOf("taobao.com", "taobao.net", "taobao.org", "taobaocdn.com", "tbcdn.com", "tbcdn.cn", "tbcache.com", "tb.cn", "taotian.com", "tmall.com", "alicdn.com")
        "饿了么" -> listOf("ele.me", "ele.to", "eleme.cn", "eleme.io", "elemecdn.com", "elemecdn.cn", "elenet.me", "fengniaojipei.net", "doservice.com")
        else -> emptyList()
    }
    val name = host.lowercase().trimEnd('.')
    return query.isEmpty() || owner?.contains(query, true) == true || if (suffixes.isNotEmpty()) {
        suffixes.any { name == it || name.endsWith(".$it") }
    } else {
        listOfNotNull(endpoint, destinationIP, route, error, rule?.type, rule?.value, action?.title).any { it.contains(query, true) }
    }
}

val ConnectionRecord.endpoint: String get() = when {
    port <= 0 -> host
    ':' in host -> "[$host]:$port"
    else -> "$host:$port"
}

// Clash controllers only report live connections. Keep a bounded, session-local
// history so returning from another app doesn't lose a recently closed socket.
class ConnectionHistory {
    private var previous = emptyList<ConnectionRecord>()
    fun update(live: List<ConnectionRecord>, now: Long): List<ConnectionRecord> {
        val open = live.mapTo(mutableSetOf()) { it.id }
        val closed = previous.filterNot { it.id in open }.map { if (it.endedAt == null) it.copy(endedAt = now) else it }
        previous = (live + closed).sortedByDescending { it.startedAt }.take(150)
        return previous
    }
}

@Serializable
private data class Dispatch(val id: String, val host: String, val port: Int, val network: String,
                            val start: Long, val outbound: String)

fun xrayConnections(json: String): List<ConnectionRecord> =
    Json.decodeFromString<List<Dispatch>>(json).map { event ->
        val action = when (event.outbound) {
            "direct" -> RuleAction.DIRECT
            "reject" -> RuleAction.REJECT
            else -> RuleAction.PROXY
        }
        ConnectionRecord(event.id, event.host, event.network, route = event.outbound, startedAt = event.start,
            port = event.port, action = action, dispatchOnly = true)
    }
