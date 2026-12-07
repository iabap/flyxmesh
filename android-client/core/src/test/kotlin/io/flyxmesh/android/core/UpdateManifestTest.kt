package io.flyxmesh.android.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test

class UpdateManifestTest {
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
