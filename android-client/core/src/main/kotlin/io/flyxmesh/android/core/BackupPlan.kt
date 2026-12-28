package io.flyxmesh.android.core

import java.time.Instant

/** The review UI only needs counts and settings, never subscription links, packages or credentials. */
class BackupPlan internal constructor(
    private val original: AppConfig,
    candidate: AppConfig,
    adjust: (AppConfig) -> AppConfig,
    val includesSecrets: Boolean,
    val exportedAt: Instant? = null,
    val replacesAll: Boolean = false,
    val legacy: Boolean = false,
    val skippedOffline: Int = 0,
    val feedsUpdated: Int = 0,
    val manualUpdated: Int = 0,
    val hasDesktopDNS: Boolean = false
) {
    class Snapshot internal constructor(config: AppConfig) {
        val engine = config.engine
        val mode = config.mode
        val manual = config.profiles.count { it.feed.isEmpty() }
        val feeds = config.feeds.size
        val rules = config.customRules.size
        val appMode = config.perAppMode
        val apps = config.perAppPackages.size
        val httpPort = config.settings.httpPort
        val socksPort = config.settings.socksPort
        val fallback = config.ruleFallback
        val bypass = RuleEngine.bypassEntries(config.settings.proxyBypass).size
        val autoFailover = config.autoFailover
        val interruptOnSwitch = config.interruptOnSwitch
        val delayPreset = config.delayTarget?.preset
        val insecure = config.delayTarget?.insecure == true
    }

    private val next = adjust(candidate)
    val before = Snapshot(original)
    val after = Snapshot(next)
    val engineAdjusted = candidate.engine != after.engine
    val rulesChanged = original.customRules != next.customRules
    val manualChanged = (replacesAll || manualUpdated > 0 || before.manual != after.manual) &&
        original.profiles.filter { it.feed.isEmpty() } != next.profiles.filter { it.feed.isEmpty() }
    val feedsChanged = original.feeds != next.feeds
    val bypassChanged = original.settings.proxyBypass != next.settings.proxyBypass
    val delayChanged = original.delayTarget?.url != next.delayTarget?.url
    val appsChanged = before.appMode != after.appMode || original.perAppPackages != next.perAppPackages
    val feedsRemoved = if (replacesAll) {
        val ids = next.feeds.mapTo(hashSetOf()) { it.id }
        original.feeds.count { it.id !in ids }
    } else 0
    val manualRemoved = if (replacesAll) {
        val ids = next.profiles.filter { it.feed.isEmpty() }.mapTo(hashSetOf()) { it.id }
        original.profiles.count { it.feed.isEmpty() && it.id !in ids }
    } else 0

    fun isCurrent(current: AppConfig) = current === original || current == original

    /** Re-check under the same lock that commits the config. No file is reopened after review. */
    fun applyTo(current: AppConfig, keepAppScope: Boolean = false): AppConfig {
        require(isCurrent(current)) { "当前配置已变化，请重新预览备份" }
        return if (keepAppScope && appsChanged) {
            next.copy(perAppMode = original.perAppMode, perAppPackages = original.perAppPackages)
        } else next
    }
}
