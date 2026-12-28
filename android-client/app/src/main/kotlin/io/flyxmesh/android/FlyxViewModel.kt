package io.flyxmesh.android

import android.app.Application
import android.content.Context
import android.net.Uri
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateSetOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.setValue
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
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.job
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withContext
import java.util.concurrent.TimeUnit

enum class SyncStep { QUEUED, DOWNLOADING, SAVING }

class FlyxViewModel(application: Application) : AndroidViewModel(application) {
    private val app: Application get() = getApplication()
    val messages = MutableSharedFlow<String>(extraBufferCapacity = 8)
    val delays = MutableStateFlow<Map<String, Result<Int>>>(emptyMap())
    val testing = MutableStateFlow<Set<String>>(emptySet())
    val testProgress = MutableStateFlow<LatencyBatch.Summary?>(null)
    val testResult = MutableStateFlow<LatencyBatch.Summary?>(null)
    // Snapshot maps expose immutable views without copying the whole subscription
    // for each completed probe. All mutations and publications run on Main.
    private val measured = mutableStateMapOf<String, Result<Int>>()
    private val inFlight = mutableStateSetOf<String>()
    private var batch: LatencyBatch? = null
    private var batchJob: Job? = null
    private var batchPending: Set<String> = emptySet()
    private var publishJob: Job? = null
    private val testJobs = mutableSetOf<Job>()
    val bandwidths = MutableStateFlow<Map<String, ProbeResult>>(emptyMap())
    val bandwidthNode = MutableStateFlow<String?>(null)
    private var bandwidthJob: Job? = null
    val favoriteKeys = FlyxState.favorites
    internal var connectionReview by mutableStateOf(ConnectionReview())
        private set
    internal val trafficInspection = TrafficInspection()
    val syncBusy = MutableStateFlow<Map<String, SyncStep>>(emptyMap())
    val subscriptionFormKey = MutableStateFlow<String?>(null)
    private val downloads = mutableMapOf<String, Job>()
    // A draft may contain a token. Keep it out of activity and navigation saved-state bundles.
    val subscriptionDraft = MutableStateFlow("")
    internal var delayDraft: DelayEditDraft? = null
    val nodeDraft = MutableStateFlow<NodeDraft?>(null)
    val shareDraft = MutableStateFlow("")
    val offlineDraft = MutableStateFlow("")
    val backupPreview = MutableStateFlow<BackupPlan?>(null)
    val backupBusy = MutableStateFlow(false)
    // The picker can outlive an Activity. Never save credentials to the instance-state bundle
    // or rebuild an authorized export from a different configuration when it returns.
    private var pendingExport: ByteArray? = null
    val versions = MutableStateFlow<Map<ProxyEngine, String>>(emptyMap())
    val sites = MutableStateFlow<Map<String, Result<ProbeResult>>>(emptyMap())
    val siteBusy = MutableStateFlow<Set<String>>(emptySet())
    val siteBatchSize = MutableStateFlow(0)
    val customSite = MutableStateFlow<Diagnostics.Site?>(null)
    private var siteJob: Job? = null
    private var diagnosticRevision = 0L
    val domainTrace = MutableStateFlow<DomainTraceResult?>(null)
    val domainTraceBusy = MutableStateFlow(false)
    private var traceJob: Job? = null
    val exit = MutableStateFlow<Diagnostics.Exit?>(null)
    val exitFailure = MutableStateFlow<Throwable?>(null)
    val exitBusy = MutableStateFlow(false)
    val matrix = MutableStateFlow<List<NodeComparison>>(emptyList())
    val matrixBusy = MutableStateFlow(false)
    val matrixSelection = MutableStateFlow<List<String>>(emptyList())
    val matrixTotal = MutableStateFlow(0)
    private var comparisonJob: Job? = null
    private val comparisonSlots = Semaphore(3)
    val updateState = MutableStateFlow(AppUpdateState())
    private var updateJob: Job? = null
    private var beforeUpdate: AppUpdateState? = null
    private val probes = Semaphore(6)

