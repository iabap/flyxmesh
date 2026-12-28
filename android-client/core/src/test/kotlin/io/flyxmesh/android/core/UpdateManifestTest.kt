package io.flyxmesh.android.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.time.Instant

class UpdateManifestTest {
    @Test
    fun consistentReleaseOrdering() {
        with(UpdateManifestParser) {
            listOf(
                Triple(" 1.2.3 ", "v1.2.3+build.2", 0),
                Triple("1.2.3-rc2", "1.2.3-rc10", -1),
                Triple("1.2.3-beta02.4", "1.2.3-beta.2.4", 0),
                Triple("1.2.3-beta.10", "1.2.3-beta.2", 1),
                Triple("1.2.3-alpha", "1.2.3-alpha.1", -1),
                Triple("1.2.3-1", "1.2.3-rc.1", -1),
                Triple("1.2.3", "1.2.3-rc1", 1),
                Triple("1.999999999999999999999.2", "1.10.0", 1)
            ).forEach { (a, b, expected) ->
                assertEquals(a, expected, compareVersion(a, b))
                assertEquals(b, -expected, compareVersion(b, a))
            }
            for (bad in listOf("", "dev", "v", "1.0", "1.0.0?", "1.0.0-", "1.0.0-rc..2", "1.0.0+", "-1.0.0", "1.0.0+😃")) {
                assertFalse(bad, isValidVersion(bad))
                assertFalse(isNewer(bad, 4, "1.2.3", 5))
                assertFalse(isNewer("1.0.0", 4, bad, 5))
            }
            assertFalse(isNewer("2.0.0", 1, "1.0.0", 2))
            assertTrue(isNewer("2.0.0", 1, "v2.0.0", 2))
        }
    }

    @Test
    fun malformedLinksAndOtherEditionsAreIgnored() {
        with(UpdateManifestParser) {
            val manifest = """{"android":{"version":" v2.1.0 ","release_url":"file:///private","assets":{"universal":{"url":"https://github.com/test/u.apk","size":9}}}}"""
            val info = parseAndroidManifest(manifest, false, "arm64")!!
            assertEquals("v2.1.0", info.version)
            assertEquals(DEFAULT_RELEASES_PAGE, info.releaseUrl)
            assertEquals(null, info.downloadUrl)
            assertEquals("https://github.com/test/u.apk", parseAndroidManifest(manifest, true, "arm64")?.downloadUrl)
            val releases = """[null,{"tag_name":[]},{"tag_name":"android-v2.1.0","html_url":"http://example.org","assets":[null,{"name":"wrong-arm64.apk","browser_download_url":"https://github.com/test/wrong.apk"},{"name":"FlyxMesh-android-v2.1.0-universal.apk","browser_download_url":"https://github.com/test/u.apk"}]}]"""
            val latest = parseGitHubAndroidReleases(releases, true, "arm64")!!
            assertEquals(DEFAULT_RELEASES_PAGE, latest.releaseUrl)
            assertEquals("https://github.com/test/u.apk", latest.downloadUrl)
            val origin = "https://updates.example.org:8443/manifest"
            assertTrue(isTrustedDownloadUrl(origin, origin))
            for (bad in listOf("https://updates.example.org/file", "https://github.com:444/file", "https://x@github.com/file",
                "https://github.com/test#private", "https://githubusercontent.com.example.org/file")) {
                assertFalse(bad, isTrustedDownloadUrl(bad, origin))
            }
        }
    }

