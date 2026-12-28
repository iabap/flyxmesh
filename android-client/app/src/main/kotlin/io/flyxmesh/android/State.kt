package io.flyxmesh.android

import android.app.Application
import android.appwidget.AppWidgetManager
import android.content.ComponentName
import android.content.Intent
import android.service.quicksettings.TileService
import android.util.AtomicFile
import androidx.core.content.edit
import io.flyxmesh.android.core.*
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.serialization.Serializable
import java.io.File
import java.io.FileNotFoundException
import java.io.IOException
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.util.Locale

@Serializable
enum class TunnelState(val label: String) {
    STOPPED("未连接"), STARTING("连接中"), RUNNING("已连接")
}

@Serializable
data class TunnelSnapshot(
    val state: TunnelState = TunnelState.STOPPED,
    val engine: ProxyEngine = ProxyEngine.HTTPS,
    val mode: RoutingMode = RoutingMode.RULE,
    val activeNodeName: String? = null,
    val activeNodeID: String? = null,
    val activeFeedID: String? = null,
    val policyMembers: Map<String, String> = emptyMap(),
    val localProxyPort: Int? = null,
    val startedAt: Long? = null,
    val updatedAt: Long = System.currentTimeMillis(),
    val totals: TrafficTotals = TrafficTotals(),
    val samples: List<TrafficSample> = emptyList(),
    val lastError: String? = null,
    val transport: String? = null,
    val activeFeedSyncedAt: Double? = null,
    val localSocksPort: Int? = null
) {
    val speed get() = samples.lastOrNull() ?: TrafficSample(0, 0)
    fun matchesRunningConfig(config: AppConfig) =
        state == TunnelState.RUNNING && engine == config.engine && mode == config.mode &&
            activeFeedID == config.activeFeedID && activeFeedSyncedAt == config.activeFeed?.syncedAt

    fun fresh(now: Long = System.currentTimeMillis()) = if (state != TunnelState.STOPPED &&
        (now - updatedAt !in 0..45_000)) copy(state = TunnelState.STOPPED, localProxyPort = null, localSocksPort = null, samples = emptyList()) else this
}

class FlyxApplication : Application() {
    override fun onCreate() {
        super.onCreate()
        FlyxState.initialize(this)
        SubscriptionSyncWorker.schedule(this)
    }
}

object FlyxState {
    const val ACTION_STATUS = "io.flyxmesh.android.STATUS_CHANGED"
    private lateinit var context: Application
    private lateinit var configFile: AtomicFile
    private lateinit var snapshotFile: AtomicFile
    private lateinit var documents: SubscriptionDocuments
    private val mutableConfig = MutableStateFlow(AppConfig())
    private val mutableFavorites = MutableStateFlow<Set<String>>(emptySet())
    private val mutableStatus = MutableStateFlow(TunnelSnapshot())
    private val trafficSession = TrafficSession()
    private val mutableLastUsage = MutableStateFlow<SessionUsage?>(null)
    private val mutableConnections = MutableStateFlow<List<ConnectionRecord>>(emptyList())
    private val mutableLogs = MutableStateFlow<List<LogEntry>>(emptyList())
    val config = mutableConfig.asStateFlow()
    val favorites = mutableFavorites.asStateFlow()
    val status = mutableStatus.asStateFlow()
    val lastUsage = mutableLastUsage.asStateFlow()
    val connections = mutableConnections.asStateFlow()
    val logs = mutableLogs.asStateFlow()

    @Synchronized
    fun initialize(application: Application) {
        context = application
        documents = SubscriptionDocuments(File(context.filesDir, "subscriptions"))
        configFile = AtomicFile(File(context.filesDir, "config.json"))
        snapshotFile = AtomicFile(File(context.filesDir, "tunnel.json"))
        mutableFavorites.value = preferences.getStringSet("favorites", emptySet()).orEmpty().toSet()
        mutableConfig.value = try {
            flyxJson.decodeFromString<AppConfig>(configFile.readFully().decodeToString()).migrated().enforceFlavor()
        } catch (_: FileNotFoundException) {
            AppConfig()
        } catch (_: Exception) {
            log("warn", "无法读取已保存的配置")
            AppConfig()
        }
        mutableStatus.value = readSnapshot()
    }

    private val preferences get() = context.getSharedPreferences("node_preferences", Application.MODE_PRIVATE)

    internal var nodeDisplay: String
        get() = preferences.getString("node_display", null).orEmpty()
        set(value) = preferences.edit { putString("node_display", value) }

    private fun saveFavorites(keys: Set<String>) {
        if (keys == mutableFavorites.value) return
        preferences.edit { putStringSet("favorites", keys) }
        mutableFavorites.value = keys
    }

    @Synchronized
    fun toggleFavorite(node: ProxyProfile) {
        val config = mutableConfig.value
        if (node.feed != config.activeFeedID.orEmpty() || node !in config.profiles) return
        val key = node.favoriteKey(config.engine)
        val keys = mutableFavorites.value
        saveFavorites(if (key in keys) keys - key else keys + key)
    }