    init {
        viewModelScope.launch {
            var previous = FlyxState.config.value
            FlyxState.config.collect { config ->
                val changedTarget = previous.engine != config.engine || previous.delayTarget?.url != config.delayTarget?.url
                val changedNodes = previous.profiles != config.profiles
                val catalogChanged = !config.sameProbeSource(previous)
                if (changedTarget || catalogChanged) invalidateTests()
                if (catalogChanged) cancelBandwidth()
                val sourceChanged = previous.engine != config.engine || previous.activeFeedID != config.activeFeedID
                if (sourceChanged) {
                    connectionReview = ConnectionReview()
                    trafficInspection.reset()
                }
                if (sourceChanged || previous.mode != config.mode || previous.active != config.active ||
                    previous.groupSelections != config.groupSelections || previous.customRules != config.customRules ||
                    previous.disabledFeedRules != config.disabledFeedRules || previous.ruleFallback != config.ruleFallback ||
                    previous.settings != config.settings || !previous.sameActiveFeed(config) ||
                    (changedNodes && previous.sourceNodes != config.sourceNodes)) {
                    invalidateDiagnostics()
                }
                if (catalogChanged) {
                    cancelComparison()
                    matrix.value = emptyList()
                    matrixTotal.value = 0
                    if (sourceChanged) matrixSelection.value = emptyList()
                    else setComparisonSelection(matrixSelection.value)
                }
                if (previous.engine != config.engine) bandwidths.value = emptyMap()
                if (changedTarget) {
                    measured.clear()
                    delays.value = emptyMap()
                }
                if (catalogChanged && (measured.isNotEmpty() || bandwidths.value.isNotEmpty()) && previous.hasRelayNodes) {
                    val relayed = previous.activeProfiles.filterNot { it.standalone }.mapTo(hashSetOf()) { it.id }
                    measured.keys.removeAll(relayed)
                    delays.value = measured.toMap()
                    bandwidths.value = bandwidths.value.filterKeys { it !in relayed }
                }
                if (changedNodes) {
                    val byID = config.profiles.associateBy { it.id }
                    val unchanged = previous.profiles.filter { it == byID[it.id] }.mapTo(hashSetOf()) { it.id }
                    measured.keys.retainAll(unchanged)
                    delays.value = measured.toMap()
                    bandwidths.value = bandwidths.value.filterKeys { it in unchanged }
                    val feeds = config.feeds.mapTo(hashSetOf()) { it.id }
                    val removed = previous.profiles.filter { it.id !in byID && it.feed !in feeds }
                    if (removed.isNotEmpty() && favoriteKeys.value.isNotEmpty()) {
                        FlyxState.removeFavorites(removed)
                    }
                }
                previous = config
            }
        }
        viewModelScope.launch {
            var previous = FlyxState.status.value
            FlyxState.status.collect { next ->
                val sessionChanged = previous.state != next.state || previous.startedAt != next.startedAt
                // A paused connection list can be reviewed after disconnect.
                // A new session must never display the previous session's entries.
                if (sessionChanged && next.state != TunnelState.STOPPED) connectionReview = ConnectionReview()
                if (sessionChanged ||
                    previous.engine != next.engine || previous.mode != next.mode ||
                    previous.activeFeedID != next.activeFeedID || previous.activeNodeID != next.activeNodeID ||
                    previous.activeNodeName != next.activeNodeName || previous.policyMembers != next.policyMembers ||
                    previous.localProxyPort != next.localProxyPort) {
                    trafficInspection.reset(clearDirection = sessionChanged)
                    invalidateDiagnostics()
                }
                previous = next
            }
        }
        runAction("内核信息") { versions.value = withContext(Dispatchers.IO) { FlavorCoreBridge.versions() } }
        runAction("订阅同步") { syncDueFeeds(app) }
        checkUpdates(silent = true)
    }

    fun checkUpdates(silent: Boolean = false) {
        val previous = updateState.value
        if (previous.inProgress || (silent && (updateJob != null || previous.phase != UpdatePhase.IDLE))) return
        if (!silent) updateState.value = previous.copy(phase = UpdatePhase.CHECKING, error = null)
        startUpdateJob(previous, silent) {
            val result = httpTransfer { AppUpdater.checkForUpdates(it) }
            ensureActive()
            if (!silent || result.hasUpdate) {
                val samePackage = previous.phase == UpdatePhase.READY && previous.info?.sha256 != null && result.info != null &&
                    previous.info.sha256 == result.info.sha256 && previous.info.version == result.info.version &&
                    previous.info.versionCode == result.info.versionCode && previous.apkPath != null &&
                    java.io.File(previous.apkPath).isFile
                updateState.value = if (samePackage && result.hasUpdate) result.copy(
                    phase = UpdatePhase.READY, apkPath = previous.apkPath,
                    downloadedBytes = previous.downloadedBytes, totalBytes = previous.totalBytes
                ) else result
            }
        }
    }

