package io.flyxmesh.android

import android.app.Application
import android.appwidget.AppWidgetManager
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.service.quicksettings.TileService
import android.util.AtomicFile
import io.flyxmesh.android.core.*
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.serialization.Serializable
import java.io.File
import java.io.FileNotFoundException
import java.util.Locale

@Serializable
enum class TunnelState(val label: String) {
    STOPPED("未连接"), STARTING("连接中"), RUNNING("已连接")
}

@Serializable
data class TrafficSample(val upload: Long, val download: Long)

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
    val activeFeedSyncedAt: Double? = null
) {
    val speed get() = samples.lastOrNull() ?: TrafficSample(0, 0)
    fun matchesRunningConfig(config: AppConfig) =
        state == TunnelState.RUNNING && engine == config.engine && mode == config.mode && activeFeedID == config.activeFeedID

    fun fresh(now: Long = System.currentTimeMillis()) = if (state != TunnelState.STOPPED &&
        (now - updatedAt !in 0..45_000)) copy(state = TunnelState.STOPPED, localProxyPort = null, samples = emptyList()) else this
}

data class LogEntry(val whenMillis: Long, val level: String, val message: String)

class FlyxApplication : Application() {
    override fun onCreate() {
        super.onCreate()
        FlyxState.initialize(this)
        SubscriptionSyncWorker.schedule(this)
    }
}

object FlyxState {
    const val ACTION_STATUS = "io.flyxmesh.android.STATUS_CHANGED"
    private lateinit var context: Context
    private lateinit var configFile: AtomicFile
    private lateinit var snapshotFile: AtomicFile
    private val mutableConfig = MutableStateFlow(AppConfig())
    private val mutableStatus = MutableStateFlow(TunnelSnapshot())
    private val mutableConnections = MutableStateFlow<List<ConnectionRecord>>(emptyList())
    private val mutableLogs = MutableStateFlow<List<LogEntry>>(emptyList())
    val config = mutableConfig.asStateFlow()
    val status = mutableStatus.asStateFlow()
    val connections = mutableConnections.asStateFlow()
    val logs = mutableLogs.asStateFlow()

