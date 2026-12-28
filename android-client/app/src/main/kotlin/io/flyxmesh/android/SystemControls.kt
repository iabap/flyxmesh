package io.flyxmesh.android

import android.Manifest
import android.app.AlarmManager
import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.VpnService
import android.os.Build
import android.os.Bundle
import android.os.SystemClock
import android.service.quicksettings.Tile
import android.service.quicksettings.TileService
import android.widget.RemoteViews
import androidx.activity.ComponentActivity
import androidx.activity.result.contract.ActivityResultContracts
import androidx.core.content.edit
import androidx.core.net.toUri
import io.flyxmesh.android.core.CountryFlag
import io.flyxmesh.android.core.RoutingMode
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.launch

private fun screenIntent(context: Context, screen: Screen) = Intent(context, MainActivity::class.java).apply {
    action = Intent.ACTION_VIEW
    data = "flyxmesh://${screen.route}".toUri()
}

class VpnPermissionActivity : ComponentActivity() {
    private val prepareVpn = registerForActivityResult(ActivityResultContracts.StartActivityForResult()) {
        if (it.resultCode == RESULT_OK) requestNotificationsOrConnect()
        else {
            FlyxState.reportVpnPreparationFailure("未获得 VPN 授权，连接未启动。")
            finish()
        }
    }
    private val notifications = registerForActivityResult(ActivityResultContracts.RequestPermission()) {
        connect()
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (savedInstanceState != null) return
        if (FlyxState.readSnapshot().state != TunnelState.STOPPED) {
            FlyxVpnService.stop(this)
            finish()
            return
        }
        if (!FlyxState.config.value.canStartRuntime) {
            startActivity(screenIntent(this, Screen.OVERVIEW))
            finish()
            return
        }
        try {
            val consent = VpnService.prepare(this)
            if (consent != null) prepareVpn.launch(consent) else requestNotificationsOrConnect()
        } catch (_: RuntimeException) {
            FlyxState.reportVpnPreparationFailure("系统无法打开 VPN 授权，请检查设备的 VPN 设置。")
            finish()
        }
    }

    private fun requestNotificationsOrConnect() {
        if (Build.VERSION.SDK_INT >= 33 && checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED &&
            !getPreferences(MODE_PRIVATE).getBoolean("notifications_requested", false)) {
            getPreferences(MODE_PRIVATE).edit { putBoolean("notifications_requested", true) }
            notifications.launch(Manifest.permission.POST_NOTIFICATIONS)
        } else connect()
    }

    private fun connect() {
        FlyxVpnService.connect(this)
        finish()
    }
}

class FlyxQuickTileService : TileService() {
    private var scope: CoroutineScope? = null
    private var observer: Job? = null

    override fun onStartListening() {
        super.onStartListening()
        render(FlyxState.readSnapshot())
        observer?.cancel()
        scope?.cancel()
        val liveScope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
        scope = liveScope
        observer = liveScope.launch {
            FlyxState.status.collectLatest { snapshot ->
                render(if (snapshot.state != TunnelState.STOPPED && !FlyxVpnService.isActive) FlyxState.readSnapshot() else snapshot)
            }
        }
    }

    override fun onStopListening() {
        observer?.cancel()
        observer = null
        scope?.cancel()
        scope = null
        super.onStopListening()
    }

    override fun onClick() {
        super.onClick()
        if (isLocked) unlockAndRun { toggle() } else toggle()
    }

    private fun render(snapshot: TunnelSnapshot) {
        qsTile?.apply {
            label = "FlyxMesh"
            state = if (snapshot.state == TunnelState.STOPPED) Tile.STATE_INACTIVE else Tile.STATE_ACTIVE
            val config = FlyxState.config.value
            val setup = snapshot.state == TunnelState.STOPPED && !config.canStartRuntime
            val prompt = if (config.needsInitialSetup) "添加线路" else "检查节点"
            contentDescription = if (setup) "打开 FlyxMesh $prompt" else listOfNotNull(snapshot.state.label, snapshot.activeNodeName).joinToString(" · ")
            if (Build.VERSION.SDK_INT >= 29) {
                subtitle = if (setup) prompt else snapshot.activeNodeName?.let(CountryFlag::labeledName)
                    ?.takeIf { snapshot.state == TunnelState.RUNNING } ?: snapshot.state.label
            }
            updateTile()
        }
    }

