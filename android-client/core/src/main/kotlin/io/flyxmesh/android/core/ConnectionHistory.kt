package io.flyxmesh.android.core

import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json

private val appDomains = mapOf(
    "淘宝" to listOf("taobao.com", "taobao.net", "taobao.org", "taobaocdn.com", "tbcdn.com", "tbcdn.cn", "tbcache.com", "tb.cn", "taotian.com", "tmall.com", "alicdn.com"),
    "饿了么" to listOf("ele.me", "ele.to", "eleme.cn", "eleme.io", "elemecdn.com", "elemecdn.cn", "elenet.me", "fengniaojipei.net", "doservice.com")
)

class ConnectionSearch(query: String) {
    private val terms = query.lowercase().split(Regex("""[\s\p{Z}]+""")).filter(String::isNotBlank).distinct()
    val isEmpty get() = terms.isEmpty()

    fun matches(record: ConnectionRecord): Boolean = with(record) {
        if (isEmpty) return true
        val text = buildList {
            addAll(listOfNotNull(endpoint, destinationIP, network, route, owner, error,
                rule?.type, rule?.value, rule?.target, action?.title, action?.name))
            addAll(chain)
            if (action == RuleAction.REJECT) add("拦截")
        }.joinToString(" ").lowercase()
        terms.all { term ->
            val domains = appDomains[term]
            if (domains == null) term in text
            else {
                val name = host.lowercase().trimEnd('.')
                owner?.contains(term, true) == true || domains.any { name == it || name.endsWith(".$it") }
            }
        }
    }
}

fun ConnectionRecord.matchesDestination(query: String) = ConnectionSearch(query).matches(this)

val ConnectionRecord.endpoint: String get() = when {
    port <= 0 -> host
    ':' in host -> "[$host]:$port"
    else -> "$host:$port"
}

// Prepare only the HTTP(S) origin for review. A user starts the diagnostic separately.
val ConnectionRecord.webTraceTarget: String? get() {
    val address = canonicalHost(host)
    if (!network.equals("tcp", true) || !validHost(address)) return null
    val authority = if (':' in address) "[$address]" else address
    return when (port) {
        80 -> "http://$authority"
        443 -> "https://$authority"
        8080 -> "http://$authority:8080"
        8443 -> "https://$authority:8443"
        else -> null
    }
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
