package io.flyxmesh.android

import android.app.Application
import android.content.Context
import android.net.Uri
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import androidx.work.Constraints
import androidx.work.CoroutineWorker
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.NetworkType
import androidx.work.PeriodicWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import io.flyxmesh.android.core.*
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withContext
import java.util.concurrent.TimeUnit

class FlyxViewModel(application: Application) : AndroidViewModel(application) {
    private val app: Application get() = getApplication()
    val messages = MutableSharedFlow<String>(extraBufferCapacity = 8)
    val delays = MutableStateFlow<Map<String, Result<Int>>>(emptyMap())
    val testing = MutableStateFlow<Set<String>>(emptySet())
    val syncBusy = MutableStateFlow<Set<String>>(emptySet())
    val versions = MutableStateFlow<Map<ProxyEngine, String>>(emptyMap())
    val sites = MutableStateFlow<Map<String, Result<ProbeResult>>>(emptyMap())
    val siteBusy = MutableStateFlow<Set<String>>(emptySet())
    val domainTrace = MutableStateFlow<DomainTraceResult?>(null)
    val domainTraceBusy = MutableStateFlow(false)
    val exit = MutableStateFlow<Diagnostics.Exit?>(null)
    val exitFailure = MutableStateFlow<Throwable?>(null)
    val exitBusy = MutableStateFlow(false)
    val matrix = MutableStateFlow<Map<String, Map<String, ProbeResult?>>>(emptyMap())
    val matrixBusy = MutableStateFlow(false)
    val updateState = MutableStateFlow(AppUpdateState())
    private val probes = Semaphore(6)

    init {
        runAction("内核信息") { versions.value = withContext(Dispatchers.IO) { FlavorCoreBridge.versions() } }
        runAction("订阅同步") { syncDueFeeds(app) }
        checkUpdates(silent = true)
    }

    fun checkUpdates(silent: Boolean = false) {
        val current = updateState.value
        if (current.phase == UpdatePhase.CHECKING || current.phase == UpdatePhase.DOWNLOADING || current.phase == UpdatePhase.VERIFYING) return
        if (!silent) updateState.value = current.copy(phase = UpdatePhase.CHECKING, error = null, dismissed = false)
        viewModelScope.launch {
            runCatching { withContext(Dispatchers.IO) { AppUpdater.checkForUpdates() } }
                .onSuccess { info ->
                    if (info != null && AppUpdater.isUpdateAvailable(info)) {
                        updateState.value = AppUpdateState(phase = UpdatePhase.AVAILABLE, info = info, totalBytes = info.size)
                    } else if (!silent) {
                        updateState.value = AppUpdateState(phase = UpdatePhase.UP_TO_DATE, info = info)
                        notify("当前已是最新版本")
                    }
                }
                .onFailure { error ->
                    if (!silent) {
                        val message = error.localizedMessage ?: "检查更新失败"
                        updateState.value = current.copy(phase = UpdatePhase.ERROR, error = message)
                        notify(message)
                    }
                }
        }
    }

    fun downloadAndInstallUpdate() {
        val current = updateState.value
        val info = current.info ?: return
        if (current.phase == UpdatePhase.DOWNLOADING || current.phase == UpdatePhase.VERIFYING) return
        updateState.value = current.copy(phase = UpdatePhase.DOWNLOADING, downloadedBytes = 0L, totalBytes = info.size, error = null, dismissed = false)
        viewModelScope.launch {
            runCatching {
                withContext(Dispatchers.IO) {
                    AppUpdater.downloadAndVerify(app, info) { downloaded, total ->
                        updateState.value = updateState.value.copy(
                            phase = if (total > 0 && downloaded >= total) UpdatePhase.VERIFYING else UpdatePhase.DOWNLOADING,
                            downloadedBytes = downloaded,
                            totalBytes = total
                        )
                    }
                }
            }.onSuccess { apkFile ->
                updateState.value = updateState.value.copy(phase = UpdatePhase.READY, apkPath = apkFile.absolutePath, error = null)
                installDownloadedApk()
            }.onFailure { error ->
                val message = error.localizedMessage ?: "下载更新失败"
                updateState.value = updateState.value.copy(phase = UpdatePhase.ERROR, error = message)
                notify(message)
            }
        }
    }