    private fun toggle() {
        val current = FlyxState.readSnapshot()
        if (current.state != TunnelState.STOPPED) {
            render(current.copy(state = TunnelState.STOPPED))
            FlyxVpnService.stop(this)
        } else if (FlyxState.config.value.canStartRuntime && VpnService.prepare(this) == null) {
            // VPN consent is already granted: start the foreground VPN service directly without
            // launching a transparent activity (which OEM ROMs often block in the background).
            render(current.copy(state = TunnelState.STARTING))
            FlyxVpnService.connect(this)
        } else {
            val target = if (!FlyxState.config.value.canStartRuntime) screenIntent(this, Screen.OVERVIEW)
                else Intent(this, VpnPermissionActivity::class.java)
            val activity = target.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            if (Build.VERSION.SDK_INT >= 34) {
                startActivityAndCollapse(PendingIntent.getActivity(this, 41, activity,
                    PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT))
            } else {
                // The PendingIntent overload is only available from Android 14.
                @Suppress("DEPRECATION", "StartActivityAndCollapseDeprecated")
                startActivityAndCollapse(activity)
            }
        }
    }
}

class FlyxStatusWidgetProvider : AppWidgetProvider() {
    override fun onUpdate(context: Context, manager: AppWidgetManager, ids: IntArray) {
        val snapshot = FlyxState.readSnapshot()
        val config = FlyxState.config.value
        val connected = snapshot.state == TunnelState.RUNNING
        val setup = snapshot.state == TunnelState.STOPPED && !config.canStartRuntime
        val node = snapshot.activeNodeName.takeIf { snapshot.state != TunnelState.STOPPED } ?: config.displayedNode()
        val remaining = config.activeFeed?.meta?.remainingBytes
        val speed = when {
            setup && config.needsInitialSetup -> context.getString(R.string.widget_setup_hint)
            setup -> context.getString(R.string.widget_switch_hint)
            connected && snapshot.samples.isEmpty() -> context.getString(R.string.widget_collecting)
            connected -> "↓ ${byteCount(snapshot.speed.download)}/s     ↑ ${byteCount(snapshot.speed.upload)}/s"
            remaining == 0L -> "流量已用尽"
            remaining != null -> "剩余 ${byteCount(remaining)}"
            else -> config.activeFeed?.name ?: "手动节点"
        }
        fun open(screen: Screen, code: Int): PendingIntent {
            val intent = screenIntent(context, screen)
            return PendingIntent.getActivity(context, code, intent, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        }
        val views = RemoteViews(context.packageName, R.layout.status_widget).apply {
            setTextViewText(R.id.widget_status, snapshot.state.label)
            setInt(R.id.widget_status, "setBackgroundResource", if (connected) R.drawable.widget_active else R.drawable.widget_pill)
            setTextColor(R.id.widget_status, context.getColor(if (connected) R.color.flyx_success else R.color.flyx_accent))
            val label = when (node) {
                "DIRECT" -> "直连"
                "REJECT", "REJECT-DROP" -> "拒绝"
                null -> context.getString(R.string.widget_no_node)
                else -> CountryFlag.labeledName(node)
            }
            setTextViewText(R.id.widget_node, label)
            setContentDescription(R.id.widget_node, "$label · 查看节点")
            setTextViewText(R.id.widget_speed, speed)
            setContentDescription(R.id.widget_speed, "$speed · ${if (connected || setup) "查看概览" else "管理订阅"}")
            val overview = open(Screen.OVERVIEW, 32)
            setTextViewText(R.id.widget_toggle, when {
                setup -> context.getString(R.string.widget_setup)
                snapshot.state == TunnelState.STOPPED -> "连接"
                else -> "断开"
            })
            val toggle = if (setup) overview else PendingIntent.getBroadcast(context, 31,
                Intent(context, FlyxStatusWidgetProvider::class.java).setAction(ACTION_TOGGLE),
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
            setOnClickPendingIntent(R.id.widget_toggle, toggle)
            setOnClickPendingIntent(R.id.widget_title, overview)
            setOnClickPendingIntent(R.id.widget_status, overview)
            setOnClickPendingIntent(R.id.widget_node, open(Screen.NODES, 36))
            setOnClickPendingIntent(R.id.widget_speed, if (connected || setup) overview else open(Screen.SUBSCRIPTIONS, 37))
            val controls = mapOf(RoutingMode.RULE to R.id.widget_rule, RoutingMode.GLOBAL to R.id.widget_global,
                RoutingMode.DIRECT to R.id.widget_direct)
            for ((mode, view) in controls) {
                setInt(view, "setBackgroundResource", if (config.mode == mode) R.drawable.widget_pill else android.R.color.transparent)
                setTextColor(view, context.getColor(if (config.mode == mode) R.color.flyx_accent else R.color.flyx_muted))
                setContentDescription(view, if (config.mode == mode) "${mode.title}，已选中" else "切换到${mode.title}")
                val change = Intent(context, FlyxStatusWidgetProvider::class.java).setAction(ACTION_MODE).putExtra(EXTRA_MODE, mode.name)
                setOnClickPendingIntent(view, PendingIntent.getBroadcast(context, 33 + mode.ordinal, change,
                    PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT))
            }
        }
        ids.forEach { manager.updateAppWidget(it, views) }
        val alarm = context.getSystemService(AlarmManager::class.java)
        val watchdog = watchdog(context)
        if (snapshot.state != TunnelState.STOPPED && ids.isNotEmpty()) {
            // Keep one watchdog armed across process death. Heartbeat broadcasts also render immediately.
            val pending = PendingIntent.getBroadcast(context, 39,
                Intent(context, FlyxStatusWidgetProvider::class.java).setAction(ACTION_WATCHDOG),
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_NO_CREATE)
            if (pending == null || !watchdogArmed) {
                watchdogArmed = true
                alarm.setAndAllowWhileIdle(AlarmManager.ELAPSED_REALTIME_WAKEUP, SystemClock.elapsedRealtime() + 46_000, watchdog)
            }
        } else {
            watchdogArmed = false
            alarm.cancel(watchdog)
        }
    }

    override fun onReceive(context: Context, intent: Intent) {
        super.onReceive(context, intent)
        when (intent.action) {
            ACTION_TOGGLE -> {
                if (FlyxState.readSnapshot().state != TunnelState.STOPPED) {
                    FlyxVpnService.stop(context)
                } else if (!FlyxState.config.value.canStartRuntime) {
                    context.startActivity(screenIntent(context, Screen.OVERVIEW).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                } else if (VpnService.prepare(context) == null) {
                    FlyxVpnService.connect(context)
                } else {
                    context.startActivity(Intent(context, VpnPermissionActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                }
                refresh(context)
            }
            ACTION_MODE -> {
                val mode = RoutingMode.entries.find { it.name == intent.getStringExtra(EXTRA_MODE) } ?: return
                if (FlyxState.config.value.mode != mode) {
                    runCatching {
                        FlyxState.update { it.copy(mode = mode) }
                        FlyxVpnService.reload(context)
                    }.onFailure { FlyxState.log("error", "无法切换路由模式") }
                }
                refresh(context)
            }
            FlyxState.ACTION_STATUS -> refresh(context)
            ACTION_WATCHDOG -> {
                watchdogArmed = false
                refresh(context)
                TileService.requestListeningState(context, ComponentName(context, FlyxQuickTileService::class.java))
            }
        }
    }

    override fun onDisabled(context: Context) {
        watchdogArmed = false
        context.getSystemService(AlarmManager::class.java).cancel(watchdog(context))
    }

    private fun refresh(context: Context) {
        val manager = AppWidgetManager.getInstance(context)
        onUpdate(context, manager, manager.getAppWidgetIds(ComponentName(context, FlyxStatusWidgetProvider::class.java)))
    }

    private fun watchdog(context: Context) = PendingIntent.getBroadcast(context, 39,
        Intent(context, FlyxStatusWidgetProvider::class.java).setAction(ACTION_WATCHDOG), PendingIntent.FLAG_IMMUTABLE)

    companion object {
        private const val ACTION_TOGGLE = "io.flyxmesh.android.WIDGET_TOGGLE"
        private const val ACTION_MODE = "io.flyxmesh.android.WIDGET_MODE"
        private const val ACTION_WATCHDOG = "io.flyxmesh.android.WIDGET_WATCHDOG"
        private const val EXTRA_MODE = "mode"
        private var watchdogArmed = false
    }
}
