package io.flyxmesh.android.core

import java.net.URI

// HTTP 4xx confirms that the endpoint responded, but not that the site is usable.
// Keep this distinction local to site checks. Node latency tests have different criteria.
enum class SiteOutcome { PASSED, RESTRICTED, FAILED }

enum class SiteRestriction(val label: String, val explanation: String) {
    REGION("地区受限", "站点提示当前地区不可用。"),
    CHALLENGE("需要验证", "站点要求完成浏览器验证，检测请求无法确认可用性。"),
    REDIRECT("跳转受限", "站点跳转到了限制访问页面。"),
    UNEXPECTED("异常跳转", "连通检测被重定向，可能需要先完成网络登录。"),
    PROXY_AUTH("代理认证", "代理要求身份验证，尚未确认目标站点是否可用。"),
    THROTTLED("请求频繁", "站点暂时限制请求频率，请稍后重试。")
}

// Only keep a classification. Redirects and response text can contain signed URLs or identifiers.
internal fun siteRestriction(site: String, status: Int, location: String?, mitigation: String?, body: String): SiteRestriction? {
    val next = if (status in 300..399 && location != null) runCatching {
        val url = URI(location.trim())
        (url.path.orEmpty() + "?" + url.query.orEmpty()).lowercase()
    }.getOrNull().orEmpty() else ""
    val text = body.lowercase()
    val region = listOf("unsupported_country", "country_not_supported", "region_not_supported", "unsupported_region",
        "unsupported region", "not available in your country", "not available in your region", "geo-block")
    return when {
        status == 407 -> SiteRestriction.PROXY_AUTH
        status == 451 || region.any { it in next || it in text } -> SiteRestriction.REGION
        mitigation?.substringBefore(';')?.trim().equals("challenge", ignoreCase = true) ||
            (status == 403 || status == 503) && "just a moment" in text -> SiteRestriction.CHALLENGE
        status == 429 -> SiteRestriction.THROTTLED
        site in listOf("Claude", "Netflix") && listOf("unavailable", "unsupported", "/faq", "not available")
            .any { it in next } -> SiteRestriction.REGION
        listOf("blocked", "unavailable", "unsupported").any { it in next } -> SiteRestriction.REDIRECT
        site in listOf("Google", "YouTube", "Apple") && status in 300..399 -> SiteRestriction.UNEXPECTED
        else -> null
    }
}

val ProbeResult?.siteOutcome: SiteOutcome
    get() = when {
        this == null -> SiteOutcome.FAILED
        restriction != null || status in 400..499 -> SiteOutcome.RESTRICTED
        status in 200..399 -> SiteOutcome.PASSED
        else -> SiteOutcome.FAILED
    }

data class ProbeSummary(val passed: Int, val restricted: Int, val failed: Int, val medianMs: Int?) {
    val completed get() = passed + restricted + failed
    val issues get() = restricted + failed

    companion object {
        fun of(results: Collection<ProbeResult?>): ProbeSummary {
            val passed = results.count { it.siteOutcome == SiteOutcome.PASSED }
            val restricted = results.count { it.siteOutcome == SiteOutcome.RESTRICTED }
            val times = results.mapNotNull { result ->
                result?.delay?.takeIf { result.siteOutcome == SiteOutcome.PASSED && it >= 0 }
            }.sorted()
            val median = if (times.isEmpty()) null else {
                val high = times[times.size / 2]
                val low = times[(times.size - 1) / 2]
                high - (high - low) / 2
            }
            return ProbeSummary(passed, restricted, results.size - passed - restricted, median)
        }
    }
}

data class NodeComparison(val node: ProxyProfile, val results: Map<String, ProbeResult?>) {
    val summary = ProbeSummary.of(results.values)

    companion object {
        const val LIMIT = 8
        val targets = Diagnostics.sites.filter { it.name in setOf("Google", "YouTube", "GitHub", "ChatGPT", "Claude", "Netflix") }

        // Keep selection order on a tie, regardless of which request finished first.
        fun ranked(rows: List<NodeComparison>, site: String? = null): List<NodeComparison> =
            rows.sortedWith(compareBy<NodeComparison> { row ->
                site?.let { row.results[it] }?.takeIf { it.siteOutcome == SiteOutcome.PASSED && it.delay >= 0 }?.delay
                    ?: Int.MAX_VALUE
            }.thenByDescending { it.summary.passed }.thenBy { it.summary.medianMs ?: Int.MAX_VALUE })
    }
}