    fun installDownloadedApk() {
        val path = updateState.value.apkPath ?: return
        val file = java.io.File(path)
        if (!file.exists()) {
            notify("安装包已失效，请重新下载")
            updateState.value = updateState.value.copy(phase = UpdatePhase.AVAILABLE, apkPath = null)
            return
        }
        runCatching { AppUpdater.launchInstaller(app, file) }
            .onSuccess { launched ->
                if (!launched) notify("请允许安装未知应用，返回后点击「立即安装」")
            }
            .onFailure { notify(it.localizedMessage ?: "无法启动安装器") }
    }

    fun dismissUpdateBanner() {
        updateState.value = updateState.value.copy(dismissed = true)
    }

    fun notify(message: String) { messages.tryEmit(message) }

    fun update(reload: Boolean = true, transform: (AppConfig) -> AppConfig) {
        try {
            FlyxState.update(transform)
            if (reload) FlyxVpnService.reload(app)
        } catch (error: Exception) {
            notify(error.localizedMessage ?: "无法保存设置")
        }
    }

    fun selectGroup(group: PolicyGroup, member: String?) {
        if (member != null && member !in group.members || group.type == GroupKind.DIRECT) return
        if (FlyxState.config.value.groupSelections[group.name] == member) return
        update(reload = false) {
            it.copy(groupSelections = if (member == null) it.groupSelections - group.name else it.groupSelections + (group.name to member))
        }
        FlyxVpnService.switch(app, group.name, member)
    }

    fun setInterruptOnSwitch(enabled: Boolean) {
        update(reload = false) { it.copy(interruptOnSwitch = enabled) }
    }

    fun saveNodeExclusions(feedID: String, keywords: List<String>) {
        update { config ->
            val normalized = NodeExclusions.normalize(keywords)
            val updated = config.copy(feeds = config.feeds.map { feed ->
                if (feed.id == feedID) feed.copy(excludeKeywords = normalized) else feed
            })
            updated.feeds.find { it.id == feedID }?.let(updated::validateRelayFilters)
            if (config.activeFeedID == feedID) updated.migrated() else updated
        }
    }

    fun setFeedRuleDisabled(rule: FeedRule, disabled: Boolean) {
        val signature = rule.signature()
        update { config ->
            val feed = config.activeFeed ?: return@update config
            val signatures = feed.disabledFeedRules - signature
            config.copy(disabledFeedRules = config.disabledFeedRules - signature, feeds = config.feeds.map {
                if (it.id != feed.id) it
                else it.copy(disabledFeedRules = if (disabled) signatures + signature else signatures)
            })
        }
    }

    fun chooseEngine(engine: ProxyEngine) {
        if (engine == FlyxState.config.value.engine) return
        if (!BuildConfig.HAS_FLYX_CORE && engine != ProxyEngine.HTTPS) {
            notify("此版本仅包含原生 HTTPS 内核")
            return
        }
        update { it.copy(engine = engine).migrated() }
    }

    fun saveNode(profile: ProxyProfile) {
        val node = try { profile.normalized().let { it.copy(id = it.id.ifBlank(ProxyProfile::newID)) } }
        catch (error: Exception) { notify(error.localizedMessage ?: "节点无效"); return }
        update { config ->
            val updated = if (config.profiles.any { it.id == node.id }) config.profiles.map { if (it.id == node.id) node else it }
            else config.profiles + node
            config.copy(profiles = updated).migrated()
        }
    }

    fun importLinks(value: String, onSuccess: () -> Unit) = runAction("导入节点") {
        val nodes = withContext(Dispatchers.Default) { ShareURIParser.parseList(value) }
        update { config ->
            val known = config.profiles.map { it.id }.toSet()
            val next = config.copy(profiles = config.profiles + nodes.filterNot { it.id in known })
            next.activateFeed(null)
        }
        notify("读取了 ${nodes.size} 个节点")
        onSuccess()
    }

    fun test(nodes: List<ProxyProfile>) {
        val config = FlyxState.config.value
        val pending = nodes.distinctBy { it.id }.filter { it.id !in testing.value }
        if (pending.isEmpty()) return
        testing.value += pending.map { it.id }.toSet()
        runAction("延迟测试") {
            try {
                coroutineScope {
                    pending.map { node -> async {
                        val result = try {
                            val ms = probes.withPermit {
                                withContext(Dispatchers.IO) {
                                    FlyxVpnService.liveDelay(node, config.testURL)
                                        ?: FlavorCoreBridge.delay(config, node, config.testURL)
                                }
                            }
                            check(ms > 0) { "未取得延迟数据" }
                            Result.success(ms)
                        } catch (cancel: CancellationException) {
                            throw cancel
                        } catch (error: Exception) {
                            Result.failure(error)
                        }
                        delays.value += (node.id to result)
                        testing.value -= node.id
                    } }.awaitAll()
                }
            } finally {
                testing.value -= pending.map { it.id }.toSet()
            }
        }
    }

