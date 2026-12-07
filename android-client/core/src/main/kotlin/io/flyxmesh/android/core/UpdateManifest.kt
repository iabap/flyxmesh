package io.flyxmesh.android.core

import kotlinx.serialization.json.*
import java.net.URI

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
    const val DEFAULT_RELEASES_API = "https://api.github.com/repos/iabap/flyxmesh/releases?per_page=30"
    const val DEFAULT_RELEASES_PAGE = "https://github.com/iabap/flyxmesh/releases"

    private val semver = Regex("""^[vV]?(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.-]+))?""")

    fun pickAndroidAssetKey(hasCore: Boolean, abi: String): String = when {
        !hasCore -> "https-only"
        abi.equals("arm64-v8a", ignoreCase = true) || abi.equals("arm64", ignoreCase = true) -> "arm64"
        else -> "universal"
    }

    /** Returns negative if [latest] is newer than [current]. */
    fun compareVersion(current: String, latest: String): Int {
        val left = semver.find(current.trim()) ?: return 0
        val right = semver.find(latest.trim()) ?: return 0
        for (i in 1..3) {
            val diff = left.groupValues[i].toInt().compareTo(right.groupValues[i].toInt())
            if (diff != 0) return diff
        }
        val lPre = left.groupValues[4]
        val rPre = right.groupValues[4]
        return when {
            lPre == rPre -> 0
            lPre.isEmpty() -> 1
            rPre.isEmpty() -> -1
            else -> lPre.compareTo(rPre)
        }
    }

    fun isNewer(currentVersion: String, currentCode: Int, latestVersion: String, latestCode: Int?): Boolean {
        if (latestCode != null && latestCode > currentCode) return true
        return compareVersion(currentVersion, latestVersion) < 0
    }

    fun isTrustedDownloadUrl(url: String, manifestUrl: String = DEFAULT_MANIFEST_URL): Boolean {
        val uri = runCatching { URI(url.trim()) }.getOrNull() ?: return false
        val host = uri.host?.lowercase() ?: return false
        if (!uri.scheme.equals("https", ignoreCase = true) || uri.userInfo != null) return false
        if (host == "github.com" || host == "githubusercontent.com" || host.endsWith(".githubusercontent.com")) return true
        val manifestHost = runCatching { URI(manifestUrl.trim()).host?.lowercase() }.getOrNull()
        return manifestHost != null && host == manifestHost
    }

    fun parseAndroidManifest(
        body: String,
        hasCore: Boolean,
        abi: String,
        manifestUrl: String = DEFAULT_MANIFEST_URL
    ): AppUpdateInfo? {
        val root = runCatching { Json.parseToJsonElement(body).jsonObject }.getOrNull() ?: return null
        val android = root["android"]?.jsonObject ?: return null
        val version = android["version"]?.jsonPrimitive?.contentOrNull?.takeIf { semver.containsMatchIn(it) } ?: return null
        val versionCode = android["version_code"]?.jsonPrimitive?.intOrNull
        val releaseUrl = android["release_url"]?.jsonPrimitive?.contentOrNull?.takeIf(String::isNotBlank) ?: DEFAULT_RELEASES_PAGE
        val notes = android["notes"]?.jsonPrimitive?.contentOrNull.orEmpty().trim()
        val assets = android["assets"]?.jsonObject
        val preferred = pickAndroidAssetKey(hasCore, abi)
        val asset = assets?.get(preferred)?.jsonObject
            ?: if (preferred == "arm64") assets?.get("universal")?.jsonObject else null
        val rawUrl = asset?.get("url")?.jsonPrimitive?.contentOrNull?.takeIf { isTrustedDownloadUrl(it, manifestUrl) }
        val sha = asset?.get("sha256")?.jsonPrimitive?.contentOrNull?.lowercase()?.takeIf { it.matches(Regex("[0-9a-f]{64}")) }
        val size = asset?.get("size")?.jsonPrimitive?.longOrNull ?: 0L
        val name = asset?.get("name")?.jsonPrimitive?.contentOrNull
        return AppUpdateInfo(version, versionCode, releaseUrl, notes, name, rawUrl, sha, size)
    }

    fun parseGitHubAndroidReleases(body: String, hasCore: Boolean, abi: String): AppUpdateInfo? {
        val releases = runCatching { Json.parseToJsonElement(body).jsonArray }.getOrNull() ?: return null
        val key = pickAndroidAssetKey(hasCore, abi)
        val suffix = "-$key.apk"
        for (entry in releases) {
            val obj = entry.jsonObject
            if (obj["draft"]?.jsonPrimitive?.booleanOrNull == true || obj["prerelease"]?.jsonPrimitive?.booleanOrNull == true) continue
            val tag = obj["tag_name"]?.jsonPrimitive?.contentOrNull ?: continue
            if (!tag.startsWith("android-v")) continue
            val version = tag.removePrefix("android-")
            if (!semver.containsMatchIn(version)) continue
            val releaseUrl = obj["html_url"]?.jsonPrimitive?.contentOrNull ?: DEFAULT_RELEASES_PAGE
            val notes = obj["body"]?.jsonPrimitive?.contentOrNull.orEmpty().trim()
            val assets = obj["assets"]?.jsonArray.orEmpty().mapNotNull { runCatching { it.jsonObject }.getOrNull() }
            val asset = assets.find { it["name"]?.jsonPrimitive?.contentOrNull?.endsWith(suffix) == true }
                ?: if (key == "arm64") assets.find { it["name"]?.jsonPrimitive?.contentOrNull?.endsWith("-universal.apk") == true } else null
            val url = asset?.get("browser_download_url")?.jsonPrimitive?.contentOrNull?.takeIf { isTrustedDownloadUrl(it) }
            val size = asset?.get("size")?.jsonPrimitive?.longOrNull ?: 0L
            val name = asset?.get("name")?.jsonPrimitive?.contentOrNull
            return AppUpdateInfo(version, null, releaseUrl, notes, name, url, null, size)
        }
        return null
    }
}
