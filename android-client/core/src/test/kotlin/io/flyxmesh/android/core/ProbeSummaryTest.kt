package io.flyxmesh.android.core

import com.sun.net.httpserver.HttpServer
import java.net.InetSocketAddress
import java.util.concurrent.atomic.AtomicInteger
import org.junit.Assert.*
import org.junit.Test

class ProbeSummaryTest {
    @Test fun addressPreviewKeepsOnlyTheHostSchemeAndPort() {
        for (input in listOf("example.org", "https://example.org/", "http://[2001:db8::1]:8443", "2001:db8::1")) {
            assertNull(DiagnosticAddressPreview.from(input))
        }
        for ((value, origin) in listOf(
            "https://user:SECRET@EXAMPLE.org:8443/SECRET?token=SECRET" to "https://example.org:8443",
            "http://[2001:db8::1]:8080/SECRET" to "http://[2001:db8::1]:8080",
            "example.org/private#SECRET" to "https://example.org",
            "https://example.org:443?token=SECRET" to "https://example.org"
        )) {
            val preview = requireNotNull(DiagnosticAddressPreview.from(value))
            assertEquals('@' in value, preview.hasCredentials)
            assertEquals(origin, preview.origin)
            assertEquals("$origin/…", preview.display)
            assertFalse(preview.toString().contains("SECRET"))
        }
        for (input in listOf("https://broken host/SECRET", "https://host:0/SECRET", "ftp://example.org/SECRET", "//wrong/SECRET")) {
            assertEquals("地址已隐藏", DiagnosticAddressPreview.from(input)?.display)
        }
    }

    @Test fun siteChecksClassifyRestrictionsWithoutFollowingOrExposingRedirects() {
        val visits = AtomicInteger()
        val origin = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        origin.createContext("/") { exchange -> exchange.use {
            visits.incrementAndGet()
            when (it.requestURI.path) {
                "/region" -> {
                    it.responseHeaders.set("Location", "/unsupported%5Fcountry?token=PRIVATE")
                    it.sendResponseHeaders(302, -1)
                }
                "/challenge" -> {
                    it.responseHeaders.set("cf-mitigated", "challenge")
                    it.sendResponseHeaders(200, -1)
                }
                "/body" -> {
                    val body = "<title>Just a moment</title>".toByteArray()
                    it.sendResponseHeaders(503, body.size.toLong())
                    it.responseBody.write(body)
                }
                else -> {
                    it.responseHeaders.set("Location", "/login")
                    it.sendResponseHeaders(302, -1)
                }
            }
        } }
        origin.start()
        try {
            val base = "http://127.0.0.1:${origin.address.port}"
            fun check(path: String, name: String = "ChatGPT") = Diagnostics.checkSite(Diagnostics.Site(name, "$base/$path"))
            val redirect = check("region")
            assertEquals(SiteOutcome.RESTRICTED, redirect.siteOutcome)
            assertEquals(SiteRestriction.REGION, redirect.restriction)
            assertFalse(redirect.toString().contains("PRIVATE"))
            assertEquals(1, visits.get())
            assertEquals(SiteRestriction.CHALLENGE, check("challenge").restriction)
            assertEquals(SiteRestriction.CHALLENGE, check("body").restriction)
            assertEquals(SiteRestriction.UNEXPECTED, check("login", "Google").restriction)
            assertEquals(SiteOutcome.PASSED, check("login").siteOutcome)
            assertTrue(Diagnostics.probe("$base/region").reachable)
            assertNull(Diagnostics.probe("$base/challenge").restriction)
        } finally {
            origin.stop(0)
        }
    }

    @Test fun siteReasonsIgnoreUnrelatedDomainsAndKeepRestrictionsOutOfRankings() {
        assertNull(siteRestriction("自定义", 302, "https://blocked.example.org/welcome", null, ""))
        assertNull(siteRestriction("自定义", 200, "/blocked", "none", ""))
        assertEquals(SiteRestriction.PROXY_AUTH, siteRestriction("Google", 407, null, null, ""))
        assertEquals(SiteRestriction.THROTTLED, siteRestriction("ChatGPT", 429, null, null, ""))
        assertEquals(SiteRestriction.REGION, siteRestriction("Claude", 302, "/unavailable", null, ""))
        val results = listOf(ProbeResult(302, 7, restriction = SiteRestriction.REGION),
            ProbeResult(200, 10, restriction = SiteRestriction.CHALLENGE), ProbeResult(204, 30))
        assertEquals(ProbeSummary(1, 2, 0, 30), ProbeSummary.of(results))
    }

    @Test fun countsOnlyPassingLatenciesAndHandlesMissingResults() {
        val stats = ProbeSummary.of(listOf(ProbeResult(204, 84), ProbeResult(302, 37), ProbeResult(403, 1),
            ProbeResult(503, 2), null))
        assertEquals(5, stats.completed)
        assertEquals(3, stats.issues)
        assertEquals(1, stats.restricted)
        assertEquals(2, stats.failed)
        assertEquals(61, stats.medianMs)
        assertNull(ProbeSummary.of(listOf(ProbeResult(407, 10), null)).medianMs)
        assertNull(ProbeSummary.of(emptyList()).medianMs)
        assertEquals(0, ProbeSummary.of(listOf(ProbeResult(204, 0))).medianMs)
        assertTrue(ProbeResult(403, 10).reachable)
    }

    @Test fun ranksByCoverageAndMedianOrBySpecificSite() {
        fun row(id: String, a: ProbeResult?, b: ProbeResult? = null) =
            NodeComparison(ProxyProfile(id, id, "host.test", 443), mapOf("Google" to a, "ChatGPT" to b))
        val rows = listOf(row("unavailable", ProbeResult(403, 1)),
            row("fast", ProbeResult(204, 8)),
            row("broad", ProbeResult(204, 100), ProbeResult(200, 20)),
            row("balanced", ProbeResult(204, 44), ProbeResult(200, 40)),
            row("tie", ProbeResult(204, 44), ProbeResult(200, 40)))
        fun ranked(site: String? = null) = NodeComparison.ranked(rows, site).map { it.node.id }
        assertEquals(listOf("balanced", "tie", "broad", "fast", "unavailable"), ranked())
        assertEquals(listOf("fast", "balanced", "tie", "broad", "unavailable"), ranked("Google"))
        assertEquals("broad", ranked("ChatGPT").first())
        assertEquals(ranked(), ranked("unknown"))
    }
}