    @Synchronized
    fun removeFavorites(removed: List<ProxyProfile>) {
        val keys = removed.flatMap { node -> ProxyEngine.entries.map { node.favoriteKey(it) } }
        saveFavorites(mutableFavorites.value - keys.toSet())
    }

    @Synchronized
    fun update(transform: (AppConfig) -> AppConfig): AppConfig {
        val current = mutableConfig.value
        val next = transform(current).enforceFlavor().reusingNodesFrom(current)
        if (next != current) {
            saveConfig(next)
            mutableConfig.value = next
            if (mutableStatus.value.state == TunnelState.STOPPED) refreshWidgets()
        }
        return next
    }

    // AtomicFile.finishWrite can log a failed rename and return normally.
    // For config.json we must know that the new document references are
    // durable before discarding the previous revision.
    private fun saveConfig(next: AppConfig) {
        val bytes = flyxJson.encodeToString(next).encodeToByteArray()
        val staging = File(context.filesDir, "config.json.stage")
        try {
            staging.outputStream().use { stream ->
                stream.write(bytes)
                stream.fd.sync()
            }
            Files.move(staging.toPath(), configFile.baseFile.toPath(),
                StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING)
        } catch (_: IOException) {
            staging.delete()
            error("无法保存配置，请检查可用空间")
        }
    }

    @Synchronized
    fun saveLocalImport(plan: LocalImportPlan, activate: Boolean): Boolean {
        val previous = mutableConfig.value
        val next = plan.applying(previous, activate)
        val imported = plan.subscription
        val reload = next.activeFeedID == imported?.feed?.id && plan.compatible > 0
        if (reload) next.validateRuntime(imported?.bodies?.get(SubscriptionFormat.SINGBOX))
        var created: File? = null
        try {
            if (imported != null) {
                // Previewed offline feeds have a fresh UUID. Persist their
                // document before publishing any reference to it.
                val directory = File(context.filesDir, "subscriptions/${imported.feed.id}")
                require(!directory.exists() && directory.mkdirs()) { "无法创建订阅目录" }
                created = directory
                for ((format, body) in imported.bodies) {
                    val file = AtomicFile(File(directory, format.key))
                    file.write(body)
                    check(file.readFully().decodeToString() == body) { "无法保存离线配置" }
                }
            }
            update { next }
        } catch (failure: Exception) {
            if (previous === mutableConfig.value) created?.deleteRecursively()
            throw failure
        }
        return reload
    }

    @Synchronized
    fun apply(imported: SubscriptionImport, expected: SubscriptionFeed?, activateFirst: Boolean): AppConfig {
        val previous = mutableConfig.value
        val consistent = if (expected != null) imported.feed.id == expected.id && previous.canSync(expected)
            else previous.feeds.none { it.id == imported.feed.id || it.url == imported.feed.url }
        require(consistent) { "订阅已变化，请重新同步" }
        imported.refreshFailure(previous) { format ->
            expected != null && documents.contains(expected, format)
        }?.let { error(it) }
        var replacements: Map<String, String> = emptyMap()
        val activate = activateFirst && mutableStatus.value.state == TunnelState.STOPPED
        val next = documents.publish(imported) { staged ->
            val candidate = staged.apply(previous, activateOnFirstImport = activate) { ids -> replacements = ids }
            if (candidate.activeFeedID == staged.feed.id && candidate.activeProfiles.isNotEmpty()) {
                candidate.validateRuntime(staged.bodies[SubscriptionFormat.SINGBOX])
            }
            update { candidate }
        }
        // A periodic refresh can run without an Activity or a ViewModel.
        saveFavorites(remapNodeFavorites(mutableFavorites.value, imported.feed.id, replacements))
        return next
    }

    fun subscriptionBody(feed: SubscriptionFeed?, format: SubscriptionFormat): String? {
        if (feed == null) return null
        return runCatching { AtomicFile(documents.file(feed, format)).readFully().decodeToString() }.getOrNull()
    }

    @Synchronized
    fun removeFeed(feed: SubscriptionFeed): Boolean {
        val wasActive = mutableConfig.value.activeFeedID == feed.id
        update { it.removeFeed(feed) }
        val id = feed.id
        if (id.matches(Regex("[a-zA-Z0-9_-]{1,128}"))) File(context.filesDir, "subscriptions/$id").deleteRecursively()
        return wasActive
    }

    @Synchronized
    fun readSnapshot(): TunnelSnapshot {
        val loaded = runCatching {
            flyxJson.decodeFromString<TunnelSnapshot>(snapshotFile.readFully().decodeToString()).fresh()
        }.getOrDefault(TunnelSnapshot())
        // FlyxVpnService runs in the same process as the app, TileService, and widget receiver.
        // If no VPN service session is active in this process, any non-stopped file snapshot is stale.
        if (loaded.state != TunnelState.STOPPED && !FlyxVpnService.isActive) {
            val stopped = loaded.copy(state = TunnelState.STOPPED, localProxyPort = null, localSocksPort = null, samples = emptyList(),
                updatedAt = System.currentTimeMillis())
            mutableStatus.value = stopped
            runCatching { snapshotFile.write(flyxJson.encodeToString(stopped)) }
            return stopped
        }
        return loaded
    }

