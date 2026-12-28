package io.flyxmesh.android.core

import java.net.SocketTimeoutException
import java.text.Normalizer
import java.util.concurrent.TimeoutException

private fun favoriteScope(engine: ProxyEngine, feed: String) = "${engine.name}:${feed.length}:$feed:"

fun ProxyProfile.favoriteKey(engine: ProxyEngine) = favoriteScope(engine, feed) + id

fun remapNodeFavorites(keys: Set<String>, feed: String, replacements: Map<String, String>): Set<String> {
    if (keys.isEmpty() || replacements.isEmpty()) return keys
    val prefixes = ProxyEngine.entries.map { favoriteScope(it, feed) }
    return keys.mapTo(linkedSetOf()) { key ->
        val prefix = prefixes.firstOrNull { key.startsWith(it) } ?: return@mapTo key
        replacements[key.substring(prefix.length)]?.let { prefix + it } ?: key
    }
}

// Native cores can return an error string instead of a Java timeout exception.
fun Throwable.isProbeTimeout(): Boolean = generateSequence(this) { it.cause }.take(8).any { error ->
    if (error is SocketTimeoutException || error is TimeoutException) return@any true
    val text = error.message?.lowercase() ?: return@any false
    !text.startsWith("无法设置") && ("超时" in text || "timeout" in text || "timed out" in text ||
        "time out" in text || "deadline exceeded" in text)
}

// Display actionable hints without exposing URLs or credentials from a native error.
fun Throwable.probeHint(): String {
    val text = message.orEmpty().lowercase()
    return when {
        isProbeTimeout() -> "连接超时。可换一个测试地址，或稍后重试。"
        this is java.net.UnknownHostException || "no such host" in text -> "无法解析域名，请检查 DNS 和服务器地址。"
        this is javax.net.ssl.SSLException || "certificate" in text || "x509" in text -> "TLS 校验失败，请检查证书、SNI 和系统时间。"
        "407" in text || "authentication" in text -> "代理认证失败，请检查节点凭据。"
        "http 204" in text -> "测速地址未返回 HTTP 204。请检查是否需要登录网络，或更换测速地址。"
        "依赖中转" in text -> "此节点依赖中转。请先连接对应订阅，再测试延迟。"
        "中转" in text -> "中转线路不可用。请检查策略组选择和节点过滤设置。"
        "节点已变化" in text -> "节点已经更新，请重新检测。"
        this is java.net.ConnectException || "connection refused" in text -> "无法连接服务器，请检查地址和端口。"
        else -> "未能测得延迟，可在「检测」中排查连通性。"
    }
}

enum class NodeFilter(val label: String) {
    ALL("全部状态"), OK("可用"), IDLE("未测速"), TIMEOUT("超时"), FAILED("失败");

    companion object {
        fun status(delay: Result<Int>?): NodeFilter = when {
            delay == null -> IDLE
            delay.isSuccess -> OK
            delay.exceptionOrNull()?.isProbeTimeout() == true -> TIMEOUT
            else -> FAILED
        }
    }
}

data class NodeMatches(
    val nodes: List<ProxyProfile>,
    val groups: List<Pair<PolicyGroup, List<String>>>,
    val ungrouped: List<ProxyProfile>,
    val favoriteCount: Int,
    val counts: Map<NodeFilter, Int>
)

// Built from the complete active source so that filtering or sorting cannot
// change ordinals. Record only fields that are safe to expose in a search.
class NodeSearchIndex internal constructor(nodes: List<ProxyProfile>, labels: NodeLabels) {
    private val fields = nodes.associate { node ->
        val protocol = node.protocolName.ifBlank { "https" }
        val text = "${labels.title(node)} $protocol ${node.lineType} ${node.host}:${node.port} ${node.upstreamIP}"
        node.id to normalizedNodeText(text)
    }

    internal operator fun get(node: ProxyProfile): String = fields[node.id].orEmpty()
}

private val separators = Regex("""[\s\p{Z}]+""")
private fun normalizedNodeText(value: String) = Normalizer.normalize(value.lowercase(), Normalizer.Form.NFC)

// Keep the same filtered leaf set for the list, the count and batch tests.
// Group names are searchable together with a member's public fields.
class NodeSearch(query: String) {
    private val terms = if (query.isBlank()) emptyList()
        else normalizedNodeText(query).split(separators).filter(String::isNotEmpty)

    internal fun matches(index: NodeSearchIndex, node: ProxyProfile): Boolean =
        terms.isEmpty() || terms.all(index[node]::contains)

    fun filter(
        nodes: List<ProxyProfile>, groups: List<PolicyGroup>, lookup: Map<String, ProxyProfile>,
        delays: Map<String, Result<Int>>, favorites: Set<String>, favoritesOnly: Boolean,
        filter: NodeFilter, sorted: Boolean, addedNames: Set<String>? = null, index: NodeSearchIndex? = null,
        sortSnapshot: Map<String, Result<Int>> = delays
    ): NodeMatches {
        val eligible = if (favoritesOnly || addedNames != null) nodes.filter {
            (!favoritesOnly || it.id in favorites) && (addedNames == null || it.name in addedNames)
        } else nodes
        val fields = if (terms.isEmpty()) null else index ?: NodeSearchIndex(nodes, NodeLabels(nodes))
        val states = HashMap<String, NodeFilter>()
        val needStates = groups.isNotEmpty() || filter != NodeFilter.ALL
        val direct = hashSetOf<String>()
        val viaGroup = hashSetOf<String>()
        val counts = mutableMapOf(NodeFilter.ALL to 0)
        fun count(state: NodeFilter) {
            counts[state] = (counts[state] ?: 0) + 1
            counts[NodeFilter.ALL] = counts.getValue(NodeFilter.ALL) + 1
        }
        for (node in eligible) {
            val state = NodeFilter.status(delays[node.id])
            if (needStates) states[node.id] = state
            if (fields == null || matches(fields, node)) {
                if (fields != null) direct += node.id
                count(state)
            }
        }
        val includeGroups = !favoritesOnly && addedNames == null && filter == NodeFilter.ALL
        fun latency(node: ProxyProfile?) = node?.id?.let { sortSnapshot[it]?.getOrNull() } ?: Int.MAX_VALUE
        val grouped = HashSet<String>()
        val visible = groups.mapNotNull { group ->
            val remaining = if (fields == null) emptyList() else terms.filterNot(normalizedNodeText(group.name)::contains)
            val members = group.members.filter member@{ name ->
                val node = lookup[name]
                if (node == null) {
                    includeGroups && (remaining.isEmpty() || remaining.all(normalizedNodeText(name)::contains))
                } else {
                    val state = states[node.id] ?: return@member false
                    if (fields != null && node.id !in direct) {
                        if (remaining.size == terms.size || !remaining.all(fields[node]::contains)) return@member false
                        if (viaGroup.add(node.id)) count(state)
                    }
                    grouped += node.id
                    filter == NodeFilter.ALL || state == filter
                }
            }
            if (members.isEmpty() && !(includeGroups && group.members.isEmpty() && remaining.isEmpty())) null
            else group to if (sorted) members.sortedBy { latency(lookup[it]) } else members
        }
        val result = if (fields == null && filter == NodeFilter.ALL) eligible else eligible.filter {
            (fields == null || it.id in direct || it.id in viaGroup) && (filter == NodeFilter.ALL || states[it.id] == filter)
        }
        val ordered = if (sorted) result.sortedBy(::latency) else result
        val ungrouped = if (grouped.isEmpty()) ordered else ordered.filterNot { it.id in grouped }
        return NodeMatches(ordered, visible, ungrouped, favorites.size, counts)
    }
}
