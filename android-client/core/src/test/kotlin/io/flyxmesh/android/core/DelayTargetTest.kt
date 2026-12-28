package io.flyxmesh.android.core

import org.junit.Assert.*
import org.junit.Test

class DelayTargetTest {
    @Test fun previewOnlyShowsServerAndRoundTripsTheOriginalQuery() {
        val raw = " HTTPS://EDGE.example.test:8443/health/PRIVATE?signature=secret%2Bvalue#discard "
        val target = DelayTarget.parse(raw)
        assertEquals("https://edge.example.test:8443/health/PRIVATE?signature=secret%2Bvalue", target.value)
        assertEquals("https://edge.example.test:8443", target.label)
        assertFalse(target.insecure)
        assertTrue(target.hasQuery)
        assertEquals(DelayPreset.CUSTOM, target.preset)
        assertEquals(DelayPreset.GSTATIC, DelayTarget.parse("").preset)
        assertEquals(DelayPreset.CLOUDFLARE, DelayTarget.parse(DelayPreset.CLOUDFLARE.address!!).preset)
        assertEquals("http://[2606:4700:4700::1111]:8080", DelayTarget.parse("http://[2606:4700:4700::1111]:8080/204").server)
        assertTrue(DelayTarget.parse("http://example.com").insecure)
    }

    @Test fun malformedOrNonPublicTargetsGiveSafeMessages() {
        for (host in listOf("user:PRIVATE@example.com", "127.0.0.1", "[::1]", "[::ffff:127.0.0.1]",
                "server.local", "home.lan", "router.home.arpa", "198.18.0.1", "[2001:db8::1]", "[64:ff9b::a00:1]",
                "[2002:7f00:1::]", "localhost", "127.1", "0.0.0.0", "example.com:65536", "example.com/%escape")) {
            val message = assertThrows(IllegalArgumentException::class.java) { DelayTarget.parse("https://$host/PRIVATE") }.message
            assertFalse(message.orEmpty().contains("PRIVATE"))
        }
        assertThrows(IllegalArgumentException::class.java) { DelayTarget.parse("https://example.com/" + "中".repeat(380)) }
    }

    @Test fun sanitizedExportOmitsSignedDelayUrls() {
        val config = AppConfig(delayTestURL = "https://example.com/health?token=PRIVATE")
        assertFalse(BackupService.export(config).contains("PRIVATE"))
        assertTrue(BackupService.export(config, true).contains("PRIVATE"))
        assertTrue(BackupService.export(config.copy(delayTestURL = "https://example.com/204")).contains("https://example.com/204"))
        assertFalse(BackupService.export(config.copy(delayTestURL = "https://user:PRIVATE@example.com")).contains("PRIVATE"))
    }
}