    @Synchronized
    fun initialize(application: Context) {
        context = application.applicationContext
        configFile = AtomicFile(File(context.filesDir, "config.json"))
        snapshotFile = AtomicFile(File(context.filesDir, "tunnel.json"))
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

    @Synchronized
    fun update(transform: (AppConfig) -> AppConfig): AppConfig {
        val next = transform(mutableConfig.value).enforceFlavor()
        if (next != mutableConfig.value) {
            configFile.write(flyxJson.encodeToString(next))
            mutableConfig.value = next
        }
        return next
    }

    @Synchronized
    fun apply(imported: SubscriptionImport): AppConfig {
        val previous = mutableConfig.value
        val failure = imported.refreshFailure(previous)
        val next = update {
            val candidate = imported.apply(it)
            if (failure == null && candidate.activeFeedID == imported.feed.id && candidate.activeProfiles.isNotEmpty()) {
                candidate.validateRuntime(imported.bodies[SubscriptionFormat.SINGBOX])
            }
            candidate
        }
        if (failure != null) error(failure)
        val feedDir = File(context.filesDir, "subscriptions/${imported.feed.id}")
        if (imported.feed.id.matches(Regex("[a-zA-Z0-9_-]{1,128}")) && (feedDir.isDirectory || feedDir.mkdirs())) {
            for ((format, body) in imported.bodies) {
                runCatching { AtomicFile(File(feedDir, format.key)).write(body) }
                    .onFailure { log("warn", "无法缓存 ${format.label} 订阅") }
            }
        }
        return next
    }

    fun subscriptionBody(id: String?, format: SubscriptionFormat): String? {
        if (id == null || !id.matches(Regex("[a-zA-Z0-9_-]{1,128}"))) return null
        return runCatching { AtomicFile(File(context.filesDir, "subscriptions/$id/${format.key}")).readFully().decodeToString() }.getOrNull()
    }

    @Synchronized
    fun removeFeed(id: String) {
        update { it.removeFeed(id) }
        if (id.matches(Regex("[a-zA-Z0-9_-]{1,128}"))) File(context.filesDir, "subscriptions/$id").deleteRecursively()
    }

    @Synchronized
    fun readSnapshot(): TunnelSnapshot {
        val loaded = runCatching {
            flyxJson.decodeFromString<TunnelSnapshot>(snapshotFile.readFully().decodeToString()).fresh()
        }.getOrDefault(TunnelSnapshot())
        // FlyxVpnService runs in the same process as the app, TileService, and widget receiver.
        // If no VPN service session is active in this process, any non-stopped file snapshot is stale.
        if (loaded.state != TunnelState.STOPPED && !FlyxVpnService.isActive) {
            val stopped = loaded.copy(state = TunnelState.STOPPED, localProxyPort = null, samples = emptyList(),
                updatedAt = System.currentTimeMillis())
            mutableStatus.value = stopped
            runCatching { snapshotFile.write(flyxJson.encodeToString(stopped)) }
            return stopped
        }
        return loaded
    }

    @Synchronized
    fun publish(snapshot: TunnelSnapshot) {
        val changed = mutableStatus.value.state != snapshot.state ||
            mutableStatus.value.activeNodeName != snapshot.activeNodeName ||
            mutableStatus.value.localProxyPort != snapshot.localProxyPort
        mutableStatus.value = snapshot
        runCatching { snapshotFile.write(flyxJson.encodeToString(snapshot)) }
            .onFailure { log("warn", "无法保存隧道状态") }
        val widget = ComponentName(context, FlyxStatusWidgetProvider::class.java)
        if (AppWidgetManager.getInstance(context).getAppWidgetIds(widget).isNotEmpty()) {
            context.sendBroadcast(Intent(ACTION_STATUS).setComponent(widget))
        }
        if (changed) {
            TileService.requestListeningState(context, ComponentName(context, FlyxQuickTileService::class.java))
        }
    }

    fun setConnections(records: List<ConnectionRecord>) { mutableConnections.value = records }

    @Synchronized
    fun log(level: String, text: String) {
        val safe = text.replace(Regex("(?i)(https?://[^\\s?]+)\\?[^\\s]+"), "$1?…")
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
    val body = FlyxState.subscriptionBody(feed.id, SubscriptionFormat.CLASH) ?: return this
    val routing = ClashYAMLParser.parse(body).clashRouting
    return copy(feeds = feeds.map { if (it.id == feed.id) it.copy(clashRouting = routing) else it })
}

// Compile before replacing a running session. This does not bind ports or
// start a core, so invalid subscriptions cannot stop a working VPN.
fun AppConfig.validateRuntime(singboxBody: String? = null) {
    require(mode == RoutingMode.DIRECT || activeProfiles.isNotEmpty() ||
        activeGroups.any { it.type == GroupKind.DIRECT || "DIRECT" in it.members }) { "请先添加此内核支持的节点" }
    when (engine) {
        ProxyEngine.HTTPS -> RuleEngine(this)
        ProxyEngine.MIHOMO -> MihomoConfigCompiler.compile(withCachedClashRouting(), controllerPort = 9090, secret = "check")
        ProxyEngine.SINGBOX -> {
            val original = if (activeProfiles.any { it.source == "singbox" }) {
                singboxBody ?: FlyxState.subscriptionBody(activeFeedID, SubscriptionFormat.SINGBOX)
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
    val scale = listOf("B", "KB", "MB", "GB", "TB")
    var number = value.toDouble()
    var index = 0
    while (number >= 1024 && index < scale.lastIndex) { number /= 1024; index++ }
    return if (index == 0) "$value B" else String.format(Locale.ROOT, "%.1f %s", number, scale[index])
}
