package io.flyxmesh.android

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import io.flyxmesh.android.core.*

@Composable
internal fun OverviewScreen(config: AppConfig, status: TunnelSnapshot, model: FlyxViewModel, toggle: () -> Unit,
                            nodes: () -> Unit, subscriptions: () -> Unit, diagnostics: () -> Unit, modifier: Modifier) {
    val versions by model.versions.collectAsState()
    val delays by model.delays.collectAsState()
    val testing by model.testing.collectAsState()
    val updateState by model.updateState.collectAsState()
    val context = LocalContext.current
    val color = MaterialTheme.colorScheme
    val connected = status.state == TunnelState.RUNNING
    val live = status.takeIf { it.matchesRunningConfig(config) }
    val group = config.primaryGroup.takeIf { config.mode == RoutingMode.RULE }
    val name = if (group == null) live?.activeNodeName ?: config.displayedNode() else config.displayedNode(live?.policyMembers.orEmpty())
    val profile = config.activeProfiles.firstOrNull { it.name == name }
    val activeTitle = when (name) {
        "DIRECT" -> "直连"
        "REJECT" -> "拒绝"
        null -> when {
            group == null -> "选择节点"
            connected -> "等待策略组选择节点"
            else -> "连接后查看策略组节点"
        }
        else -> CountryFlag.labeledName(name)
    }
    val engines = ProxyEngine.entries.filter { BuildConfig.HAS_FLYX_CORE || it == ProxyEngine.HTTPS }
    Page(modifier) {
        item {
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                Box(Modifier.size(42.dp).clip(Compact).background(color.surfaceContainerHigh)
                    .border(1.dp, color.outlineVariant, Compact), contentAlignment = Alignment.Center) {
                    FlyxBrandMark(color.onSurface, Modifier.size(32.dp))
                }
                Column(Modifier.weight(1f)) {
                    Text("FlyxMesh", style = MaterialTheme.typography.headlineSmall, fontWeight = FontWeight.Bold)
                    Muted("概览")
                }
                if (engines.size > 1) Picker(config.engine.title, engines, model::chooseEngine, ProxyEngine::title)
                else Badge("HTTPS")
            }
        }
        item {
            Panel {
                Row(
                    Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(10.dp)
                ) {
                    Column(
                        Modifier.weight(1f).clip(Compact)
                            .clickable(role = Role.Button, onClickLabel = "查看节点", onClick = nodes)
                            .heightIn(min = 48.dp).padding(vertical = 4.dp),
                        verticalArrangement = Arrangement.spacedBy(3.dp)
                    ) {
                        Muted("当前节点")
                        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                            Text(activeTitle, Modifier.weight(1f, fill = false), style = MaterialTheme.typography.titleLarge,
                                fontWeight = FontWeight.SemiBold, maxLines = 2, overflow = TextOverflow.Ellipsis)
                            Text("›", style = MaterialTheme.typography.titleLarge, color = color.onSurfaceVariant)
                        }
                    }
                    val toggleLabel = when (status.state) {
                        TunnelState.RUNNING -> "断开"
                        TunnelState.STARTING -> "取消连接"
                        TunnelState.STOPPED -> "连接"
                    }
                    val buttonPadding = PaddingValues(horizontal = 16.dp, vertical = 8.dp)
                    if (status.state == TunnelState.STOPPED) {
                        Button(toggle, Modifier.heightIn(min = 48.dp), contentPadding = buttonPadding) { Text(toggleLabel) }
                    } else {
                        FilledTonalButton(toggle, Modifier.heightIn(min = 48.dp), contentPadding = buttonPadding) { Text(toggleLabel) }
                    }
                }
                Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    Badge(status.state.label, if (connected) color.secondary else color.onSurfaceVariant)
                    val context = group?.name ?: profile?.protocolName?.uppercase()
                    if (context == null) Spacer(Modifier.weight(1f))
                    else Muted(context, Modifier.weight(1f), maxLines = 1)
                    profile?.let { NodeLatency(delays[it.id], it.id in testing) }
                }
                status.lastError?.let { Text(it, color = color.error, style = MaterialTheme.typography.bodySmall) }
                Segments(RoutingMode.entries, config.mode, RoutingMode::title) { mode ->
                    model.update { it.copy(mode = mode) }
                }
                Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                    Muted("来源 · ${config.activeFeed?.name ?: "手动节点"}", Modifier.weight(1f), maxLines = 2)
                    TextButton(diagnostics) { Text("出口体检") }
                }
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
            Panel {
                PanelHeader("实时流量")
                if (connected) {
                    Row(horizontalArrangement = Arrangement.spacedBy(14.dp), modifier = Modifier.fillMaxWidth()) {
                        Rate("↑ 上传", status.speed.upload, Modifier.weight(1f), true)
                        Rate("↓ 下载", status.speed.download, Modifier.weight(1f), false)
                    }
                    TrafficChart(status.samples)
                    Muted("总计  ↑ ${byteCount(status.totals.uploadedBytes)}   ↓ ${byteCount(status.totals.downloadedBytes)}")
                } else {
                    Muted("连接后显示实时速率")
                }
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
                SettingRow("FlyxCore", versions.entries.joinToString(" · ") { "${it.key.title} ${it.value}" }.ifBlank { "正在读取内核版本" })
                HorizontalDivider(color = color.outlineVariant)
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
