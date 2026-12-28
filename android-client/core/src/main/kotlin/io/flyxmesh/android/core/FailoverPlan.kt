package io.flyxmesh.android.core

import java.util.concurrent.ExecutorService

// Use the same source, filters and protocol preferences as manual node selection.
class FailoverPlan(private val source: AppConfig) {
    private val active = source.activeProfile
    val candidates = if (source.mode == RoutingMode.DIRECT || active == null || source.activeGroups.isNotEmpty() || source.delayTarget == null) {
        emptyList()
    } else source.activeProfiles.asSequence().filterNot { it.id == active.id }.distinctBy { it.id }.take(8).toList()

    val description: String get() = when {
        source.mode == RoutingMode.DIRECT -> "直连模式下暂停探测"
        source.activeGroups.isNotEmpty() -> "当前订阅使用策略组，保留组内选择"
        source.delayTarget == null -> "请在订阅页设置有效的公网测速地址"
        active == null -> "选择可用节点后才能探测"
        candidates.isEmpty() -> "当前来源还没有可用的备用节点"
        else -> "连接后每分钟检查当前节点。连续失败 2 次后，从同一来源的 ${candidates.size} 个备用节点中选择延迟最低的可用节点。"
    }

    val enabled get() = source.autoFailover && candidates.isNotEmpty()

    // Check the same named outbound twice. The normal listener could route the
    // probe URL directly or to a different node, even with a dead primary.
    fun select(pool: ExecutorService, current: () -> Boolean, probe: (ProxyProfile) -> Int?): ProxyProfile? {
        if (!enabled || active == null) return null
        fun delay(node: ProxyProfile): Int? = try {
            probe(node)?.takeIf { it > 0 }
        } catch (interrupted: InterruptedException) {
            throw interrupted
        } catch (_: Exception) {
            null
        }
        repeat(2) {
            if (!current() || delay(active) != null) return null
        }
        if (!current()) return null
        val tests = candidates.map { node -> pool.submit<Int?> { if (current()) delay(node) else null } }
        val best = candidates.zip(tests).mapNotNull { (node, result) -> result.get()?.let { node to it } }
            .minByOrNull { it.second }?.first
        return best?.takeIf { current() }
    }

    // Called inside the settings write lock. An intervening edit, including
    // toggling failover off and on again, invalidates this probe run.
    fun updateIfCurrent(latest: AppConfig, winner: ProxyProfile): AppConfig? =
        if (enabled && latest === source && winner in candidates) source.copy(active = winner.id) else null
}

// A one-node diagnostic listener must not inherit routing rules or user
// exceptions from the normal proxy. RuleEngine still protects local networks.
fun AppConfig.httpsDiagnostic(profile: ProxyProfile) = copy(
    engine = ProxyEngine.HTTPS, mode = RoutingMode.GLOBAL, activeFeedID = null, active = profile.id,
    profiles = listOf(profile.copy(feed = "")), feeds = emptyList(), groupSelections = emptyMap(),
    customRules = emptyList(), settings = settings.copy(proxyBypass = "")
)
