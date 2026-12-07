package io.flyxmesh.android

import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.tween
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import io.flyxmesh.android.core.*

@Composable
internal fun OverviewScreen(config: AppConfig, status: TunnelSnapshot, model: FlyxViewModel, toggle: () -> Unit,
                            nodes: () -> Unit, subscriptions: () -> Unit, perApp: () -> Unit, modifier: Modifier) {
    val versions by model.versions.collectAsState()
    val delays by model.delays.collectAsState()
    val testing by model.testing.collectAsState()
    val updateState by model.updateState.collectAsState()
    val context = LocalContext.current
    val color = MaterialTheme.colorScheme
    val connected = status.state == TunnelState.RUNNING
    val active = config.activeProfile
    val name = (status.activeNodeName.takeIf { connected } ?: config.displayedNode())
    val profile = config.activeProfiles.find { it.name == name } ?: active
    val engines = ProxyEngine.entries.filter { BuildConfig.HAS_FLYX_CORE || it == ProxyEngine.HTTPS }
    var entered by remember { mutableStateOf(false) }
    val heroAlpha by animateFloatAsState(if (entered) 1f else .75f, tween(320), label = "overview-entrance")
    LaunchedEffect(Unit) { entered = true }
    Page(modifier) {
        item {
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                Box(Modifier.size(42.dp).clip(Compact).background(color.primary), contentAlignment = Alignment.Center) {
                    FlyxBrandMark(color.onPrimary, Modifier.size(32.dp))
                }
                Column(Modifier.weight(1f)) {
                    Text("FlyxMesh", style = MaterialTheme.typography.headlineSmall, fontWeight = FontWeight.Bold)
                    Muted("概览")
                }
                if (engines.size > 1) Picker(config.engine.title, engines, model::chooseEngine, ProxyEngine::title)
                else Badge("HTTPS")
            }
        }
        val updateInfo = updateState.info
        if (!updateState.dismissed && updateInfo != null &&
            updateState.phase in setOf(UpdatePhase.AVAILABLE, UpdatePhase.DOWNLOADING, UpdatePhase.VERIFYING, UpdatePhase.READY)) {
            item {
                Panel {
                    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.SpaceBetween) {
                        Column(Modifier.weight(1f)) {
                            Text("发现新版本 ${updateInfo.version}", fontWeight = FontWeight.SemiBold)
                            Muted(when (updateState.phase) {
                                UpdatePhase.DOWNLOADING -> if (updateState.totalBytes > 0) "正在下载 ${byteCount(updateState.downloadedBytes)} / ${byteCount(updateState.totalBytes)}" else "正在下载更新包…"
                                UpdatePhase.VERIFYING -> "正在校验 SHA-256…"
                                UpdatePhase.READY -> "已就绪，点击立即覆盖安装"
                                else -> if (updateInfo.size > 0) "安装包约 ${byteCount(updateInfo.size)} · 保留现有订阅与配置" else "点击应用内下载安装"
                            })
                        }
                        if (updateState.phase == UpdatePhase.AVAILABLE) {
                            TextButton(model::dismissUpdateBanner) { Text("稍后") }
                        }
                    }
                    if (updateState.phase == UpdatePhase.DOWNLOADING || updateState.phase == UpdatePhase.VERIFYING) {
                        if (updateState.phase == UpdatePhase.DOWNLOADING && updateState.totalBytes > 0) {
                            LinearProgressIndicator(
                                progress = { (updateState.downloadedBytes.toFloat() / updateState.totalBytes.toFloat()).coerceIn(0f, 1f) },
                                modifier = Modifier.fillMaxWidth()
                            )
                        } else {
                            LinearProgressIndicator(Modifier.fillMaxWidth())
                        }
                    }
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        when (updateState.phase) {
                            UpdatePhase.AVAILABLE -> {
                                if (updateInfo.downloadUrl != null) {
                                    Button(model::downloadAndInstallUpdate) { Text("下载并安装") }
                                }
                                TextButton({ AppUpdater.openReleasePage(context, updateInfo.releaseUrl) }) { Text("发布页") }
                            }
                            UpdatePhase.READY -> Button(model::installDownloadedApk) { Text("立即安装") }
                            else -> Unit
                        }
                    }
                }
            }
        }
        item {
            Surface(Modifier.fillMaxWidth().graphicsLayer { alpha = heroAlpha }, shape = Compact,
                color = color.primaryContainer, contentColor = color.onPrimaryContainer) {
                Box(Modifier.background(Brush.horizontalGradient(listOf(color.primaryContainer, color.surfaceContainerHigh)))) {
                    FlyxBrandMark(color.primary.copy(alpha = .15f), Modifier.size(153.dp).align(Alignment.CenterEnd).offset(x = 13.dp))
                    Column(Modifier.padding(18.dp), verticalArrangement = Arrangement.spacedBy(11.dp)) {
                        Badge("●  ${status.state.label}", if (connected) color.secondary else color.primary)
                        Text(when (status.state) {
                            TunnelState.RUNNING -> "代理运行中"
                            TunnelState.STARTING -> "正在连接"
                            TunnelState.STOPPED -> "代理已断开"
                        }, style = MaterialTheme.typography.headlineSmall, fontWeight = FontWeight.Bold)
                        Button(toggle, contentPadding = PaddingValues(horizontal = 22.dp, vertical = 10.dp)) {
                            Text(when (status.state) {
                                TunnelState.RUNNING -> "断开"
                                TunnelState.STARTING -> "取消连接"
                                TunnelState.STOPPED -> "连接"
                            }, fontWeight = FontWeight.Bold)
                        }
                        status.lastError?.let { Text(it, color = color.error, style = MaterialTheme.typography.bodySmall) }
                    }
                }
            }
        }
        item {
            Panel {
                SettingRow(if (name == null) "选择节点" else CountryFlag.labeledName(name),
                    config.primaryGroup?.name ?: (config.activeFeed?.name ?: "手动节点"), nodes) {
                    profile?.let { Latency(delays[it.id], it.id in testing) }
                }
                Segments(RoutingMode.entries, config.mode, RoutingMode::title) { mode ->
                    model.update { it.copy(mode = mode) }
                }
            }
        }
        item {
            Panel {
                PanelHeader("实时流量") { Muted(profile?.let { delays[it.id]?.takeIf { ms -> ms > 0 }?.let { ms -> "$ms ms" } } ?: "— ms") }
                Row(horizontalArrangement = Arrangement.spacedBy(14.dp), modifier = Modifier.fillMaxWidth()) {
                    Rate("↑ 上传", status.speed.upload, Modifier.weight(1f), true)
                    Rate("↓ 下载", status.speed.download, Modifier.weight(1f), false)
                }
                TrafficChart(status.samples)
                Muted("总计  ↑ ${byteCount(status.totals.uploadedBytes)}   ↓ ${byteCount(status.totals.downloadedBytes)}")
            }
        }
        item {
            Panel {
                PanelHeader("订阅额度") { TextButton(subscriptions) { Text("订阅") } }
                config.activeFeed?.let { feed ->
                    Text(feed.name, fontWeight = FontWeight.Medium, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    val meta = feed.meta
                    if (meta != null) Quota(meta) else Muted("未提供额度信息")
                } ?: Muted("当前使用手动节点")
            }
        }
        item {
            Panel {
                PanelHeader("运行详情") { status.transport?.let { Badge(it) } }
                Segments(engines, config.engine, ProxyEngine::title, model::chooseEngine)
                SettingRow("FlyxCore", versions.entries.joinToString(" · ") { "${it.key.title} ${it.value}" }.ifBlank { "正在读取内核版本" })
                HorizontalDivider(color = color.outlineVariant)
                SettingRow("自动故障转移", "测试备用节点并在当前节点不可用时切换") {
                    Switch(config.autoFailover, { checked -> model.update(reload = false) { it.copy(autoFailover = checked) } })
                }
                val activePort = status.localProxyPort ?: config.settings.httpPort
                val portLabel = if (status.localProxyPort != null && status.localProxyPort != config.settings.httpPort) {
                    "127.0.0.1:$activePort（原 ${config.settings.httpPort} 被占，已自动切换）"
                } else "127.0.0.1:$activePort"
                SettingRow("本地 HTTP 代理", portLabel) {
                    TextButton({
                        context.copyText("本地 HTTP 代理", "127.0.0.1:$activePort")
                        model.notify("已复制代理地址")
                    }) { Text("复制") }
                }
                SettingRow("分应用代理", config.perAppMode.title, perApp)
            }
        }
    }
}

@Composable
private fun Rate(label: String, rate: Long, modifier: Modifier, upload: Boolean) {
    Column(modifier) {
        Text(label, style = MaterialTheme.typography.labelSmall,
            color = if (upload) MaterialTheme.colorScheme.secondary else MaterialTheme.colorScheme.primary)
        Text("${byteCount(rate)}/s", fontWeight = FontWeight.SemiBold, fontFamily = FontFamily.Monospace,
            style = MaterialTheme.typography.titleMedium, maxLines = 1, overflow = TextOverflow.Ellipsis)
    }
}
