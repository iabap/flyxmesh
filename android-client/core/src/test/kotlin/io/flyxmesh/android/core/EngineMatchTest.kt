package io.flyxmesh.android.core

import org.junit.Assert.*
import org.junit.Test

class EngineMatchTest {
    @Test fun countsUseOnlyTheActiveSourceAndVisibleNodes() {
        val feed = SubscriptionFeed("a", "A", kind = "clash", excludeKeywords = listOf("隐藏"))
        val node = ProxyProfile("n", "东京", "one.test", 1080, protocolName = "socks", feed = "a", source = "clash")
        val other = ProxyProfile("m", "手动", "two.test", 443)
        val config = AppConfig(activeFeedID = "a", feeds = listOf(feed),
            profiles = listOf(node, node.copy(id = "h", name = "隐藏"), other))
        assertFalse(config.canStartRuntime)
        val choices = config.matchingEngines()
        assertFalse(ProxyEngine.HTTPS in choices)
        assertEquals(1, choices[ProxyEngine.MIHOMO])
        assertEquals(1, choices[ProxyEngine.SINGBOX])
        assertTrue(config.copy(mode = RoutingMode.DIRECT).canStartRuntime)
        assertTrue(config.activateFeed(null).canStartRuntime)
        assertTrue(config.copy(engine = ProxyEngine.SINGBOX).canStartRuntime)
        assertTrue(config.copy(engine = ProxyEngine.MIHOMO, profiles = listOf(other)).matchingEngines().isEmpty())
    }

    @Test fun directPoliciesDoNotNeedProxies() {
        listOf(PolicyGroup("自动", GroupKind.SELECTOR, members = listOf("DIRECT")),
            PolicyGroup("本机", GroupKind.DIRECT)).forEach { group ->
            val feed = SubscriptionFeed("a", "A", kind = "clash", groups = listOf(group))
            assertTrue(AppConfig(engine = ProxyEngine.MIHOMO, activeFeedID = "a", feeds = listOf(feed)).canStartRuntime)
        }
        assertFalse(AppConfig().canStartRuntime)
        assertTrue(AppConfig(mode = RoutingMode.DIRECT).canStartRuntime)
    }
}