    fun downloadUpdate() {
        val previous = updateState.value
        val info = previous.info ?: return
        if (previous.phase != UpdatePhase.AVAILABLE && previous.phase != UpdatePhase.DOWNLOAD_FAILED) return
        UpdatePackage.blockedReason(info, BuildConfig.VERSION_CODE)?.let { notify(it); return }
        updateState.value = previous.copy(
            phase = UpdatePhase.DOWNLOADING, downloadedBytes = 0L, totalBytes = info.size,
            apkPath = null, error = null, dismissed = false
        )
        startUpdateJob(previous, download = true) {
            val owner = this
            val apkFile = httpTransfer(discard = { file: java.io.File -> file.delete() }) { transfer ->
                AppUpdater.downloadAndVerify(app, info, transfer) { downloaded, total, verifying ->
                    viewModelScope.launch {
                        if (updateJob === owner && owner.isActive) {
                            updateState.value = updateState.value.copy(
                                phase = if (verifying) UpdatePhase.VERIFYING else UpdatePhase.DOWNLOADING,
                                downloadedBytes = downloaded, totalBytes = total
                            )
                        }
                    }
                }
            }
            ensureActive()
            updateState.value = updateState.value.copy(phase = UpdatePhase.READY, apkPath = apkFile.absolutePath)
        }
    }

