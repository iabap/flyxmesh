package io.flyxmesh.android

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.net.ProxyInfo
import android.net.VpnService
import android.os.Build
import android.os.ParcelFileDescriptor
import android.system.OsConstants
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import io.flyxmesh.android.core.*
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

class FlyxVpnService : VpnService() {
    private val transition = Any()
    private var alive = true
    private var requested = false
    private var generation = 0L
    private var appliedGeneration = 0L
    private var runtime: EngineSession? = null
    private var applied: AppConfig? = null
        set(value) {
            field = value
            if (value != null) runtime?.let { liveSession = LiveProbe(it, value) }
        }
    private lateinit var traffic: TrafficHistory
    private var failedTelemetry = 0
    private var fallbackPending = false
    private val autoFailover = Executors.newSingleThreadExecutor()
    private val failoverPool = Executors.newFixedThreadPool(4)
    private val notifications get() = getSystemService(NotificationManager::class.java)

    override fun onCreate() {
        super.onCreate()
        notifications.createNotificationChannel(NotificationChannel(CHANNEL, "FlyxMesh VPN", NotificationManager.IMPORTANCE_LOW))
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_START -> {
                synchronized(transition) {
                    if (requested) return START_NOT_STICKY
                    requested = true
                    isActive = true
                    val ticket = ++generation
                    val config = FlyxState.config.value
                    val starting = snapshot(config, TunnelState.STARTING)
                    FlyxState.publish(starting)
                    try {
                        ServiceCompat.startForeground(this, NOTIFICATION, notification(starting),
                            if (Build.VERSION.SDK_INT >= 34) ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE else 0)
                    } catch (error: Exception) {
                        fail(ticket, config, error)
                        return START_NOT_STICKY
                    }
                    executor.execute { startRuntime(ticket, config) }
                }
            }
            ACTION_STOP -> stopImmediately()
            ACTION_RELOAD -> submitCurrent { ticket ->
                val config = FlyxState.config.value
                val previous = applied
                if (runtimeKey(previous) == runtimeKey(config)) {
                    applied = config
                    if (FlyxState.status.value.lastError != null) {
                        publishIfCurrent(ticket, FlyxState.status.value.copy(lastError = null))
                    }
                } else if (previous != null && reloadHttpsRouting(previous, config)) {
                    applied = config
                    tick(ticket, routingUpdated = true)
                } else {
                    replaceRuntime(ticket, config)
                }
            }
            ACTION_GROUP -> {
                val group = intent.getStringExtra(EXTRA_GROUP)
                val member = intent.getStringExtra(EXTRA_MEMBER)
                if (group != null) submitCurrent { ticket ->
                    val config = FlyxState.config.value
                    val session = runtime ?: return@submitCurrent
                    if (config.groupSelections[group] != member) return@submitCurrent
                    if (group !in config.activeGroups.map { it.name }) return@submitCurrent
                    val previous = applied ?: return@submitCurrent
                    val known = if (member == null) previous.groupSelections - group else previous.groupSelections + (group to member)
                    val switched = runtimeKey(previous.copy(groupSelections = known)) == runtimeKey(config) &&
                        runCatching { session.switch(group, member) }.getOrDefault(false)
                    if (switched) {
                        if (config.interruptOnSwitch) runCatching { session.closeConnections() }
                        applied = config
                        FlyxState.log("info", "$group → ${member ?: "自动"}")
                        tick(ticket, routingUpdated = true)
                    } else replaceRuntime(ticket, config)
                }
            }
        }
        return START_NOT_STICKY
    }

    private fun submitCurrent(block: (Long) -> Unit) {
        executor.execute {
            val ticket = synchronized(transition) { if (requested && alive) generation else null }
            if (ticket != null && current(ticket)) block(ticket)
        }
    }

    private fun current(ticket: Long) = synchronized(transition) { alive && requested && generation == ticket }

    private fun reloadHttpsRouting(previous: AppConfig, config: AppConfig): Boolean {
        if (previous.engine != ProxyEngine.HTTPS || config.engine != ProxyEngine.HTTPS ||
            previous.settings != config.settings ||
            PerAppSelection(config).changesRouting(PerAppSelection(previous))) return false
        val changed = previous.mode != config.mode || previous.activeProfile != config.activeProfile ||
            previous.activeFeedID != config.activeFeedID
        return runCatching { runtime?.reloadRouting(config, config.interruptOnSwitch && changed) == true }
            .getOrDefault(false)
    }

    private fun replaceRuntime(ticket: Long, config: AppConfig) {
        if (!current(ticket)) return
        try {
            config.validateRuntime()
        } catch (error: Exception) {
            val message = redactError(error.localizedMessage ?: "无法加载新配置")
            FlyxState.log("warn", "保留上次连接 · $message")
            publishIfCurrent(ticket, FlyxState.status.value.copy(lastError = message))
            return
        }
        val next = synchronized(transition) {
            if (!current(ticket)) return
            ++generation
        }
        publishIfCurrent(next, snapshot(config, TunnelState.STARTING))
        startRuntime(next, config)
    }

    private fun startRuntime(ticket: Long, config: AppConfig) {
        if (!current(ticket)) return
        closeRuntime()
        if (!current(ticket)) return
        try {
            require(prepare(this) == null) { "请先授权 FlyxMesh 建立 VPN" }
            require(config.canStartRuntime) { "请先添加此内核支持的节点" }
            val session = FlavorCoreBridge.start(this, config)
            if (!current(ticket)) {
                session.close()
                return
            }
            runtime = session
            applied = config
            appliedGeneration = ticket
            traffic = TrafficHistory(android.os.SystemClock.elapsedRealtime())
            lastFailoverCheck = android.os.SystemClock.elapsedRealtime()
            failedTelemetry = 0
            val running = snapshot(config, TunnelState.RUNNING).copy(
                localProxyPort = session.port, localSocksPort = session.localSocksPort,
                startedAt = System.currentTimeMillis(), transport = session.transport)
            publishIfCurrent(ticket, running, emptyList())
            FlyxState.log("info", "${config.engine.title} · ${session.transport} · 已连接")
            scheduleTick(ticket)
        } catch (error: Exception) {
            fail(ticket, config, error)
            closeRuntime()
        } catch (error: LinkageError) {
            fail(ticket, config, IllegalStateException("当前设备无法加载 FlyxCore", error))
            closeRuntime()
        }
    }

    private fun fail(ticket: Long, config: AppConfig, error: Exception) {
        synchronized(transition) {
            if (!current(ticket)) return
            requested = false
            isActive = false
            ++generation
            val message = redactError(error.localizedMessage ?: "启动失败")
            FlyxState.publish(snapshot(config, TunnelState.STOPPED).copy(lastError = message))
            FlyxState.setConnections(emptyList())
            FlyxState.log("error", message)
            stopForeground(STOP_FOREGROUND_REMOVE)
            stopSelf()
        }
    }

    private fun scheduleTick(ticket: Long) {
        executor.schedule({
            if (current(ticket)) {
                tick(ticket)
                scheduleTick(ticket)
            }
        }, 1, TimeUnit.SECONDS)
    }

    private fun tick(ticket: Long, routingUpdated: Boolean = false) {
        val session = runtime ?: return
        if (!current(ticket) || appliedGeneration != ticket) return
        val config = applied ?: return
        val previous = FlyxState.status.value
        val telemetry = runCatching { session.telemetry() }.getOrNull()
        if (telemetry == null) {
            if (++failedTelemetry >= 5) {
                fail(ticket, config, IllegalStateException("${config.engine.title} 运行状态不可用"))
                closeRuntime()
                return
            }
        } else failedTelemetry = 0
        val timestamp = android.os.SystemClock.elapsedRealtime()
        traffic.record(telemetry?.totals, timestamp, System.currentTimeMillis())
        val members = telemetry?.members ?: previous.policyMembers
        val enabledFeedRules = config.enabledFeedRules()
        val connections = telemetry?.connections?.map { record ->
            val rule = record.rule ?: return@map record
            if (rule.source != null) return@map record
            val custom = config.customRules.filter { it.enabled && rule.matches(it.type, it.value) }
            val feed = config.activeFeed?.takeIf { enabledFeedRules.any { row -> rule.matches(row.type, row.value) } }
            when {
                custom.size == 1 && feed == null -> record.copy(rule = rule.copy(source = "custom", customID = custom.single().id))
                custom.isEmpty() && feed != null -> record.copy(rule = rule.copy(source = "feed", feedID = feed.id))
                else -> record
            }
        }
        publishIfCurrent(ticket, previous.copy(
            state = TunnelState.RUNNING, updatedAt = System.currentTimeMillis(), mode = config.mode, engine = config.engine,
            activeNodeName = config.displayedNode(members), activeNodeID = config.activeProfile?.id,
            activeFeedID = config.activeFeedID, activeFeedSyncedAt = config.activeFeed?.syncedAt,
            lastError = if (routingUpdated) null else previous.lastError,
            policyMembers = members, totals = traffic.totals, samples = traffic.samples
        ), connections)
        val latest = FlyxState.config.value
        if (routingUpdated) lastFailoverCheck = timestamp
        if (latest.autoFailover && timestamp - lastFailoverCheck >= 60_000 && runtimeKey(latest) == runtimeKey(config)) {
            lastFailoverCheck = timestamp
            checkFailover(ticket, latest, session)
        }
    }

    private var lastFailoverCheck = android.os.SystemClock.elapsedRealtime()

    private fun checkFailover(ticket: Long, config: AppConfig, session: EngineSession) {
        if (fallbackPending) return
        val plan = FailoverPlan(config)
        if (!plan.enabled) return
        fun valid() = current(ticket) && FlyxState.config.value === config
        synchronized(transition) {
            if (!valid()) return
            fallbackPending = true
            autoFailover.execute {
                val winner = runCatching {
                    plan.select(failoverPool, ::valid) { node ->
                        session.takeIf { config.engine == ProxyEngine.MIHOMO }?.delay(node, config.testURL)
                            ?: FlavorCoreBridge.delay(config, node, config.testURL)
                    }
                }.getOrNull()
                executor.execute {
                    fallbackPending = false
                    if (winner != null && valid()) applyFailover(ticket, plan, winner)
                }
            }
        }
    }

    private fun applyFailover(ticket: Long, plan: FailoverPlan, winner: ProxyProfile) {
        val previous = applied ?: return
        try {
            val source = FlyxState.config.value
            val next = plan.updateIfCurrent(source, winner) ?: return
            next.validateRuntime()
            synchronized(transition) {
                if (!current(ticket)) return
                // A manual selection can arrive while the runtime is being validated.
                val saved = FlyxState.update { if (it === source) next else it }
                if (saved !== next) return
            }
            if (reloadHttpsRouting(previous, next)) {
                applied = next
                tick(ticket, routingUpdated = true)
            } else {
                replaceRuntime(ticket, next)
            }
            if (applied == next && FlyxState.status.value.state == TunnelState.RUNNING) {
                FlyxState.log("info", "当前节点连续两次探测失败，已切换至备用节点")
            }
        } catch (_: Exception) {
            FlyxState.log("warn", "备用节点探测成功，但无法应用新配置")
        }
    }

    // VPN owner lookup requires the exact live socket tuple. Never guess the
    // caller from a hostname, or choose a package arbitrarily for a shared UID.
    fun connectionOwner(source: String, sourcePort: Int, destination: String, port: Int, network: String): String? {
        if (android.os.Build.VERSION.SDK_INT < 29 || port !in 1..65535 || sourcePort !in 1..65535) return null
        val protocol = when (network.lowercase()) {
            "tcp" -> android.system.OsConstants.IPPROTO_TCP
            "udp" -> android.system.OsConstants.IPPROTO_UDP
            else -> return null
        }
        return runCatching {
            val uid = getSystemService(android.net.ConnectivityManager::class.java).getConnectionOwnerUid(protocol,
                java.net.InetSocketAddress(android.net.InetAddresses.parseNumericAddress(source), sourcePort),
                java.net.InetSocketAddress(android.net.InetAddresses.parseNumericAddress(destination), port))
            if (uid < 0) return null
            val name = packageManager.getPackagesForUid(uid)?.singleOrNull() ?: return null
            val app = packageManager.getApplicationInfo(name, 0)
            "${packageManager.getApplicationLabel(app)} ($name)"
        }.getOrNull()
    }

    private fun publishIfCurrent(ticket: Long, value: TunnelSnapshot, connections: List<ConnectionRecord>? = null) {
        synchronized(transition) {
            if (!current(ticket)) return
            FlyxState.publish(value)
            if (connections != null) FlyxState.setConnections(connections)
            runCatching { notifications.notify(NOTIFICATION, notification(value)) }
        }
    }

    private fun closeRuntime() {
        val previous = runtime
        if (liveSession?.session === previous) liveSession = null
        runtime = null
        applied = null
        runCatching { previous?.close() }.onFailure { FlyxState.log("warn", "关闭代理内核时发生错误") }
    }

    private fun stopImmediately(destroying: Boolean = false) {
        synchronized(transition) {
            if (destroying) alive = false
            if (requested || FlyxState.status.value.state != TunnelState.STOPPED) {
                requested = false
                isActive = false
                ++generation
                FlyxState.publish(snapshot(FlyxState.config.value, TunnelState.STOPPED))
                FlyxState.setConnections(emptyList())
                FlyxState.log("info", "VPN 已断开")
            }
            stopForeground(STOP_FOREGROUND_REMOVE)
            if (!destroying) stopSelf()
            executor.execute { closeRuntime() }
        }
    }

    override fun onRevoke() = stopImmediately()

    override fun onDestroy() {
        stopImmediately(destroying = true)
        autoFailover.shutdownNow()
        failoverPool.shutdownNow()
        super.onDestroy()
    }

    private fun snapshot(config: AppConfig, state: TunnelState) = TunnelSnapshot(state, config.engine, config.mode,
        config.displayedNode(), config.activeProfile?.id, config.activeFeedID,
        activeFeedSyncedAt = config.activeFeed?.syncedAt.takeIf { state == TunnelState.RUNNING })

    private fun notification(snapshot: TunnelSnapshot): Notification {
        val title = "FlyxMesh · ${snapshot.state.label}"
        val rate = snapshot.samples.lastOrNull()?.let {
            "↑ ${byteCount(it.upload)}/s   ↓ ${byteCount(it.download)}/s"
        } ?: getString(R.string.widget_collecting).takeIf { snapshot.state == TunnelState.RUNNING }
        val text = listOfNotNull(snapshot.activeNodeName?.let(CountryFlag::labeledName), rate).joinToString("  ·  ")
        val open = PendingIntent.getActivity(this, 11, Intent(this, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE)
        val stop = PendingIntent.getService(this, 12, Intent(this, FlyxVpnService::class.java).setAction(ACTION_STOP), PendingIntent.FLAG_IMMUTABLE)
        return NotificationCompat.Builder(this, CHANNEL).setSmallIcon(R.drawable.flyx_mark)
            .setContentTitle(title).setContentText(text).setOnlyAlertOnce(true).setOngoing(true)
            .setForegroundServiceBehavior(NotificationCompat.FOREGROUND_SERVICE_IMMEDIATE)
            .setContentIntent(open).addAction(R.drawable.flyx_mark, "断开", stop).build()
    }

    internal fun builderFor(config: AppConfig): Builder {
        val builder = Builder().setSession("FlyxMesh")
            .setConfigureIntent(PendingIntent.getActivity(this, 13, Intent(this, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE))
        if (Build.VERSION.SDK_INT >= 29) builder.setMetered(false)
        val packages = config.perAppPackages.distinct().filterNot { it == packageName }
        when (config.perAppMode) {
            PerAppMode.INCLUDE -> {
                // Android enforces mutually exclusive allowlists and denylists.
                // Leaving this package off the allowlist keeps its sockets on the underlying network.
                val included = packages.count { name ->
                    try { builder.addAllowedApplication(name); true }
                    catch (_: PackageManager.NameNotFoundException) { false }
                }
                require(included > 0) { "请至少选择一个已安装应用" }
            }
            PerAppMode.OFF, PerAppMode.EXCLUDE -> {
                builder.addDisallowedApplication(packageName)
                if (config.perAppMode == PerAppMode.EXCLUDE) packages.forEach { name ->
                    try { builder.addDisallowedApplication(name) } catch (_: PackageManager.NameNotFoundException) { Unit }
                }
            }
        }
        return builder
    }

    internal fun establish(builder: Builder): ParcelFileDescriptor =
        checkNotNull(builder.establish()) { "无法建立 VPN 接口，请重新授权" }

    internal fun requireHttpProxySupport() {
        check(Build.VERSION.SDK_INT >= 29) { "系统 HTTP 代理需要 Android 10 或更高版本" }
    }

    internal fun openHttpProxy(config: AppConfig, port: Int): ParcelFileDescriptor {
        requireHttpProxySupport()
        val builder = builderFor(config).addAddress("172.19.0.1", 30)
            .allowFamily(OsConstants.AF_INET6)
        if (Build.VERSION.SDK_INT >= 29) {
            val exclusions = RuleEngine.bypassEntries(config.settings.proxyBypass).filter { it != "<local>" && '/' !in it }
            builder.setHttpProxy(ProxyInfo.buildDirectProxy("127.0.0.1", port, exclusions))
        }
        return establish(builder)
    }

    internal fun openMihomoTun(config: AppConfig): ParcelFileDescriptor = establish(builderFor(config)
        .setMtu(1500).addAddress("172.19.0.1", 30).addAddress("fdfe:dcba:9876::1", 126)
        .addRoute("0.0.0.0", 0).addRoute("::", 0).addDnsServer("172.19.0.2"))

    companion object {
        private const val CHANNEL = "flyxmesh-vpn"
        private const val NOTIFICATION = 130
        private const val ACTION_START = "io.flyxmesh.android.START"
        private const val ACTION_STOP = "io.flyxmesh.android.STOP"
        private const val ACTION_RELOAD = "io.flyxmesh.android.RELOAD"
        private const val ACTION_GROUP = "io.flyxmesh.android.GROUP"
        private const val EXTRA_GROUP = "group"
        private const val EXTRA_MEMBER = "member"
        private val executor = Executors.newSingleThreadScheduledExecutor()
        private class LiveProbe(val session: EngineSession, val config: AppConfig)
        @Volatile private var liveSession: LiveProbe? = null
        @Volatile var isActive: Boolean = false
            private set

        fun liveDelay(config: AppConfig, profile: ProxyProfile, url: String): Int? {
            val live = liveSession ?: return null
            if (config.engine != ProxyEngine.MIHOMO || FlyxState.status.value.state != TunnelState.RUNNING ||
                !config.sameProbeSource(live.config) || live.config.nodesByID[profile.id] != profile) return null
            val result = live.session.delay(profile, url)
            return result?.takeIf { liveSession === live && FlyxState.status.value.state == TunnelState.RUNNING }
        }

        fun connect(context: Context) {
            try {
                context.startForegroundService(Intent(context, FlyxVpnService::class.java).setAction(ACTION_START))
            } catch (error: RuntimeException) {
                FlyxState.reportVpnPreparationFailure(error.localizedMessage ?: "无法启动 VPN")
            }
        }

        fun stop(context: Context) {
            context.startService(Intent(context, FlyxVpnService::class.java).setAction(ACTION_STOP))
        }

        fun reload(context: Context) {
            if (FlyxState.status.value.state != TunnelState.STOPPED) {
                context.startService(Intent(context, FlyxVpnService::class.java).setAction(ACTION_RELOAD))
            }
        }

        fun switch(context: Context, group: String, member: String?) {
            if (FlyxState.status.value.state != TunnelState.STOPPED) {
                context.startService(Intent(context, FlyxVpnService::class.java).setAction(ACTION_GROUP)
                    .putExtra(EXTRA_GROUP, group).putExtra(EXTRA_MEMBER, member))
            }
        }

        private fun runtimeKey(config: AppConfig?): List<Any?>? = config?.let {
            val feed = it.activeFeed?.let { value -> listOf(value.id, value.kind, value.rules, value.groups, value.clashGroups,
                value.defaultAction, value.defaultTarget, value.syncedAt.takeIf { _ -> it.engine == ProxyEngine.SINGBOX },
                value.clashRouting.takeIf { _ -> it.engine == ProxyEngine.MIHOMO }) }
            listOf(it.engine, it.mode, it.activeProfile, it.activeProfiles, feed, it.groupSelections, it.xrayGroups,
                it.settings.httpPort, it.settings.socksPort, it.settings.proxyBypass, it.customRules,
                it.activeGroups, it.disabledFeedRuleSignatures, it.ruleFallback, it.perAppMode,
                it.perAppPackages.takeUnless { _ -> it.perAppMode == PerAppMode.OFF }, it.delayTestURL)
        }

        private fun redactError(message: String) = LogPrivacy.redact(message).take(300)
    }
}
