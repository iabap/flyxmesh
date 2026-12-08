package io.flyxmesh.android

import android.content.Intent
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.SystemBarStyle
import androidx.activity.compose.BackHandler
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Home
import androidx.compose.material.icons.automirrored.filled.List
import androidx.compose.material.icons.filled.Search
import androidx.compose.material.icons.filled.Settings
import androidx.compose.material.icons.filled.Star
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import androidx.lifecycle.ViewModelProvider
import io.flyxmesh.android.core.ConnectionRule
import io.flyxmesh.android.core.ThemePreference
import kotlinx.coroutines.flow.MutableStateFlow

internal enum class Screen(val title: String, val route: String) {
    OVERVIEW("概览", "overview"), NODES("节点", "nodes"), DIAGNOSTICS("检测", "diagnostics"),
    SUBSCRIPTIONS("订阅", "subscriptions"), MORE("更多", "more")
}

internal enum class Detail(val title: String) {
    PER_APP("分应用代理"), RULES("自定义规则"), LOGS("实时日志")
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
            detail = null
            if (route == "toggle") {
                screen = Screen.OVERVIEW
                openToggle()
            } else Screen.entries.find { it.route == route }?.let { screen = it }
            deepLink.value = null
        }
        LaunchedEffect(model) { model.messages.collect { snack.showSnackbar(it) } }
        BackHandler(detail != null || screen != Screen.OVERVIEW) {
            if (detail != null) detail = null else screen = Screen.OVERVIEW
        }
        FlyxTheme(dark) {
            Scaffold(
                modifier = Modifier.fillMaxSize(),
                snackbarHost = { SnackbarHost(snack) },
                bottomBar = {
                    if (detail == null) NavigationBar(containerColor = MaterialTheme.colorScheme.surface, tonalElevation = 0.dp) {
                        val icons = listOf(Icons.Filled.Home, Icons.AutoMirrored.Filled.List, Icons.Filled.Search, Icons.Filled.Star, Icons.Filled.Settings)
                        Screen.entries.forEachIndexed { index, tab ->
                            NavigationBarItem(
                                selected = tab == screen, onClick = { screen = tab },
                                icon = { Icon(icons[index], null) }, label = { Text(tab.title) },
                                colors = NavigationBarItemDefaults.colors(indicatorColor = MaterialTheme.colorScheme.primaryContainer,
                                    selectedIconColor = MaterialTheme.colorScheme.primary,
                                    selectedTextColor = MaterialTheme.colorScheme.primary, unselectedIconColor = MaterialTheme.colorScheme.onSurfaceVariant)
                            )
                        }
                    }
                },
                containerColor = MaterialTheme.colorScheme.background,
                contentColor = MaterialTheme.colorScheme.onBackground
            ) { insets ->
                val modifier = Modifier.fillMaxSize().padding(insets)
                when (detail) {
                    Detail.PER_APP -> PerAppScreen(config, model, { detail = null }, modifier)
                    Detail.RULES -> RulesScreen(config, model, { detail = null }, modifier, ruleFocus)
                    Detail.LOGS -> LogsScreen({ detail = null }, modifier)
                    null -> when (screen) {
                        Screen.OVERVIEW -> OverviewScreen(config, status, model, openToggle, { screen = Screen.NODES },
                            { screen = Screen.SUBSCRIPTIONS }, { screen = Screen.DIAGNOSTICS }, modifier)
                        Screen.NODES -> NodesScreen(config, status, model, modifier)
                        Screen.DIAGNOSTICS -> DiagnosticsScreen(config, model, {
                            ruleFocus = it
                            detail = Detail.RULES
                        }, modifier)
                        Screen.SUBSCRIPTIONS -> SubscriptionsScreen(config, status, model, { screen = Screen.NODES }, modifier)
                        Screen.MORE -> MoreScreen(config, model, { ruleFocus = null; detail = it }, modifier)
                    }
                }
            }
        }
    }
}
