package io.flyxmesh.android.core

import kotlinx.serialization.json.*
import java.net.URI
import java.time.Instant

data class AppUpdateInfo(
    val version: String,
    val versionCode: Int? = null,
    val releaseUrl: String,
    val notes: String = "",
    val assetName: String? = null,
    val downloadUrl: String? = null,
    val sha256: String? = null,
    val size: Long = 0L
)

object UpdateManifestParser {
    const val DEFAULT_MANIFEST_URL = "https://github.com/iabap/flyxmesh/releases/download/updates-manifest/updates.json"
    const val DEFAULT_RELEASES_API = "https://api.github.com/repos/iabap/flyxmesh/releases?per_page=100"
    const val DEFAULT_RELEASES_PAGE = "https://github.com/iabap/flyxmesh/releases"

    private val semver = Regex("""[vV]?([0-9]+)\.([0-9]+)\.([0-9]+)(?:-([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?""")
    private val compactPrerelease = Regex("""^(alpha|beta|rc)([0-9]+)(\.|$)""")
    private val sha256Pattern = Regex("[0-9a-f]{64}")

    private fun parseVersion(raw: String): List<String>? {
        val text = raw.trim()
        if (text.length !in 5..128) return null
        return semver.matchEntire(text)?.groupValues
    }

    fun isValidVersion(raw: String): Boolean = parseVersion(raw) != null

    fun pickAndroidAssetKey(hasCore: Boolean, abi: String): String = when {
        !hasCore -> "https-only"
        abi.equals("arm64-v8a", ignoreCase = true) || abi.equals("arm64", ignoreCase = true) -> "arm64"
        else -> "universal"
    }

    /** Same ordering as the desktop and iOS clients, including compact tags like rc10. */
    private fun compareParsed(left: List<String>, right: List<String>): Int {
        fun compareNumber(a: String, b: String): Int {
            val l = a.trimStart('0')
            val r = b.trimStart('0')
            return if (l.length == r.length) l.compareTo(r) else l.length.compareTo(r.length)
        }
        for (i in 1..3) {
            val order = compareNumber(left[i], right[i])
            if (order != 0) return order
        }
        val a = left[4]
        val b = right[4]
        if (a == b) return 0
        if (a.isEmpty()) return 1
        if (b.isEmpty()) return -1
        val l = compactPrerelease.replace(a, "$1.$2$3").split('.')
        val r = compactPrerelease.replace(b, "$1.$2$3").split('.')
        for (i in 0 until minOf(l.size, r.size)) {
            val x = l[i].all(Char::isDigit)
            val y = r[i].all(Char::isDigit)
            val order = when {
                x && y -> compareNumber(l[i], r[i])
                x -> -1
                y -> 1
                else -> l[i].compareTo(r[i])
            }
            if (order != 0) return order
        }
        return l.size.compareTo(r.size)
    }

    /** Returns negative if [latest] is newer than [current]. */
    fun compareVersion(current: String, latest: String): Int {
        val left = parseVersion(current) ?: return 0
        val right = parseVersion(latest) ?: return 0
        return compareParsed(left, right).compareTo(0)
    }

    fun isNewer(currentVersion: String, currentCode: Int, latestVersion: String, latestCode: Int?): Boolean {
        val current = parseVersion(currentVersion) ?: return false
        val latest = parseVersion(latestVersion) ?: return false
        val order = compareParsed(current, latest)
        return order < 0 || (order == 0 && latestCode != null && latestCode > currentCode)
    }

    fun isTrustedDownloadUrl(url: String, manifestUrl: String = DEFAULT_MANIFEST_URL): Boolean {
        val uri = runCatching { URI(url) }.getOrNull() ?: return false
        val host = uri.host?.lowercase() ?: return false
        if (!uri.scheme.equals("https", ignoreCase = true) || uri.rawUserInfo != null || uri.rawFragment != null) return false
        val port = if (uri.port == -1) 443 else uri.port
        if (port !in 1..65535) return false
        if (port == 443 && (host == "github.com" || host == "githubusercontent.com" || host.endsWith(".githubusercontent.com"))) return true
        val origin = runCatching { URI(manifestUrl) }.getOrNull() ?: return false
        return origin.scheme.equals("https", ignoreCase = true) && origin.rawUserInfo == null &&
            host.equals(origin.host, ignoreCase = true) && port == (if (origin.port == -1) 443 else origin.port)
    }

    private fun JsonObject.field(key: String) = this[key] as? JsonPrimitive

    private fun JsonObject.link(key: String, manifestUrl: String = DEFAULT_MANIFEST_URL) =
        field(key)?.contentOrNull?.takeIf { isTrustedDownloadUrl(it, manifestUrl) }

    private fun JsonObject.notes(key: String) =
        field(key)?.contentOrNull.orEmpty().trim().take(4000)

