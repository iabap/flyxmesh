package io.flyxmesh.android.core

import org.junit.Assert.*
import org.junit.Test

class NodeLabelsTest {
    @Test fun preparedIndexDoesNotLeakCredentialsOrMixGroupTerms() {
        val a = ProxyProfile("a", "Cafe\u0301 东京", "edge.test", 443,
            username = "no-user", password = "no-password", protocolName = "")
        val b = a.copy(id = "b")
        val cfg = AppConfig(profiles = listOf(a, b))
        val groups = listOf("视频", "默认", "视频备用").map {
            PolicyGroup(it, GroupKind.SELECTOR, members = listOf(a.name, "DIRECT"))
        }
        fun find(query: String) = NodeSearch(query).filter(cfg.activeProfiles, groups, cfg.nodesByName,
            emptyMap(), emptySet(), false, NodeFilter.ALL, false, index = cfg.nodeSearchIndex)
        assertEquals(listOf(b), find("Café HTTPS #2").ungrouped)
        val result = find("视频 东京 #1")
        assertEquals(listOf("视频", "视频备用"), result.groups.map { it.first.name })
        assertEquals(listOf(a), result.nodes)
        assertEquals(mapOf(NodeFilter.ALL to 1, NodeFilter.IDLE to 1), result.counts)
        assertTrue(find("视频 默认").nodes.isEmpty())
        assertEquals(listOf("DIRECT"), find("direct 默认").groups.single().second)
        for (secret in listOf("no-user", "no-password")) assertTrue(find(secret).nodes.isEmpty())
    }

    @Test fun namesAreScopedBeforeFavoritesSortingAndFiltering() {
        val first = ProxyProfile("a", "东京", "edge.example.test", 443)
        val second = first.copy(id = "b", port = 9443)
        val third = second.copy(id = "c", password = "PRIVATE")
        val unique = first.copy(id = "d", name = "大阪")
        val hidden = unique.copy(id = "e", feed = "other")
        val cfg = AppConfig(active = "c", profiles = listOf(first, unique, second, third, hidden))
        val labels = cfg.nodeLabels
        assertEquals(listOf("东京 #1", "大阪", "东京 #2", "东京 #3"), cfg.activeProfiles.map(labels::title))
        val choice = QuickNodeSelection(cfg, "c", setOf(second.favoriteKey(cfg.engine)), emptyMap())
        assertEquals(listOf("c", "b", "a", "d"), choice.nodes.map { it.id })
        assertEquals(listOf(second), choice.matching("东京 #2"))
        assertTrue(choice.matching("PRIVATE").isEmpty())
        val results = NodeSearch("#3").filter(cfg.activeProfiles, emptyList(), emptyMap(), emptyMap(), setOf("c"),
            true, NodeFilter.ALL, true)
        assertEquals(listOf(third), results.nodes)
        assertTrue(choice.allows(first, cfg))
        val next = cfg.copy(profiles = listOf(second, unique, first))
        assertFalse(choice.allows(first, next))
        assertEquals("b", cfg.withNodeSelection(cfg, second).active)
        assertThrows(IllegalArgumentException::class.java) { next.withNodeSelection(cfg, second) }
        assertThrows(IllegalArgumentException::class.java) { cfg.withNodeSelection(cfg, hidden) }
        assertThrows(IllegalArgumentException::class.java) {
            cfg.copy(mode = RoutingMode.DIRECT).withNodeSelection(cfg, second)
        }
        assertEquals("东京 #1", next.nodeLabels.title(second))
        assertEquals("东京", first.name)
    }
}
