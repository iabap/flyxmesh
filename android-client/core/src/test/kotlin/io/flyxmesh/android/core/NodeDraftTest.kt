package io.flyxmesh.android.core

import kotlinx.serialization.json.jsonObject
import org.junit.Assert.*
import org.junit.Test

class NodeDraftTest {
    private val original = ProxyProfile("a", "Alpha", "proxy.example", 443, username = "name", password = "pass")
    private val config = AppConfig(profiles = listOf(original), active = "a")

    @Test fun validationIsLocalAndReportsTheOffendingFields() {
        val draft = NodeDraft(original, original.copy(host = "https://bad.example/?token=private",
            sni = "not a name", upstreamIP = "999.0.2.2", username = "bad:user", password = ""), "65536")
        assertEquals(NodeDraft.Field.entries.toSet(), draft.issues().keys)
        assertFalse(draft.toString().contains("private"))
        assertThrows(IllegalArgumentException::class.java) { draft.applyTo(config) }
        for (bad in listOf("999.0.2.2", "[::1", "bad:443", "-host.example", "a b.c")) {
            assertNotNull(NodeDraft(node = original.copy(host = bad)).issues()[NodeDraft.Field.HOST])
        }
        assertNotNull(NodeDraft(node = original.copy(password = "tab\tchar")).issues()[NodeDraft.Field.PASSWORD])
        val added = NodeDraft(node = original.copy(name = "", host = "[2001:db8::1]"), port = " 65535 ").applyTo(config).profiles.last()
        assertEquals("2001:db8::1", added.name)
        assertEquals(65535, added.port)
        assertNotEquals(original.id, added.id)
    }

    @Test fun editsCannotReplaceAChangedOrDeletedProfile() {
        val draft = NodeDraft(original, original.copy(host = "new.proxy.example"))
        assertTrue(draft.dirty)
        assertFalse(NodeDraft(original).dirty)
        val current = config.copy(mode = RoutingMode.DIRECT)
        val saved = draft.applyTo(current)
        assertEquals(current.mode, saved.mode)
        assertEquals("new.proxy.example", saved.profiles.single().host)
        assertThrows(IllegalArgumentException::class.java) { draft.applyTo(saved) }
        assertThrows(IllegalArgumentException::class.java) { draft.applyTo(AppConfig()) }
        val feed = SubscriptionFeed("feed", "Source")
        val remote = original.copy(source = "flyx", feed = feed.id)
        val selected = config.copy(feeds = listOf(feed), profiles = listOf(remote)).activateFeed(feed.id)
        val copied = NodeDraft(remote, remote.copy(sni = "copy.example"), saveCopy = true).applyTo(selected)
        assertEquals(selected.activeFeedID, copied.activeFeedID)
        assertEquals(remote, copied.profiles.first())
        assertEquals("copy.example", copied.profiles.last().sni)
        assertEquals("", copied.profiles.last().feed)
        assertEquals("Alpha · 副本", copied.profiles.last().name)
    }

    @Test fun clearedCredentialsAndTlsOverridesStayClearedAcrossCompilersAndBackup() {
        val clash = ClashYAMLParser.parse("""
            proxies:
              - {name: Alpha, type: http, server: proxy.example, port: 443, username: old-user, password: old-password, tls: true, sni: old.example, skip-cert-verify: true}
        """.trimIndent()).profiles.single()
        val singbox = SingboxJSONParser.parse("""{"outbounds":[{"type":"http","tag":"Alpha","server":"proxy.example","server_port":443,
            "username":"old-user","password":"old-password","tls":{"enabled":true,"server_name":"old.example","insecure":true}}]}""").profiles.single()
        val share = ShareURIParser.parse("https://old-user:old-password@proxy.example:443?sni=old.example&pcs=pin&insecure=1#Alpha")
        for (raw in listOf(clash, singbox, share)) {
            val edited = raw.copy(username = "", password = "", insecure = false, sni = "")
            val after = NodeDraft(raw, edited).applyTo(AppConfig(profiles = listOf(raw), active = raw.id))
            val node = after.profiles.single()
            assertFalse(unbase64(node.outboundJSON!!).contains("old-password"))
            assertFalse(node.rawURI.orEmpty().contains("old-password"))
            assertFalse(unbase64(node.outboundJSON).contains("old.example"))
            assertFalse(node.rawURI.orEmpty().contains("old.example") || node.rawURI.orEmpty().contains("insecure="))
            val mihomo = objectJson(MihomoConfigCompiler.compile(after.copy(engine = ProxyEngine.MIHOMO),
                controllerPort = 19090, secret = "test").configuration).array("proxies").single().jsonObject
            val sing = objectJson(SingboxConfigCompiler.outboundJSON(node))
            val xray = objectJson(XrayConfigCompiler.outboundJSON(node))
            for (payload in listOf(mihomo, sing, xray)) {
                assertFalse(payload.toString().contains("old-user") || payload.toString().contains("old-password"))
                assertFalse(payload.toString().contains("old.example"))
            }
            assertFalse(mihomo.bool("skip-cert-verify"))
            assertFalse(sing.obj("tls")!!.bool("insecure"))
            if (raw === share) assertEquals("pin", xray.obj("streamSettings")!!.obj("tlsSettings")!!.string("pinnedPeerCertSha256"))
            val restored = BackupService.import(BackupService.export(after, true)).profiles.single()
            assertEquals(node, restored)
        }
    }

    @Test fun copiesKeepCertificatePinsAndRejectStandaloneRelayReferences() {
        val share = ShareURIParser.parse("https://old-user:old-password@old.example:443?%73ni=old.example&pcs=a%2B%3D&vcn=name.test&allowInsecure=1#Alpha")
        val edited = share.copy(host = "new.example", username = "new-user", password = "new-pass", sni = "", insecure = false)
        val draft = NodeDraft(share, edited, "444", saveCopy = true)
        val added = draft.applyTo(AppConfig(profiles = listOf(share))).profiles.last()
        assertEquals("https://new.example:444?pcs=a%2B%3D&vcn=name.test", added.rawURI)
        assertFalse(unbase64(added.outboundJSON!!).contains("old"))
        val xray = objectJson(XrayConfigCompiler.outboundJSON(added))
        assertEquals("a+=", xray.obj("streamSettings")!!.obj("tlsSettings")!!.string("pinnedPeerCertSha256"))
        assertEquals("new-pass", xray.obj("settings")!!.string("pass"))
        val relay = share.copy(outboundJSON = base64("""{"type":"http","server":"proxy.example","server_port":443,"detour":"group"}"""))
        val unsafe = NodeDraft(relay, saveCopy = true)
        assertFalse(unsafe.canCopy)
        assertThrows(IllegalArgumentException::class.java) { unsafe.applyTo(AppConfig(profiles = listOf(relay))) }
    }
}
