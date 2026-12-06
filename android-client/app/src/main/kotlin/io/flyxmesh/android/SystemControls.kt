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
import io.flyxmesh.android.core.CountryFlag
import io.flyxmesh.android.core.RoutingMode

class VpnPermissionActivity : ComponentActivity() {
    private val prepareVpn = registerForActivityResult(ActivityResultContracts.StartActivityForResult()) {
        if (it.resultCode == RESULT_OK) requestNotificationsOrConnect() else finish()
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
        val consent = VpnService.prepare(this)
        if (consent != null) prepareVpn.launch(consent) else requestNotificationsOrConnect()
    }

    private fun requestNotificationsOrConnect() {
        if (Build.VERSION.SDK_INT >= 33 && checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED &&
            !getPreferences(MODE_PRIVATE).getBoolean("notifications_requested", false)) {
            getPreferences(MODE_PRIVATE).edit().putBoolean("notifications_requested", true).apply()
            notifications.launch(Manifest.permission.POST_NOTIFICATIONS)
        } else connect()
    }

    private fun connect() {
        FlyxVpnService.connect(this)
        finish()
    }
}

class FlyxQuickTileService : TileService() {
    override fun onStartListening() {
        super.onStartListening()
        val state = FlyxState.readSnapshot()
        qsTile?.apply {
            label = "FlyxMesh"
            this.state = if (state.state == TunnelState.STOPPED) Tile.STATE_INACTIVE else Tile.STATE_ACTIVE
            contentDescription = listOfNotNull(state.state.label, state.activeNodeName).joinToString(" · ")
            if (Build.VERSION.SDK_INT >= 29) subtitle = state.activeNodeName?.let(CountryFlag::labeledName)
                ?.takeIf { state.state == TunnelState.RUNNING } ?: state.state.label
            updateTile()
        }
    }

    override fun onClick() {
        super.onClick()
        if (isLocked) unlockAndRun { toggle() } else toggle()
    }

    @Suppress("DEPRECATION")
    private fun toggle() {
        if (FlyxState.readSnapshot().state != TunnelState.STOPPED) {
            FlyxVpnService.stop(this)
        } else {
            val activity = Intent(this, VpnPermissionActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            if (Build.VERSION.SDK_INT >= 34) {
                startActivityAndCollapse(PendingIntent.getActivity(this, 41, activity,
                    PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT))
            } else startActivityAndCollapse(activity)
        }
    }
}

class FlyxStatusWidgetProvider : AppWidgetProvider() {
    override fun onUpdate(context: Context, manager: AppWidgetManager, ids: IntArray) {
        val snapshot = FlyxState.readSnapshot()
        val config = FlyxState.config.value
        val connected = snapshot.state == TunnelState.RUNNING
        val node = snapshot.activeNodeName.takeIf { snapshot.state != TunnelState.STOPPED } ?: config.displayedNode()
        val views = RemoteViews(context.packageName, R.layout.status_widget).apply {
            setTextViewText(R.id.widget_status, snapshot.state.label)
            setInt(R.id.widget_status, "setBackgroundResource", if (connected) R.drawable.widget_active else R.drawable.widget_pill)
            setTextViewText(R.id.widget_node, node?.let(CountryFlag::labeledName) ?: "未选择节点")
            setTextViewText(R.id.widget_speed, "↑ ${byteCount(snapshot.speed.upload)}/s     ↓ ${byteCount(snapshot.speed.download)}/s")
            setTextViewText(R.id.widget_toggle, if (snapshot.state == TunnelState.STOPPED) "连接" else "断开")
            setOnClickPendingIntent(R.id.widget_toggle, PendingIntent.getActivity(context, 31,
                Intent(context, VpnPermissionActivity::class.java), PendingIntent.FLAG_IMMUTABLE))
            setOnClickPendingIntent(R.id.widget_title, PendingIntent.getActivity(context, 32,
                Intent(context, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE))
            val controls = mapOf(RoutingMode.RULE to R.id.widget_rule, RoutingMode.GLOBAL to R.id.widget_global,
                RoutingMode.DIRECT to R.id.widget_direct)
            for ((mode, view) in controls) {
                setInt(view, "setBackgroundResource", if (config.mode == mode) R.drawable.widget_pill else android.R.color.transparent)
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
        private const val ACTION_MODE = "io.flyxmesh.android.WIDGET_MODE"
        private const val ACTION_WATCHDOG = "io.flyxmesh.android.WIDGET_WATCHDOG"
        private const val EXTRA_MODE = "mode"
        private var watchdogArmed = false
    }
}