    @Synchronized
    fun publish(snapshot: TunnelSnapshot) {
        if (snapshot.state == TunnelState.RUNNING) {
            trafficSession.running(snapshot.startedAt, snapshot.totals, snapshot.samples.lastOrNull()?.measuredAt)
        } else {
            trafficSession.finish()
        }
        mutableLastUsage.value = trafficSession.last
        val changed = mutableStatus.value.state != snapshot.state ||
            mutableStatus.value.activeNodeName != snapshot.activeNodeName ||
            mutableStatus.value.localProxyPort != snapshot.localProxyPort
        mutableStatus.value = snapshot
        runCatching { snapshotFile.write(flyxJson.encodeToString(snapshot)) }
            .onFailure { log("warn", "无法保存隧道状态") }
        refreshWidgets()
        if (changed) {
            TileService.requestListeningState(context, ComponentName(context, FlyxQuickTileService::class.java))
        }
    }

    @Synchronized
    fun clearLastUsage(expected: SessionUsage) {
        if (mutableStatus.value.state != TunnelState.STOPPED) return
        trafficSession.clear(expected)
        mutableLastUsage.value = trafficSession.last
    }

    @Synchronized
    fun reportVpnPreparationFailure(message: String) {
        // An older permission dialog can return after a tile or another window has connected.
        if (FlyxVpnService.isActive || mutableStatus.value.state != TunnelState.STOPPED) return
        val safe = LogPrivacy.redact(message).take(300)
        publish(TunnelSnapshot(engine = config.value.engine, mode = config.value.mode, lastError = safe))
        log("warn", safe)
    }

    private fun refreshWidgets() {
        // A widget failure cannot roll back an already committed configuration.
        runCatching {
            val widget = ComponentName(context, FlyxStatusWidgetProvider::class.java)
            if (AppWidgetManager.getInstance(context).getAppWidgetIds(widget).isNotEmpty()) {
                context.sendBroadcast(Intent(ACTION_STATUS).setComponent(widget))
            }
        }.onFailure { log("warn", "无法更新桌面小组件") }
    }

    fun setConnections(records: List<ConnectionRecord>) { mutableConnections.value = records }

    @Synchronized
    fun log(level: String, text: String) {
        val safe = LogPrivacy.redact(text)
        mutableLogs.value = (mutableLogs.value + LogEntry(System.currentTimeMillis(), level, safe.take(400))).takeLast(300)
    }

    @Synchronized
    fun clearLogs() { mutableLogs.value = emptyList() }

    private fun AtomicFile.write(text: String) {
        val stream = startWrite()
        try {
            stream.write(text.toByteArray())
            finishWrite(stream)
        } catch (error: Exception) {
            failWrite(stream)
            throw error
        }
    }
}

fun AppConfig.withCachedClashRouting(): AppConfig {
    val feed = activeFeed ?: return this
    if (feed.clashRouting != null || sourceNodes.none { it.source == "clash" }) return this
    val body = FlyxState.subscriptionBody(feed, SubscriptionFormat.CLASH) ?: return this
    val routing = ClashYAMLParser.parse(body).clashRouting
    return copy(feeds = feeds.map { if (it.id == feed.id) it.copy(clashRouting = routing) else it })
}

// Compile before replacing a running session. This does not bind ports or
// start a core, so invalid subscriptions cannot stop a working VPN.
fun AppConfig.validateRuntime(singboxBody: String? = null) {
    require(canStartRuntime) { "请先添加此内核支持的节点" }
    when (engine) {
        ProxyEngine.HTTPS -> RuleEngine(this)
        ProxyEngine.MIHOMO -> MihomoConfigCompiler.compile(withCachedClashRouting(), controllerPort = 9090, secret = "check")
        ProxyEngine.SINGBOX -> {
            val original = if (activeProfiles.any { it.source == "singbox" }) {
                singboxBody ?: FlyxState.subscriptionBody(activeFeed, SubscriptionFormat.SINGBOX)
            } else null
            SingboxConfigCompiler.compile(this, 9090, "check", subscriptionJson = original)
        }
        ProxyEngine.XRAY -> XrayConfigCompiler.compile(this)
    }
}

fun AppConfig.enforceFlavor() = if (!BuildConfig.HAS_FLYX_CORE && engine != ProxyEngine.HTTPS) {
    copy(engine = ProxyEngine.HTTPS).migrated()
} else this

fun byteCount(value: Long): String {
    val scale = listOf("B", "KB", "MB", "GB", "TB", "PB", "EB")
    var number = value.toDouble()
    var index = 0
    while (number >= 1024 && index < scale.lastIndex) { number /= 1024; index++ }
    return if (index == 0) "$value B" else String.format(Locale.ROOT, "%.1f %s", number, scale[index])
}