    fun bandwidth(node: ProxyProfile) = runAction("带宽测试") {
        val config = FlyxState.config.value
        val result = probes.withPermit { withContext(Dispatchers.IO) {
            FlavorCoreBridge.diagnostic(config, node) {
                Diagnostics.probe("https://speed.cloudflare.com/__down?bytes=2097152", it, 10_000, 2 shl 20)
            }
        } }
        check(result.bytes > 0) { "未收到测速数据" }
        notify("${node.name} · ${byteCount(result.bytesPerSecond)}/s")
    }

    fun pull(link: String, format: SubscriptionFormat?, feed: SubscriptionFeed? = null, done: () -> Unit = {}) {
        val key = feed?.id ?: link.trim()
        if (key in syncBusy.value) return
        syncBusy.value += key
        runAction("订阅同步") {
            try {
                withContext(Dispatchers.IO) { syncFeed(app, link, format, feed) }
                notify("订阅已更新")
                done()
            } finally {
                syncBusy.value -= key
            }
        }
    }

    fun importOffline(text: String?, file: Uri?, format: SubscriptionFormat?, done: () -> Unit) = runAction("离线导入") {
        val input = withContext(Dispatchers.IO) {
            val document = text ?: requireNotNull(app.contentResolver.openInputStream(requireNotNull(file))) { "无法打开文件" }
                .use { it.readLimited(8 shl 20).decodeToString(throwOnInvalidSequence = true) }
            SubscriptionService().importOffline(document, format).also(FlyxState::apply)
        }
        FlyxVpnService.reload(app)
        notify("已导入 ${input.profiles.size} 个节点")
        done()
    }

    fun exportBackup(file: Uri, includeSecrets: Boolean) = runAction("导出备份") {
        val config = FlyxState.config.value
        withContext(Dispatchers.IO) {
            val backup = BackupService.export(config, includeSecrets)
            requireNotNull(app.contentResolver.openOutputStream(file, "wt")) { "无法写入备份文件" }
                .use { it.write(backup.toByteArray()) }
        }
        notify("备份已导出")
    }

    fun importBackup(file: Uri) = runAction("导入备份") {
        var skippedOffline = 0
        withContext(Dispatchers.IO) {
            val document = requireNotNull(app.contentResolver.openInputStream(file)) { "无法读取备份文件" }
                .use { it.readLimited(BackupService.LIMIT).decodeToString(throwOnInvalidSequence = true) }
            FlyxState.update { BackupService.import(document, it) { count -> skippedOffline = count } }
        }
        FlyxVpnService.reload(app)
        notify(if (skippedOffline == 0) "备份已导入" else "备份已导入，跳过 $skippedOffline 个本机不存在的离线订阅")
    }

