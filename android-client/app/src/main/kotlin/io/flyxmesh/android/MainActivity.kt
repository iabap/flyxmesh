package io.flyxmesh.android

import android.content.Intent
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.SystemBarStyle
import androidx.activity.compose.BackHandler
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.saveable.rememberSaveableStateHolder
import androidx.compose.ui.platform.LocalFocusManager
import androidx.lifecycle.ViewModelProvider
import io.flyxmesh.android.core.ConnectionRule
import io.flyxmesh.android.core.ThemePreference
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.collectLatest

internal enum class Screen(val title: String, val route: String, val icon: Int) {
    OVERVIEW("概览", "overview", R.drawable.nav_overview),
    NODES("节点", "nodes", R.drawable.nav_nodes),
    DIAGNOSTICS("检测", "diagnostics", R.drawable.nav_diagnostics),
    SUBSCRIPTIONS("订阅", "subscriptions", R.drawable.nav_subscriptions),
    MORE("更多", "more", R.drawable.nav_more)
}

internal enum class Detail(val title: String) {
    PER_APP("分应用代理"), RULES("自定义规则"), LOGS("运行日志")
}

class MainActivity : ComponentActivity() {
    private val deepLink = MutableStateFlow<Pair<String, Long>?>(null)

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (savedInstanceState == null) acceptLink(intent)
        enableEdgeToEdge()
        val model = ViewModelProvider(this)[FlyxViewModel::class.java]
        setContent { FlyxApp(model) }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        acceptLink(intent)
    }

    private fun acceptLink(intent: Intent) {
        val uri = intent.data ?: return
        if (uri.scheme != "flyxmesh") return
        val route = uri.host ?: return
        deepLink.value = route to System.nanoTime()
    }

    @Composable
    private fun FlyxApp(model: FlyxViewModel) {
        val config by FlyxState.config.collectAsState()
        val status by FlyxState.status.collectAsState()
        val link by deepLink.collectAsState()
        var screen by rememberSaveable { mutableStateOf(Screen.OVERVIEW) }
        var detail by rememberSaveable { mutableStateOf<Detail?>(null) }
        var ruleFocus by remember { mutableStateOf<ConnectionRule?>(null) }
        var addedRequest by rememberSaveable(config.activeFeedID, config.engine) { mutableStateOf<String?>(null) }
        var requestBackup by rememberSaveable { mutableStateOf(false) }
        val tabState = rememberSaveableStateHolder()
        val sourceState = key(config.activeFeedID, config.engine) { rememberSaveableStateHolder() }
        val reselect = remember { MutableSharedFlow<Unit>(extraBufferCapacity = 1) }
        val focus = LocalFocusManager.current
        fun closeDetail() {
            ruleFocus = null
            detail = null
        }
        val snack = remember { SnackbarHostState() }
        val dark = when (config.theme) {
            ThemePreference.SYSTEM -> isSystemInDarkTheme()
            ThemePreference.LIGHT -> false
            ThemePreference.DARK -> true
        }
        val openToggle = { startActivity(Intent(this, VpnPermissionActivity::class.java)) }
        LaunchedEffect(dark) {
            val style = if (dark) SystemBarStyle.dark(android.graphics.Color.TRANSPARENT)
                else SystemBarStyle.light(android.graphics.Color.TRANSPARENT, android.graphics.Color.TRANSPARENT)
            enableEdgeToEdge(statusBarStyle = style, navigationBarStyle = style)
        }
        LaunchedEffect(link) {
            val route = link?.first ?: return@LaunchedEffect
            closeDetail()
            if (route == "toggle") {
                screen = Screen.OVERVIEW
                openToggle()
            } else Screen.entries.find { it.route == route }?.let { screen = it }
            deepLink.value = null
        }
        LaunchedEffect(model) { model.messages.collectLatest { snack.showSnackbar(it) } }
        BackHandler(detail != null || screen != Screen.OVERVIEW) {
            if (detail != null) closeDetail() else screen = Screen.OVERVIEW
        }
        FlyxTheme(dark) {
            AppFrame(screen, detail, snack, select = { tab ->
                focus.clearFocus()
                if (screen == tab && detail == null) reselect.tryEmit(Unit)
                closeDetail()
                screen = tab
            }) { modifier ->
                when (detail) {
                    Detail.PER_APP -> PerAppScreen(config, model, ::closeDetail, modifier)
                    Detail.RULES -> RulesScreen(config, model, ::closeDetail, modifier, ruleFocus)
                    Detail.LOGS -> LogsScreen(::closeDetail, modifier, model::notify)
                    null -> CompositionLocalProvider(LocalPageReselect provides reselect) {
                        val holder = if (screen == Screen.NODES || screen == Screen.DIAGNOSTICS) sourceState else tabState
                        holder.SaveableStateProvider(screen.route) {
                            when (screen) {
                                Screen.OVERVIEW -> OverviewScreen(config, status, model, openToggle, { screen = Screen.NODES },
                                    { screen = Screen.SUBSCRIPTIONS }, {
                                        sourceState.removeState(Screen.DIAGNOSTICS.route)
                                        screen = Screen.DIAGNOSTICS
                                    }, { detail = Detail.LOGS }, modifier)
                                Screen.NODES -> NodesScreen(config, status, model, { screen = Screen.SUBSCRIPTIONS }, modifier,
                                    requestedAddedFeed = addedRequest, consumed = { addedRequest = null })
                                Screen.DIAGNOSTICS -> DiagnosticsScreen(config, model, {
                                    ruleFocus = it
                                    detail = Detail.RULES
                                }, modifier, model.connectionReview) { screen = Screen.OVERVIEW }
                                Screen.SUBSCRIPTIONS -> SubscriptionsScreen(config, status, model, { screen = Screen.NODES }, modifier,
                                    showAdded = { id ->
                                        if (id == config.activeFeedID) {
                                            addedRequest = id
                                            screen = Screen.NODES
                                        }
                                    },
                                    requestBackup = requestBackup, onBackupShown = { requestBackup = false })
                                Screen.MORE -> MoreScreen(config, model, { detail = it }, modifier) {
                                    requestBackup = true
                                    screen = Screen.SUBSCRIPTIONS
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}
