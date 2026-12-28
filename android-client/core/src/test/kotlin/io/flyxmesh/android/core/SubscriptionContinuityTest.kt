package io.flyxmesh.android.core

import org.junit.Assert.*
import org.junit.Test

class SubscriptionContinuityTest {
    private val feed = SubscriptionFeed("source", "Source")
    private val selected = ProxyProfile("old", "Tokyo", "edge.test", 443, username = "old", password = "pass",
        source = "flyx", feed = feed.id, upstreamIP = "192.0.2.1")
    private val updated = selected.copy(id = "new", username = "new", upstreamIP = "")
    private val config = AppConfig(active = selected.id, activeFeedID = feed.id, profiles = listOf(selected), feeds = listOf(feed))

    @Test fun onlyAnEmptyClientSelectsANewOnlineSubscriptionAutomatically() {
        val online = feed.copy(url = "https://subscriptions.example/private")
        val incoming = SubscriptionImport(online, listOf(updated))
        assertEquals(feed.id, incoming.apply(AppConfig()).activeFeedID)
        val manual = selected.copy(id = "manual", feed = "")
        val existing = incoming.apply(AppConfig(active = manual.id, profiles = listOf(manual)))
        assertNull(existing.activeFeedID)
        assertEquals(manual.id, existing.active)
        assertEquals(listOf(feed.id), existing.feeds.map { it.id })
        val inactive = AppConfig(feeds = listOf(SubscriptionFeed("earlier", "Saved")))
        assertNull(incoming.apply(inactive).activeFeedID)
        assertNull(incoming.apply(AppConfig(), activateOnFirstImport = false).activeFeedID)
    }

    @Test fun rotatedCredentialsKeepDormantSelectionAndScopedFavorites() {
        val other = selected.copy(id = "other", name = "Osaka")
        val manual = selected.copy(id = "manual", feed = "")
        val current = config.copy(profiles = listOf(manual, other, selected)).activateFeed(null)
        var moved = emptyMap<String, String>()
        val next = SubscriptionImport(feed, listOf(other, updated)).apply(current) { moved = it }
        assertEquals(manual.id, next.active)
        assertEquals(selected.upstreamIP, next.profiles.last().upstreamIP)
        assertEquals(updated.id, next.activateFeed(feed.id).active)
        assertEquals(mapOf("old" to "new"), moved)
        val another = "HTTPS:8:source:x:old"
        val keys = setOf(selected.favoriteKey(ProxyEngine.HTTPS), selected.favoriteKey(ProxyEngine.XRAY),
            updated.favoriteKey(ProxyEngine.HTTPS), another)
        assertEquals(setOf(updated.favoriteKey(ProxyEngine.HTTPS), updated.favoriteKey(ProxyEngine.XRAY), another),
            remapNodeFavorites(keys, feed.id, moved))
    }

    @Test fun exactIdsWinAndAmbiguousEndpointsNeverShareAPin() {
        val newer = updated.copy(id = "b")
        val same = selected.copy(upstreamIP = "")
        val kept = SubscriptionImport(feed, listOf(newer, same)).apply(config) { fail("retained ID remapped") }
        assertEquals(selected.id, kept.active)
        assertEquals(listOf("", selected.upstreamIP), kept.profiles.map { it.upstreamIP })
        val merged = SubscriptionImport(feed, listOf(updated)).apply(kept) { fail("two old endpoints") }
        assertEquals("", merged.profiles.single().upstreamIP)
        val more = SubscriptionImport(feed, listOf(updated, newer)).apply(config) { fail("two new endpoints") }
        assertTrue(more.profiles.all { it.upstreamIP.isEmpty() })
    }

    @Test fun formatsRemainSeparateAndLegacyShareRequiresAnUnambiguousEndpoint() {
        val current = config.copy(profiles = listOf(selected.copy(source = "share")))
        val xray = updated.copy(source = "xray")
        val clash = updated.copy(id = "c", source = "clash", upstreamIP = "192.0.2.2")
        val unique = SubscriptionImport(feed, listOf(xray)).apply(current)
        assertEquals(selected.upstreamIP, unique.profiles.single().upstreamIP)
        val both = SubscriptionImport(feed, listOf(xray, clash)).apply(current)
        assertEquals(listOf("", clash.upstreamIP), both.profiles.map { it.upstreamIP })
        val sameFormat = SubscriptionImport(feed, listOf(xray, clash.copy(id = "c2", upstreamIP = "")))
            .apply(current.copy(profiles = current.profiles + clash))
        assertEquals(listOf("", clash.upstreamIP), sameFormat.profiles.map { it.upstreamIP })
    }
}
