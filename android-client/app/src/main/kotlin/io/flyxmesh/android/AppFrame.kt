package io.flyxmesh.android

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.unit.dp

@Composable
internal fun AppFrame(screen: Screen, detail: Detail?, snack: SnackbarHostState,
                      select: (Screen) -> Unit, content: @Composable (Modifier) -> Unit) {
    val colors = MaterialTheme.colorScheme
    BoxWithConstraints(Modifier.fillMaxSize()) {
        val rail = maxWidth >= 720.dp || (maxWidth >= 560.dp && maxHeight < 480.dp)
        Scaffold(
            snackbarHost = { SnackbarHost(snack) },
            bottomBar = { if (!rail && detail == null) BottomTabs(screen, select) },
            containerColor = colors.background,
            contentColor = colors.onBackground
        ) { insets ->
            Row(Modifier.fillMaxSize().padding(insets).consumeWindowInsets(insets)) {
                if (rail) {
                    SideTabs(screen, select)
                    VerticalDivider(color = colors.outlineVariant)
                }
                // Keep the content slot stable as a resizable window crosses a breakpoint.
                Box(Modifier.weight(1f).fillMaxHeight(), contentAlignment = Alignment.TopCenter) {
                    val maximum = when {
                        detail != null -> 820.dp
                        screen == Screen.OVERVIEW || screen == Screen.NODES -> 1160.dp
                        screen == Screen.DIAGNOSTICS -> 960.dp
                        else -> 820.dp
                    }
                    content(Modifier.widthIn(max = maximum).fillMaxSize())
                }
            }
        }
    }
}

@Composable
private fun BottomTabs(screen: Screen, select: (Screen) -> Unit) {
    val colors = MaterialTheme.colorScheme
    NavigationBar(containerColor = colors.surface, tonalElevation = 0.dp) {
        Screen.entries.forEach { tab ->
            NavigationBarItem(
                selected = tab == screen, onClick = { select(tab) },
                icon = { Icon(painterResource(tab.icon), null) }, label = { Text(tab.title) },
                colors = NavigationBarItemDefaults.colors(indicatorColor = colors.primaryContainer,
                    selectedIconColor = colors.primary, selectedTextColor = colors.primary,
                    unselectedIconColor = colors.onSurfaceVariant)
            )
        }
    }
}

@Composable
private fun SideTabs(screen: Screen, select: (Screen) -> Unit) {
    val colors = MaterialTheme.colorScheme
    Surface(color = colors.surface) {
        BoxWithConstraints(Modifier.fillMaxHeight().width(84.dp)) {
            val scale = LocalDensity.current.fontScale
            val showLabels = maxHeight >= 398.dp * scale.coerceAtLeast(1f)
            val spacious = maxHeight >= 560.dp && showLabels
            val gap = if (spacious) 14.dp else if (showLabels) 6.dp else 0.dp
            Column(
                Modifier.fillMaxSize().verticalScroll(rememberScrollState()).selectableGroup(),
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(gap, if (spacious) Alignment.Top else Alignment.CenterVertically)
            ) {
                if (spacious) Spacer(Modifier.height(26.dp))
                Screen.entries.forEach { tab ->
                    NavigationRailItem(
                        selected = screen == tab, onClick = { select(tab) },
                        icon = { Icon(painterResource(tab.icon), if (showLabels) null else tab.title) },
                        label = if (showLabels) ({ Text(tab.title) }) else null,
                        colors = NavigationRailItemDefaults.colors(indicatorColor = colors.primaryContainer,
                            selectedIconColor = colors.primary, selectedTextColor = colors.primary,
                            unselectedIconColor = colors.onSurfaceVariant)
                    )
                }
            }
        }
    }
}