    private fun startUpdateJob(
        previous: AppUpdateState, silent: Boolean = false, download: Boolean = false,
        task: suspend Job.() -> Unit
    ) {
        // Manual checks supersede the startup request. Only the active job may publish a result.
        updateJob?.cancel()
        beforeUpdate = previous
        val next = viewModelScope.launch(start = CoroutineStart.LAZY) {
            val owner = currentCoroutineContext().job
            try {
                owner.task()
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (failure: Exception) {
                if (updateJob === owner && !silent) {
                    val message = when (failure) {
                        is UpdateFailure -> failure.message
                        is java.net.SocketTimeoutException -> "请求超时，请检查网络后重试"
                        else -> if (download) "下载失败，请检查网络和剩余空间后重试" else "无法检查更新，请检查网络后重试"
                    }
                    updateState.value = when {
                        download -> previous.copy(phase = UpdatePhase.DOWNLOAD_FAILED, error = message, dismissed = false)
                        previous.hasUpdate -> previous.copy(error = message)
                        else -> previous.copy(phase = UpdatePhase.ERROR, error = message)
                    }
                }
            } finally {
                if (updateJob === owner) {
                    updateJob = null
                    beforeUpdate = null
                }
            }
        }
        updateJob = next
        next.start()
    }

    fun cancelUpdate() {
        val previous = beforeUpdate ?: return
        if (!updateState.value.inProgress) return
        val job = updateJob
        updateJob = null
        beforeUpdate = null
        job?.cancel()
        updateState.value = previous
    }

    fun installDownloadedApk() {
        val current = updateState.value
        if (current.phase != UpdatePhase.READY) return
        val path = current.apkPath ?: return
        val file = java.io.File(path)
        if (!file.isFile || file.length() == 0L || (current.totalBytes > 0 && file.length() != current.totalBytes)) {
            updateState.value = current.copy(phase = UpdatePhase.AVAILABLE, apkPath = null, error = "安装包已失效，请重新下载")
            return
        }
        runCatching { AppUpdater.launchInstaller(app, file) }
            .onSuccess { launched ->
                updateState.value = current.copy(
                    error = if (launched) null else "请允许 FlyxMesh 安装应用，返回后再点「立即安装」。"
                )
            }
            .onFailure {
                updateState.value = current.copy(error = "无法启动系统安装器，请确认安装权限或查看发布页。")
            }
    }

    fun dismissUpdateBanner() {
        updateState.value = updateState.value.copy(dismissed = true)
    }

    fun notify(message: String) { messages.tryEmit(message) }

    fun update(reload: Boolean = true, transform: (AppConfig) -> AppConfig): Boolean {
        return try {
            FlyxState.update(transform)
            if (reload) FlyxVpnService.reload(app)
            true
        } catch (error: Exception) {
            notify(error.localizedMessage ?: "无法保存设置")
            false
        }
    }

    private fun readyToSwitch(): Boolean {
        if (FlyxState.status.value.state != TunnelState.STARTING) return true
        notify("正在连接，请稍后再切换")
        return false
    }

    fun selectNode(source: AppConfig, node: ProxyProfile): Boolean {
        if (!readyToSwitch()) return false
        if (FlyxState.config.value == source && source.active == node.id) return true
        return update { it.withNodeSelection(source, node) }
    }

    fun chooseQuickNode(selection: QuickNodeSelection, node: ProxyProfile): Boolean {
        if (!readyToSwitch()) return false
        val group = selection.group
        val saved = update(reload = group == null) { current ->
            require(selection.allows(node, current)) { "配置已变更，请重新选择节点" }
            if (group == null) current.withNodeSelection(selection.source, node)
            else current.withGroupSelection(selection.source, group, node.name)
        }
        if (saved && group != null) FlyxVpnService.switch(app, group.name, node.name)
        return saved
    }

    fun selectGroup(source: AppConfig, group: PolicyGroup, member: String?): Boolean {
        if (!readyToSwitch()) return false
        var changed = false
        val saved = update(reload = false) { current ->
            changed = current.groupSelections[group.name] != member
            current.withGroupSelection(source, group, member)
        }
        if (saved && changed) FlyxVpnService.switch(app, group.name, member)
        return saved
    }

    fun setInterruptOnSwitch(enabled: Boolean) {
        update(reload = false) { it.copy(interruptOnSwitch = enabled) }
    }

    fun saveNodeExclusions(feedID: String, original: List<String>, keywords: List<String>): Boolean {
        if (original == keywords) return true
        return update(reload = FlyxState.config.value.activeFeedID == feedID) { config ->
            require(config.feeds.find { it.id == feedID }?.excludeKeywords == original) {
                "订阅或过滤条件已变更，请重新打开节点过滤"
            }
            val normalized = NodeExclusions.normalize(keywords)
            val updated = config.copy(feeds = config.feeds.map { feed ->
                if (feed.id == feedID) feed.copy(excludeKeywords = normalized) else feed
            })
            updated.feeds.find { it.id == feedID }?.let { updated.validateRelayFilters(it) }
            if (config.activeFeedID == feedID) updated.migrated() else updated
        }
    }

    fun setFeedRuleDisabled(feedID: String, rule: FeedRule, disabled: Boolean) {
        update { config -> config.withFeedRuleDisabled(feedID, rule, disabled) }
    }

    fun chooseMode(mode: RoutingMode) {
        if (mode != FlyxState.config.value.mode && readyToSwitch()) update { it.copy(mode = mode) }
    }

    fun chooseFeed(id: String?) {
        if (id != FlyxState.config.value.activeFeedID && readyToSwitch()) update { it.activateFeed(id) }
    }

    fun chooseEngine(engine: ProxyEngine) {
        if (engine == FlyxState.config.value.engine || !readyToSwitch()) return
        if (!BuildConfig.HAS_FLYX_CORE && engine != ProxyEngine.HTTPS) {
            notify("此版本仅包含原生 HTTPS 内核")
            return
        }
        update { it.copy(engine = engine).migrated() }
    }

    fun saveNode(draft: NodeDraft): Boolean {
        val reload = !draft.saveCopy || FlyxState.config.value.activeFeedID == null
        try {
            FlyxState.update(draft::applyTo)
        } catch (_: Exception) {
            // Parsing imported outbounds can throw errors containing credentials.
            // The editor shows a local failure and keeps the draft for retry.
            return false
        }
        nodeDraft.value = null
        if (reload && runCatching { FlyxVpnService.reload(app) }.isFailure) {
            notify("节点已保存，请重新连接以应用修改。")
            return true
        }
        notify(if (draft.saveCopy) "已保存到手动节点，原节点未更改。" else "节点已保存")
        return true
    }

    fun toggleFavorite(node: ProxyProfile) = FlyxState.toggleFavorite(node)

    private fun publishTests() {
        publishJob?.cancel()
        publishJob = null
        delays.value = measured.toMap()
        testing.value = inFlight.toSet()
        if (batchJob != null) testProgress.value = batch?.summary
        else {
            testResult.value = batch?.summary
            testProgress.value = null
        }
    }

    private fun invalidateTests() {
        val previous = testJobs.toList()
        testJobs.clear()
        batchJob = null
        batchPending = emptySet()
        batch = null
        inFlight.clear()
        previous.forEach { it.cancel() }
        publishTests()
    }

    fun cancelTests() {
        val current = batchJob ?: return
        testJobs.remove(current)
        batchJob = null
        inFlight.removeAll(batchPending)
        batchPending = emptySet()
        current.cancel()
        publishTests()
    }

    fun dismissTestResult() {
        if (batchJob != null) return
        batch = null
        testResult.value = null
    }

    fun resumeTests() {
        val record = batch ?: return
        if (batchJob != null) return
        val lookup = FlyxState.config.value.nodesByID
        startTests(record.nextIDs.mapNotNull(lookup::get), bulk = true, restarting = true)
    }

    fun test(nodes: List<ProxyProfile>, batch: Boolean = false) = startTests(nodes, batch, restarting = false)

    private fun startTests(nodes: List<ProxyProfile>, bulk: Boolean, restarting: Boolean) {
        if (bulk && batchJob != null) return
        val config = FlyxState.config.value
        val url = config.delayTarget?.url ?: return notify("请在订阅页设置有效的公网测速地址")
        val remaining = linkedSetOf<String>()
        val pending = nodes.filter { config.nodesByID[it.id] == it && it.id !in inFlight && remaining.add(it.id) }
        if (pending.isEmpty()) return
        runAction("延迟测试") {
            val job = currentCoroutineContext().job
            testJobs += job
            inFlight.addAll(remaining)
            if (bulk) {
                if (restarting) batch?.restart(remaining) else batch = LatencyBatch(remaining.toList())
                batchJob = job
                batchPending = remaining
                testResult.value = null
            }
            publishTests()
            var checked = config
            try {
                coroutineScope {
                    // A fixed worker pool claims nodes on Main. Only the probes run on IO.
                    val queue = pending.iterator()
                    repeat(minOf(4, pending.size)) {
                        launch {
                            while (queue.hasNext()) {
                                ensureActive()
                                val node = queue.next()
                                val result = try {
                                    val ms = probes.withPermit {
                                        withContext(Dispatchers.IO) {
                                            FlyxVpnService.liveDelay(config, node, url) ?: FlavorCoreBridge.delay(config, node, url)
                                        }
                                    }
                                    check(ms > 0) { "未取得延迟数据" }
                                    Result.success(ms)
                                } catch (cancel: CancellationException) {
                                    throw cancel
                                } catch (error: Exception) {
                                    Result.failure(error)
                                }
                                ensureActive()
                                val current = FlyxState.config.value
                                if (checked !== current) {
                                    if (!config.sameProbeSource(current) || url != current.delayTarget?.url) return@launch
                                    checked = current
                                }
                                measured[node.id] = result
                                batch?.record(node.id, result)
                                inFlight.remove(node.id)
                                remaining.remove(node.id)
                                if (publishJob == null) {
                                    publishJob = viewModelScope.launch {
                                        delay(100)
                                        publishJob = null
                                        publishTests()
                                    }
                                }
                            }
                        }
                    }
                }
            } finally {
                // Canceled native calls may return after the user has already resumed.
                if (testJobs.remove(job)) {
                    inFlight.removeAll(remaining)
                    if (job === batchJob) {
                        batchJob = null
                        batchPending = emptySet()
                    }
                    publishTests()
                }
            }
        }
    }

    fun bandwidth(node: ProxyProfile) {
        if (bandwidthNode.value != null) return
        val config = FlyxState.config.value
        if (config.nodesByID[node.id] != node) return
        bandwidthNode.value = node.id
        runAction("带宽测试") {
            val job = currentCoroutineContext().job
            bandwidthJob = job
            try {
                val result = probes.withPermit {
                    withContext(Dispatchers.IO) {
                        FlavorCoreBridge.diagnostic(config, node) { port ->
                            Diagnostics.probe("https://speed.cloudflare.com/__down?bytes=2097152", port,
                                timeoutMs = 10_000, bytesLimit = 2 shl 20, checkActive = { job.ensureActive() })
                        }
                    }
                }
                job.ensureActive()
                val current = FlyxState.config.value
                if (job !== bandwidthJob || !config.sameProbeSource(current)) {
                    return@runAction
                }
                check(result.bytes > 0) { "未收到测速数据" }
                bandwidths.value += (node.id to result)
                notify("${node.name} · ${byteCount(result.bytesPerSecond)}/s")
            } finally {
                if (bandwidthJob === job) {
                    bandwidthJob = null
                    bandwidthNode.value = null
                }
            }
        }
    }

    fun cancelBandwidth() {
        bandwidthJob?.cancel()
        bandwidthJob = null
        bandwidthNode.value = null
    }

    fun pull(link: String, format: SubscriptionFormat?, feed: SubscriptionFeed? = null,
             fromForm: Boolean = feed == null, done: () -> Unit = {}) {
        // A new submission has no feed ID yet. Never use a signed URL as a UI key.
        val key = feed?.id.orEmpty()
        if (key in syncBusy.value || fromForm && subscriptionFormKey.value != null) return
        val firstSource = FlyxState.config.value.hasNoSources && FlyxState.status.value.state == TunnelState.STOPPED
        syncBusy.value += key to SyncStep.QUEUED
        if (fromForm) subscriptionFormKey.value = key
        runAction("订阅同步") {
            downloads[key] = currentCoroutineContext().job
            try {
                withContext(Dispatchers.IO) {
                    syncFeed(app, link, format, feed, activateFirst = firstSource) { step ->
                        withContext(Dispatchers.Main.immediate) {
                            ensureActive()
                            syncBusy.value += key to step
                        }
                    }
                }
                notify("订阅已更新")
                done()
            } finally {
                downloads.remove(key)
                if (fromForm) subscriptionFormKey.value = null
                syncBusy.value -= key
            }
        }
    }

    fun cancelDownload(key: String) {
        val job = downloads[key] ?: return
        if (!job.isActive || syncBusy.value[key] == SyncStep.SAVING) return
        job.cancel()
        notify("下载已取消，配置未变")
    }

    fun removeSubscription(feed: SubscriptionFeed) = runAction("删除订阅") {
        val wasActive = withContext(Dispatchers.IO) { FlyxState.removeFeed(feed) }
        if (wasActive) FlyxVpnService.reload(app)
        notify("订阅已删除")
    }

    suspend fun readLocalFile(file: Uri): String = withContext(Dispatchers.IO) {
        requireNotNull(app.contentResolver.openInputStream(file)).use {
            it.readLimited(8 shl 20).decodeToString(throwOnInvalidSequence = true)
        }.also { require(it.isNotBlank()) }
    }

    suspend fun previewLocalImport(text: String, offline: Boolean, format: SubscriptionFormat?, name: String): LocalImportPlan =
        withContext(Dispatchers.IO) {
            val source = FlyxState.config.value
            if (offline) LocalImportPlan.offline(text, source, format, name) { id, kind ->
                FlyxState.subscriptionBody(source.feeds.find { it.id == id }, kind)
            } else LocalImportPlan.shares(text, source)
        }

    suspend fun saveLocalImport(plan: LocalImportPlan, activate: Boolean) = withContext(Dispatchers.IO) {
        val reload = FlyxState.saveLocalImport(plan, activate)
        if (reload) FlyxVpnService.reload(app)
        val title = if (plan.subscription == null) "已新增 ${plan.count} 个手动节点" else "已导入离线订阅 · ${plan.count} 个节点"
        notify(if (reload) title else "$title，当前来源未变")
    }

    suspend fun prepareBackupExport(config: AppConfig, includeSecrets: Boolean): Boolean {
        if (pendingExport != null || !backupBusy.compareAndSet(false, true)) return false
        try {
            pendingExport = withContext(Dispatchers.Default) { BackupService.exportBytes(config, includeSecrets) }
            return true
        } catch (cancel: CancellationException) {
            throw cancel
        } catch (error: Exception) {
            notify(if (error.message == "备份超过 8 MiB") "备份超过 8 MiB，请减少内容后重试。" else "无法创建备份，请检查当前配置。")
            return false
        } finally {
            backupBusy.value = false
        }
    }

    fun finishBackupExport(file: Uri?) {
        val bytes = pendingExport
        pendingExport = null
        if (file == null) {
            bytes?.fill(0)
            return
        }
        if (bytes == null) {
            notify("备份已过期，请重新导出。")
            return
        }
        backupBusy.value = true
        runAction("导出备份") {
            try {
                withContext(Dispatchers.IO) {
                    requireNotNull(app.contentResolver.openOutputStream(file, "wt")).use { it.write(bytes) }
                }
                notify("备份已导出")
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (_: Exception) {
                notify("无法写入备份，请检查存储空间或选择其他位置。")
            } finally {
                bytes.fill(0)
                backupBusy.value = false
            }
        }
    }

    fun previewBackup(file: Uri) = runAction("预览备份") {
        if (!backupBusy.compareAndSet(false, true)) return@runAction
        try {
            backupPreview.value = withContext(Dispatchers.IO) {
                val document = requireNotNull(app.contentResolver.openInputStream(file))
                    .use { it.readLimited(BackupService.LIMIT).decodeToString(throwOnInvalidSequence = true) }
                BackupService.preview(document, FlyxState.config.value, AppConfig::enforceFlavor)
            }
        } catch (cancel: CancellationException) {
            throw cancel
        } catch (error: Exception) {
            // Parser errors may include a snippet of a credential-bearing document.
            notify(when (error.message) {
                "文件超过大小限制", "备份超过 8 MiB" -> "备份文件不能超过 8 MiB"
                "不支持的备份版本", "不支持的配置版本" -> "不支持此备份版本"
                "手动节点 ID 与订阅节点冲突", "脱敏备份包含节点或订阅" -> "无法导入 · " + error.message
                else -> "无法读取备份，请检查文件格式和配置。当前设置未更改。"
            })
        } finally {
            backupBusy.value = false
        }
    }

    fun importBackup(plan: BackupPlan, keepAppScope: Boolean) = runAction("导入备份") {
        if (!backupPreview.compareAndSet(plan, null)) return@runAction
        backupBusy.value = true
        try {
            withContext(Dispatchers.IO) { FlyxState.update { plan.applyTo(it, keepAppScope) } }
            FlyxVpnService.reload(app)
            val skipped = plan.skippedOffline
            notify(if (skipped == 0) "备份已导入" else "备份已导入，跳过 $skipped 个本机不存在的离线订阅")
        } finally {
            backupBusy.value = false
        }
    }

    private fun invalidateDiagnostics() {
        diagnosticRevision++
        cancelSites()
        sites.value = emptyMap()
        resetDomainTrace()
        exit.value = null
        exitFailure.value = null
        exitBusy.value = false
    }

    // A missing proxy port on a running or changing tunnel must not turn a check into a direct request.
    private fun probeRoute(): TunnelSnapshot? {
        val snapshot = FlyxState.status.value
        if (snapshot.state == TunnelState.STOPPED) return snapshot.copy(localProxyPort = null, localSocksPort = null)
        val fresh = snapshot.fresh()
        if (fresh.matchesRunningConfig(FlyxState.config.value) && fresh.localProxyPort != null) return fresh
        notify("代理正在切换，请稍后重试")
        return null
    }

    fun checkExit() {
        if (exitBusy.value) return
        val route = probeRoute() ?: return
        val revision = diagnosticRevision
        exitBusy.value = true
        exitFailure.value = null
        runAction("出口查询") {
            try {
                val info = withContext(Dispatchers.IO) { Diagnostics.exit(route.localProxyPort) }
                if (revision == diagnosticRevision) exit.value = info
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (error: Exception) {
                if (revision == diagnosticRevision) exitFailure.value = error
            } finally {
                if (revision == diagnosticRevision) exitBusy.value = false
            }
        }
    }

    fun removeCustomSite() {
        val target = customSite.value ?: return
        if (target.name in siteBusy.value) return
        sites.value -= target.name
        customSite.value = null
    }

    fun cancelSites() {
        siteJob?.cancel()
        siteJob = null
        siteBusy.value = emptySet()
        siteBatchSize.value = 0
    }

    fun checkSites(targets: List<Diagnostics.Site>) {
        if (siteJob != null || targets.isEmpty()) return
        val port = (probeRoute() ?: return).localProxyPort
        val pending = targets.distinctBy { it.name }
        pending.firstOrNull { it.name == "自定义" }?.let {
            if (it != customSite.value) sites.value -= it.name
            customSite.value = it
        }
        siteBusy.value = pending.mapTo(hashSetOf()) { it.name }
        siteBatchSize.value = pending.size
        val job = viewModelScope.launch(start = CoroutineStart.LAZY) {
            val owner = currentCoroutineContext().job
            try {
                coroutineScope {
                    pending.map { target -> async {
                        val result = try {
                            Result.success(probes.withPermit {
                                withContext(Dispatchers.IO) {
                                    Diagnostics.checkSite(target, port, checkActive = { owner.ensureActive() })
                                }
                            })
                        } catch (cancel: CancellationException) {
                            throw cancel
                        } catch (error: Exception) {
                            Result.failure(error)
                        }
                        owner.ensureActive()
                        sites.value += (target.name to result)
                        siteBusy.value -= target.name
                    } }.awaitAll()
                }
            } finally {
                if (siteJob == owner) {
                    siteJob = null
                    siteBusy.value = emptySet()
                    siteBatchSize.value = 0
                }
            }
        }
        siteJob = job
        job.start()
    }

    fun resetDomainTrace() {
        traceJob?.cancel()
        traceJob = null
        domainTraceBusy.value = false
        domainTrace.value = null
    }

    fun traceDomain(target: String) {
        if (domainTraceBusy.value) return
        domainTrace.value = null
        val config = FlyxState.config.value
        val route = probeRoute() ?: return
        domainTraceBusy.value = true
        val job = viewModelScope.launch(start = CoroutineStart.LAZY) {
            val owner = currentCoroutineContext().job
            try {
                val result = withContext(Dispatchers.IO) {
                    Diagnostics.traceDomain(target, config, route.localProxyPort, route.policyMembers,
                        checkActive = { owner.ensureActive() })
                }
                if (traceJob === owner) domainTrace.value = result
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (error: Exception) {
                if (traceJob === owner) notify("域名链路诊断 · " + LogPrivacy.redact(error.localizedMessage ?: "诊断失败"))
            } finally {
                if (traceJob === owner) {
                    traceJob = null
                    domainTraceBusy.value = false
                }
            }
        }
        traceJob = job
        job.start()
    }

    fun setComparisonSelection(ids: List<String>) {
        if (matrixBusy.value) return
        val valid = FlyxState.config.value.nodesByID
        matrixSelection.value = ids.asSequence().distinct().filter { it in valid }.take(NodeComparison.LIMIT).toList()
    }

    fun cancelComparison() {
        comparisonJob?.cancel()
        comparisonJob = null
        matrixBusy.value = false
    }

    fun compare() {
        if (matrixBusy.value) return
        val config = FlyxState.config.value
        val nodes = matrixSelection.value.mapNotNull(config.nodesByID::get)
        if (nodes.isEmpty()) return
        matrixBusy.value = true
        matrixTotal.value = nodes.size
        matrix.value = emptyList()
        val job = viewModelScope.launch(start = CoroutineStart.LAZY) {
            val owner = currentCoroutineContext().job
            val rows = arrayOfNulls<NodeComparison>(nodes.size)
            try {
                coroutineScope {
                    nodes.mapIndexed { index, node -> async {
                        val result = comparisonSlots.withPermit {
                            probes.withPermit { withContext(Dispatchers.IO) { compareNode(config, node, owner) } }
                        }
                        owner.ensureActive()
                        rows[index] = result
                        matrix.value = rows.filterNotNull()
                    } }.awaitAll()
                }
            } finally {
                if (comparisonJob == owner) {
                    matrixBusy.value = false
                    comparisonJob = null
                }
            }
        }
        comparisonJob = job
        job.start()
    }

    private fun compareNode(config: AppConfig, node: ProxyProfile, owner: Job): NodeComparison {
        val results = mutableMapOf<String, ProbeResult?>()
        try {
            owner.ensureActive()
            FlavorCoreBridge.diagnostic(config, node) { port ->
                for (site in NodeComparison.targets) {
                    owner.ensureActive()
                    results[site.name] = try {
                        Diagnostics.checkSite(site, port, checkActive = { owner.ensureActive() })
                    } catch (cancel: CancellationException) {
                        throw cancel
                    } catch (_: Exception) { null }
                }
            }
        } catch (cancel: CancellationException) {
            throw cancel
        } catch (_: Exception) {
            // An unavailable core or node yields a failed row without its private error text.
        } catch (_: LinkageError) {
            // A core may be absent in a limited build.
        }
        return NodeComparison(node, NodeComparison.targets.associate { it.name to results[it.name] })
    }

    private fun runAction(title: String, block: suspend () -> Unit) {
        viewModelScope.launch {
            try { block() }
            catch (cancel: CancellationException) { throw cancel }
            catch (error: Exception) {
                val message = LogPrivacy.redact(error.localizedMessage.orEmpty()).take(400)
                notify("$title · ${message.ifBlank { "操作失败" }}")
            } catch (_: LinkageError) { notify("$title · 无法加载代理内核") }
        }
    }
}

private val syncing = Semaphore(1)

private suspend fun syncFeed(context: Context, link: String, format: SubscriptionFormat?, previous: SubscriptionFeed?,
                             activateFirst: Boolean = false, automatic: Boolean = false,
                             onStep: suspend (SyncStep) -> Unit = {}) {
    syncing.withPermit {
        val canonical = subscriptionURI(link).toASCIIString()
        val current = FlyxState.config.value
        if (automatic && current.feeds.none { it.id == previous?.id && it.autoSync }) return@withPermit
        require(previous == null || current.canSync(previous)) { "订阅已变化，请重新同步" }
        try {
            val detected = format ?: when (previous?.kind) {
                "flyx" -> SubscriptionFormat.PXLOCAL
                "clash" -> SubscriptionFormat.CLASH
                "singbox" -> SubscriptionFormat.SINGBOX
                "base64" -> SubscriptionFormat.BASE64
                else -> null
            }
            onStep(SyncStep.DOWNLOADING)
            val result = runCatching {
                httpTransfer { transfer -> SubscriptionService(transfer).pull(canonical, detected, previous) }
            }
            currentCoroutineContext().ensureActive()
            onStep(SyncStep.SAVING)
            currentCoroutineContext().ensureActive()
            val imported = result.getOrThrow()
            val applied = FlyxState.apply(imported, previous, activateFirst)
            if (applied.activeFeedID == imported.feed.id) {
                runCatching { FlyxVpnService.reload(context) }
                    .onFailure { FlyxState.log("warn", "订阅已保存，无法请求内核更新") }
            }
            imported.formatErrors.values.forEach { FlyxState.log("warn", it) }
        } catch (error: Exception) {
            if (error is CancellationException) throw error
            currentCoroutineContext().ensureActive()
            val message = SubscriptionService.failureMessage(error)
            if (previous != null) FlyxState.update { config ->
                if (!config.canSync(previous)) return@update config
                config.copy(feeds = config.feeds.map {
                    if (it.id == previous.id) it.copy(attemptedAt = swiftDateNow(), syncError = message) else it
                })
            }
            throw IllegalStateException(message, error)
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
        if (FlyxState.config.value.feeds.none { it.id == feed.id && it.autoSync }) return@forEach
        try { syncFeed(context, requireNotNull(feed.url), null, feed, automatic = true) }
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