    fun checkExit() {
        if (exitBusy.value) return
        exitBusy.value = true
        exitFailure.value = null
        runAction("出口查询") {
            try {
                exit.value = withContext(Dispatchers.IO) { Diagnostics.exit(activePort()) }
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (error: Exception) {
                exitFailure.value = error
            } finally {
                exitBusy.value = false
            }
        }
    }

    fun checkSites(targets: List<Diagnostics.Site>) {
        val pending = targets.filter { it.name !in siteBusy.value }
        siteBusy.value += pending.map { it.name }.toSet()
        val port = activePort()
        runAction("站点检测") {
            coroutineScope {
                pending.map { target -> async {
                    try {
                        val result = try {
                            Result.success(probes.withPermit { withContext(Dispatchers.IO) { Diagnostics.probe(target.url, port) } })
                        } catch (cancel: CancellationException) {
                            throw cancel
                        } catch (error: Exception) {
                            Result.failure(error)
                        }
                        sites.value += (target.name to result)
                    } finally {
                        siteBusy.value -= target.name
                    }
                } }.awaitAll()
            }
        }
    }

    fun traceDomain(target: String) {
        if (domainTraceBusy.value) return
        val config = FlyxState.config.value
        val status = FlyxState.status.value.fresh()
        val live = status.takeIf { it.matchesRunningConfig(config) }
        domainTrace.value = null
        domainTraceBusy.value = true
        runAction("域名链路诊断") {
            try {
                domainTrace.value = withContext(Dispatchers.IO) {
                    Diagnostics.traceDomain(target, config, live?.localProxyPort, live?.policyMembers.orEmpty())
                }
            } finally {
                domainTraceBusy.value = false
            }
        }
    }

    fun compare(nodes: List<ProxyProfile>, targets: List<Diagnostics.Site>) {
        if (matrixBusy.value || nodes.isEmpty()) return
        val config = FlyxState.config.value
        matrixBusy.value = true
        matrix.value = emptyMap()
        runAction("节点对比") {
            try {
                coroutineScope {
                    nodes.map { node -> async {
                        val results = probes.withPermit { withContext(Dispatchers.IO) {
                            runCatching {
                                FlavorCoreBridge.diagnostic(config, node) { port ->
                                    targets.associate { site ->
                                        site.name to runCatching { Diagnostics.probe(site.url, port) }.getOrNull()
                                    }
                                }
                            }.getOrElse { targets.associate { it.name to null } }
                        } }
                        matrix.value += (node.id to results)
                    } }.awaitAll()
                }
            } finally {
                matrixBusy.value = false
            }
        }
    }

    private fun activePort(): Int? = FlyxState.status.value.fresh().localProxyPort

    private fun runAction(title: String, block: suspend () -> Unit) {
        viewModelScope.launch {
            try { block() }
            catch (cancel: CancellationException) { throw cancel }
            catch (error: Exception) {
                val message = error.localizedMessage.orEmpty().replace(Regex("https?://[^\\s]+"), "链接")
                notify("$title · ${message.ifBlank { "操作失败" }}")
            } catch (_: LinkageError) { notify("$title · 无法加载代理内核") }
        }
    }
}

private val syncing = Semaphore(1)

private suspend fun syncFeed(context: Context, link: String, format: SubscriptionFormat?, feed: SubscriptionFeed?) {
    syncing.withPermit {
        val canonical = subscriptionURI(link).toASCIIString()
        val previous = feed ?: FlyxState.config.value.feeds.find { it.url == canonical }
        try {
            val detected = format ?: when (previous?.kind) {
                "flyx" -> SubscriptionFormat.PXLOCAL
                "clash" -> SubscriptionFormat.CLASH
                "singbox" -> SubscriptionFormat.SINGBOX
                "base64" -> SubscriptionFormat.BASE64
                else -> null
            }
            val imported = SubscriptionService().pull(canonical, detected, previous)
            if (previous != null && FlyxState.config.value.feeds.none { it.id == previous.id }) return
            FlyxState.apply(imported)
            runCatching { FlyxVpnService.reload(context) }
                .onFailure { FlyxState.log("warn", "订阅已保存，无法请求内核更新") }
            imported.formatErrors.values.forEach { FlyxState.log("warn", it) }
        } catch (error: Exception) {
            if (error is CancellationException) throw error
            val message = error.localizedMessage.orEmpty().replace(Regex("https?://[^\\s]+"), "链接").take(240)
            if (previous != null) FlyxState.update { config -> config.copy(feeds = config.feeds.map {
                if (it.id == previous.id) it.copy(attemptedAt = swiftDateNow(), syncError = message.ifBlank { "同步失败" }) else it
            }) }
            throw error
        }
    }
}

private suspend fun syncDueFeeds(context: Context) = withContext(Dispatchers.IO) {
    val now = swiftDateNow()
    val due = FlyxState.config.value.feeds.filter {
        val hours = (it.meta?.updateIntervalHours ?: 24.0).coerceIn(1.0, 168.0)
        it.url != null && it.autoSync && now - (it.attemptedAt ?: it.syncedAt ?: 0.0) >= hours * 3600
    }
    due.forEach { feed ->
        try { syncFeed(context, requireNotNull(feed.url), null, feed) }
        catch (cancel: CancellationException) { throw cancel }
        catch (_: Exception) { FlyxState.log("warn", "${feed.name} · 自动同步失败") }
    }
}

class SubscriptionSyncWorker(context: Context, parameters: WorkerParameters) : CoroutineWorker(context, parameters) {
    override suspend fun doWork(): Result {
        syncDueFeeds(applicationContext)
        return Result.success()
    }

    companion object {
        fun schedule(context: Context) {
            val work = PeriodicWorkRequestBuilder<SubscriptionSyncWorker>(1, TimeUnit.HOURS)
                .setConstraints(Constraints.Builder().setRequiredNetworkType(NetworkType.CONNECTED).build()).build()
            WorkManager.getInstance(context).enqueueUniquePeriodicWork("flyxmesh-subscriptions", ExistingPeriodicWorkPolicy.KEEP, work)
        }
    }
}