    fun resolveAndroidUpdate(
        manifestBody: String?,
        hasCore: Boolean,
        abi: String,
        manifestUrl: String = DEFAULT_MANIFEST_URL,
        now: Instant = Instant.now(),
        onStale: () -> Unit = {},
        fetchReleases: () -> String
    ): AppUpdateInfo? {
        val root = manifestBody?.let { runCatching { Json.parseToJsonElement(it).jsonObject }.getOrNull() }
        val manifest = root?.let { runCatching { parseAndroidManifest(it, hasCore, abi, manifestUrl) }.getOrNull() }
        val generated = (root?.get("generated_at") as? JsonPrimitive)?.contentOrNull
            ?.let { runCatching { Instant.parse(it) }.getOrNull() }
        if (manifest != null && generated != null && !generated.isAfter(now) && generated.isAfter(now.minusSeconds(86400))) {
            return manifest
        }
        val release = try {
            parseGitHubAndroidReleases(fetchReleases(), hasCore, abi)
        } catch (e: java.util.concurrent.CancellationException) {
            throw e
        } catch (e: Exception) {
            if (manifest == null) throw e
            null
        }
        if (release == null && manifest != null) onStale()
        // Keep the manifest's checksum and build number only for its own version.
        return if (manifest == null || (release != null && compareVersion(manifest.version, release.version) < 0)) {
            release
        } else manifest
    }

    fun parseAndroidManifest(
        body: String,
        hasCore: Boolean,
        abi: String,
        manifestUrl: String = DEFAULT_MANIFEST_URL
    ): AppUpdateInfo? {
        val root = runCatching { Json.parseToJsonElement(body).jsonObject }.getOrNull() ?: return null
        return runCatching { parseAndroidManifest(root, hasCore, abi, manifestUrl) }.getOrNull()
    }

    private fun parseAndroidManifest(root: JsonObject, hasCore: Boolean, abi: String, manifestUrl: String): AppUpdateInfo? {
        val android = root["android"] as? JsonObject ?: return null
        val version = android.field("version")?.contentOrNull?.trim()?.takeIf(::isValidVersion) ?: return null
        val versionCode = android.field("version_code")?.intOrNull?.takeIf { it > 0 }
        val releaseUrl = android.link("release_url", manifestUrl) ?: DEFAULT_RELEASES_PAGE
        val notes = android.notes("notes")
        val assets = android["assets"] as? JsonObject
        val preferred = pickAndroidAssetKey(hasCore, abi)
        val asset = assets?.get(preferred) as? JsonObject
            ?: if (preferred == "arm64") assets?.get("universal") as? JsonObject else null
        val rawUrl = asset?.link("url", manifestUrl)
        val sha = asset?.field("sha256")?.contentOrNull?.lowercase()?.takeIf(sha256Pattern::matches)
        val size = asset?.field("size")?.longOrNull ?: 0L
        val name = asset?.field("name")?.contentOrNull?.take(256)
        return AppUpdateInfo(version, versionCode, releaseUrl, notes, name, rawUrl, sha, size)
    }

    fun parseGitHubAndroidReleases(body: String, hasCore: Boolean, abi: String): AppUpdateInfo? {
        val releases = runCatching { Json.parseToJsonElement(body).jsonArray }.getOrNull() ?: return null
        val key = pickAndroidAssetKey(hasCore, abi)
        val suffix = "-$key.apk"
        var best: AppUpdateInfo? = null
        for (entry in releases) {
            val obj = entry as? JsonObject ?: continue
            if (obj.field("draft")?.booleanOrNull == true || obj.field("prerelease")?.booleanOrNull == true) continue
            val tag = obj.field("tag_name")?.contentOrNull ?: continue
            if (!tag.startsWith("android-v")) continue
            val version = tag.removePrefix("android-")
            if (parseVersion(version)?.get(4) != "") continue
            if (best != null && compareVersion(best.version, version) >= 0) continue
            val releaseUrl = obj.link("html_url") ?: DEFAULT_RELEASES_PAGE
            val notes = obj.notes("body")
            val assets = (obj["assets"] as? JsonArray).orEmpty().filterIsInstance<JsonObject>()
            fun matching(ending: String) = assets.find { it.field("name")?.contentOrNull == "FlyxMesh-android-$version$ending" }
            val asset = matching(suffix) ?: if (key == "arm64") matching("-universal.apk") else null
            val url = asset?.link("browser_download_url")
            val size = asset?.field("size")?.longOrNull ?: 0L
            val name = asset?.field("name")?.contentOrNull
            val sha = asset?.field("digest")?.contentOrNull?.lowercase()
                ?.takeIf { it.startsWith("sha256:") }?.removePrefix("sha256:")?.takeIf(sha256Pattern::matches)
            best = AppUpdateInfo(version, null, releaseUrl, notes, name, url, sha, size)
        }
        return best
    }
}
