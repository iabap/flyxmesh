package io.flyxmesh.android.core

import org.junit.Assert.*
import org.junit.Test

class ActiveNodeCatalogTest {
    private val nodes = listOf("East", "West").map {
        ProxyProfile(it, it, "node.example", 443, source = "clash", feed = "f")
    }
    private val group = PolicyGroup("Route", GroupKind.SELECTOR, members = listOf("East", "West"))
    private val feed = SubscriptionFeed("f", "Test", kind = "clash", groups = listOf(group))
    private val original = AppConfig(engine = ProxyEngine.MIHOMO, active = "East", activeFeedID = "f",
        profiles = nodes, feeds = listOf(feed))

    @Test fun settingsAndRouteChangesKeepOnlyReusableRows() {
        val edited = original.copy(active = "West", mode = RoutingMode.GLOBAL, theme = ThemePreference.DARK,
            groupSelections = mapOf("Route" to "West"),
            feeds = listOf(feed.copy(attemptedAt = 4.0, syncError = "offline")))
        val current = edited.reusingNodesFrom(original)
        assertSame(original.nodeSearchIndex, current.nodeSearchIndex)
        assertTrue(current.sameActiveFeed(original))
        assertTrue(current.sameProbeSource(original))
        assertFalse(current.copy(feeds = listOf(feed.copy(syncedAt = 5.0))).sameActiveFeed(current))
        assertSame(original.nodesByID, current.nodesByID)
        assertSame(original.activeGroups, current.activeGroups)
        assertEquals("West", current.activeProfile?.id)
        assertEquals("offline", current.activeFeed?.syncError)
        assertEquals("East", original.activeProfile?.id)
        assertNull(original.activeFeed?.syncError)
        assertEquals(edited, current)
        val encoded = flyxJson.encodeToString(AppConfig.serializer(), current)
        assertEquals(flyxJson.encodeToString(AppConfig.serializer(), edited), encoded)
        assertEquals(edited, flyxJson.decodeFromString<AppConfig>(encoded))
        val missing = current.copy(active = "unknown").reusingNodesFrom(current)
        assertEquals("East", missing.activeProfile?.id)
    }

    @Test fun credentialsFiltersGroupsAndEngineChangesRebuildDerivedData() {
        val rotated = original.copy(profiles = nodes.map { it.copy(password = "rotated") })
        val filtered = original.copy(feeds = listOf(feed.copy(excludeKeywords = listOf("East"))))
        val groups = original.copy(feeds = listOf(feed.copy(groups = emptyList())))
        val inactive = original.copy(activeFeedID = null)
        val https = original.copy(engine = ProxyEngine.HTTPS)
        for (edited in listOf(rotated, filtered, groups, inactive, https)) {
            val current = edited.reusingNodesFrom(original)
            assertNotSame(original.nodeSearchIndex, current.nodeSearchIndex)
            assertEquals(edited.activeProfiles, current.activeProfiles)
            assertEquals(edited.activeGroups, current.activeGroups)
            assertEquals(edited.activeProfile, current.activeProfile)
        }
        assertEquals("West", filtered.reusingNodesFrom(original).activeProfile?.name)
        assertEquals("rotated", rotated.reusingNodesFrom(original).activeProfile?.password)
        assertTrue(inactive.reusingNodesFrom(original).activeProfiles.isEmpty())
    }
}