    @Test
    fun staleManifestChoosesOnlyANewerStableRelease() {
        val now = Instant.parse("2026-07-01T12:00:00Z")
        val sha = "b".repeat(64)
        val old = """{"generated_at":"2026-06-30T12:00:00Z","android":{"version":"v1.0.0","version_code":7,"notes":"old"}}"""
        val releases = """[
            {"tag_name":"android-v1.0.0"},
            {"tag_name":"android-v3.0.0","prerelease":true},
            {"tag_name":"android-v2.0.0-rc.1"},
            {"tag_name":"android-v1.2.0","assets":[{"name":"FlyxMesh-android-v1.2.0-arm64.apk",
              "browser_download_url":"https://github.com/test/new.apk","digest":"sha256:$sha"}]}
        ]"""
        fun resolve(body: String?, fetch: () -> String) = UpdateManifestParser.resolveAndroidUpdate(
            body, true, "arm64-v8a", now = now, fetchReleases = fetch
        )
        val newer = requireNotNull(resolve(old) { releases })
        assertEquals("v1.2.0", newer.version)
        assertEquals(sha, newer.sha256)
        assertEquals("https://github.com/test/new.apk", newer.downloadUrl)
        assertEquals(null, newer.versionCode)
        assertEquals("", newer.notes)
        assertEquals(newer, resolve(null) { releases })
        assertEquals(newer, resolve(old.replace("2026-06-30T12:00:00Z", "broken")) { releases })
        val original = UpdateManifestParser.parseAndroidManifest(old, true, "arm64-v8a")
        assertEquals(original, resolve(old) { error("offline") })
        assertEquals(original, resolve(old) { """[{"tag_name":"android-v1.0.0"}]""" })
        var requested = false
        assertEquals(original, resolve(old.replace("2026-06-30", "2026-07-01")) {
            requested = true
            releases
        })
        assertFalse(requested)
    }

    @Test
    fun parsesManifestAndSelectsVariantAsset() {
        val sha = "a".repeat(64)
        val json = """
        {
          "schema": 1,
          "android": {
            "version": "v1.0.5",
            "version_code": 6,
            "release_url": "https://github.com/iabap/flyxmesh/releases/tag/android-v1.0.5",
            "notes": "新增应用内自动更新",
            "assets": {
              "arm64": {
                "name": "FlyxMesh-android-v1.0.5-arm64.apk",
                "url": "https://github.com/iabap/flyxmesh/releases/download/android-v1.0.5/FlyxMesh-android-v1.0.5-arm64.apk",
                "sha256": "$sha",
                "size": 123456
              },
              "https-only": {
                "name": "FlyxMesh-android-v1.0.5-https-only.apk",
                "url": "https://github.com/iabap/flyxmesh/releases/download/android-v1.0.5/FlyxMesh-android-v1.0.5-https-only.apk",
                "sha256": "$sha",
                "size": 8888
              }
            }
          }
        }
        """.trimIndent()
        val arm64 = UpdateManifestParser.parseAndroidManifest(json, hasCore = true, abi = "arm64-v8a")
        assertNotNull(arm64)
        requireNotNull(arm64)
        assertEquals("v1.0.5", arm64.version)
        assertEquals(6, arm64.versionCode)
        assertEquals("FlyxMesh-android-v1.0.5-arm64.apk", arm64.assetName)
        assertEquals(sha, arm64.sha256)
        assertTrue(UpdateManifestParser.isNewer("1.0.4", 5, arm64.version, arm64.versionCode))
        assertFalse(UpdateManifestParser.isNewer("1.0.5", 6, arm64.version, arm64.versionCode))

        val httpsOnly = UpdateManifestParser.parseAndroidManifest(json, hasCore = false, abi = "arm64-v8a")
        assertNotNull(httpsOnly)
        assertEquals("FlyxMesh-android-v1.0.5-https-only.apk", httpsOnly!!.assetName)
    }

    @Test
    fun rejectsUntrustedDownloadHosts() {
        assertTrue(UpdateManifestParser.isTrustedDownloadUrl("https://github.com/iabap/flyxmesh/releases/download/a/b.apk"))
        assertTrue(UpdateManifestParser.isTrustedDownloadUrl("https://objects.githubusercontent.com/file.apk"))
        assertFalse(UpdateManifestParser.isTrustedDownloadUrl("http://github.com/iabap/flyxmesh/releases/download/a/b.apk"))
        assertFalse(UpdateManifestParser.isTrustedDownloadUrl("https://evil.example.com/a.apk"))
    }
}
