package io.flyxmesh.android

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.material3.*
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import io.flyxmesh.android.core.AppConfig
import io.flyxmesh.android.core.BackupPlan
import io.flyxmesh.android.core.DelayPreset
import io.flyxmesh.android.core.PerAppMode
import java.time.ZoneId
import java.time.format.DateTimeFormatter

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun BackupReviewSheet(
    plan: BackupPlan, config: AppConfig, running: Boolean,
    dismiss: () -> Unit, pickAgain: () -> Unit, confirm: (keepAppScope: Boolean) -> Unit
) {
    val colors = MaterialTheme.colorScheme
    val before = plan.before
    val after = plan.after
    var keepApps by rememberSaveable(plan) { mutableStateOf(plan.appsChanged && !plan.replacesAll) }
    val stale = !plan.isCurrent(config)
    val removals = buildList {
        if (plan.feedsRemoved > 0) add("${plan.feedsRemoved} 个订阅")
        if (plan.manualRemoved > 0) add("${plan.manualRemoved} 个手动节点")
    }.joinToString("和")
    val kind = when {
        plan.legacy -> "旧版配置"
        plan.replacesAll -> "Android 完整备份"
        plan.includesSecrets -> "完整备份"
        else -> "脱敏备份"
    }
    val time = remember(plan) {
        plan.exportedAt?.let { date ->
            DateTimeFormatter.ofPattern("yyyy-MM-dd HH:mm").withZone(ZoneId.systemDefault()).format(date)
        }
    }
    ModalBottomSheet(onDismissRequest = dismiss, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
        containerColor = colors.surface) {
        Column(Modifier.fillMaxWidth().padding(horizontal = 20.dp)) {
            Text("核对配置备份", style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.SemiBold)
            Muted(if (time == null) kind else "$kind · 导出于 $time", Modifier.padding(top = 5.dp, bottom = 12.dp))
            LazyColumn(Modifier.fillMaxWidth().weight(1f, fill = false), verticalArrangement = Arrangement.spacedBy(10.dp),
                contentPadding = PaddingValues(bottom = 14.dp)) {
                item {
                    if (plan.replacesAll) {
                        Text(if (removals.isEmpty()) "将整套替换本机配置，订阅和节点不会合并。"
                            else "将替换本机配置，移除备份中没有的 $removals。", style = MaterialTheme.typography.bodyMedium,
                            color = colors.error, fontWeight = FontWeight.Medium)
                    } else {
                        Muted(if (plan.includesSecrets) "代理设置和自定义规则按备份恢复。订阅按地址合并，手动节点按 ID 合并。"
                            else "仅恢复设置和自定义规则，保留本机订阅和节点。")
                    }
                }
                if (before.rules > 0 && after.rules == 0) item {
                    Text("将清空当前 ${before.rules} 条自定义规则。", color = colors.error, style = MaterialTheme.typography.bodyMedium)
                }
                if (plan.appsChanged) item {
                    ToggleSetting("保留本机分应用设置", keepApps, when {
                        keepApps -> "继续使用本机的应用范围和列表。"
                        after.appMode == PerAppMode.OFF -> "将关闭分应用设置，所有支持的应用都会使用 VPN。"
                        else -> "将恢复备份中的分应用设置，导入后请核对应用列表。"
                    }) { keepApps = it }
                }
                if (plan.delayChanged && after.insecure) item {
                    Text("测速将使用明文 HTTP，请确认备份来源可信。", color = colors.error, style = MaterialTheme.typography.bodyMedium)
                }
                item {
                    Column(Modifier.fillMaxWidth()) {
                        if (!stackBackupValues()) Row(Modifier.fillMaxWidth().padding(vertical = 6.dp)) {
                            Muted("配置项", Modifier.weight(1.15f))
                            Text("当前", Modifier.weight(1f), style = MaterialTheme.typography.bodySmall,
                                textAlign = TextAlign.End, color = colors.onSurfaceVariant)
                            Text("导入后", Modifier.weight(1f), style = MaterialTheme.typography.bodySmall,
                                textAlign = TextAlign.End, color = colors.onSurfaceVariant)
                        }
                        BackupRow("代理内核", before.engine.title, after.engine.title)
                        BackupRow("分流模式", before.mode.title, after.mode.title)
                        if (before.fallback != after.fallback) BackupRow("兜底策略", before.fallback.title, after.fallback.title)
                        BackupRow("自定义规则", before.rules.toString(), after.rules.toString(), plan.rulesChanged)
                        BackupRow("手动节点", before.manual.toString(), after.manual.toString(), plan.manualChanged)
                        BackupRow("订阅", before.feeds.toString(), after.feeds.toString(), plan.feedsChanged)
                        if (plan.appsChanged || after.appMode != PerAppMode.OFF) {
                            BackupRow("分应用", before.appScope(), if (keepApps) before.appScope() else after.appScope(), plan.appsChanged && !keepApps)
                        }
                        if (plan.delayChanged) BackupRow("测速地址", before.delayLabel(), after.delayLabel(), true)
                        if (before.autoFailover != after.autoFailover) BackupRow("自动故障转移", before.autoFailover.onOff(), after.autoFailover.onOff())
                        if (before.interruptOnSwitch != after.interruptOnSwitch) {
                            BackupRow("切换时断开旧连接", before.interruptOnSwitch.onOff(), after.interruptOnSwitch.onOff())
                        }
                        if (plan.bypassChanged) BackupRow("绕过名单", before.bypass.toString(), after.bypass.toString(), true)
                        if (before.httpPort != after.httpPort || before.socksPort != after.socksPort) {
                            BackupRow("HTTP 端口", before.httpPort.toString(), after.httpPort.toString())
                            BackupRow("SOCKS 端口", before.socksPort.toString(), after.socksPort.toString())
                        }
                    }
                }
                if (!plan.replacesAll && plan.includesSecrets) {
                    if (plan.feedsUpdated > 0 || after.feeds > before.feeds) item {
                        Muted("订阅新增 ${after.feeds - before.feeds} 个，合并已有 ${plan.feedsUpdated} 个。")
                    }
                    if (plan.manualUpdated > 0 || after.manual > before.manual) item {
                        Muted("手动节点新增 ${after.manual - before.manual} 个，合并已有 ${plan.manualUpdated} 个。")
                    }
                }
                if (plan.engineAdjusted) item { Muted("当前版本仅支持 HTTPS，已按此内核预览。") }
                if (plan.skippedOffline > 0) item { Muted("跳过本机没有的 ${plan.skippedOffline} 个离线订阅。") }
                if (plan.hasDesktopDNS) item { Muted("桌面端的订阅 DNS 设置不会导入。") }
                if (running) item { Muted("导入后将重新加载正在运行的 VPN。") }
            }
            HorizontalDivider(color = colors.outlineVariant)
            if (stale) Text("本机配置已变化，请重新选择备份。", Modifier.padding(top = 8.dp),
                color = colors.error, style = MaterialTheme.typography.bodyMedium)
            Row(Modifier.fillMaxWidth().padding(vertical = 10.dp), horizontalArrangement = Arrangement.spacedBy(10.dp, Alignment.End)) {
                TextButton(dismiss) { Text("取消") }
                Button(onClick = { if (stale) pickAgain() else confirm(keepApps) }) {
                    Text(when { stale -> "重新选择"; plan.replacesAll -> "替换配置"; else -> "确认导入" })
                }
            }
        }
    }
}

private fun Boolean.onOff() = if (this) "开启" else "关闭"

private fun BackupPlan.Snapshot.delayLabel() = when (delayPreset) {
    DelayPreset.GSTATIC -> "gstatic"
    DelayPreset.CLOUDFLARE -> "Cloudflare"
    DelayPreset.CUSTOM -> if (insecure) "自定义 HTTP" else "自定义 HTTPS"
    null -> "无效地址"
}

private fun BackupPlan.Snapshot.appScope() = when (appMode) {
    PerAppMode.OFF -> "关闭"
    PerAppMode.EXCLUDE -> "绕过 $apps 个"
    PerAppMode.INCLUDE -> "仅 $apps 个"
}

@Composable
private fun stackBackupValues(): Boolean {
    val density = LocalDensity.current
    val width = LocalWindowInfo.current.containerSize.width / density.density
    return width < 277 * density.fontScale || density.fontScale >= 1.6f
}

@Composable
private fun BackupRow(title: String, before: String, after: String, updated: Boolean = false) {
    val colors = MaterialTheme.colorScheme
    val changed = updated || before != after
    val destination = if (updated && before == after) "$after\n内容将更新" else after
    HorizontalDivider(color = colors.outlineVariant)
    val modifier = Modifier.fillMaxWidth().padding(vertical = 9.dp).clearAndSetSemantics {
        contentDescription = "$title，当前 $before，导入后 $destination"
    }
    val accent = if (changed) colors.primary else colors.onSurface
    val weight = if (changed) FontWeight.SemiBold else FontWeight.Normal
    if (stackBackupValues()) {
        Column(modifier, verticalArrangement = Arrangement.spacedBy(3.dp)) {
            Muted(title)
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                Text(before, Modifier.weight(1f), style = MaterialTheme.typography.bodyMedium, color = colors.onSurfaceVariant)
                Muted("→", Modifier.padding(horizontal = 12.dp))
                Text(destination, Modifier.weight(1f), textAlign = TextAlign.End, style = MaterialTheme.typography.bodyMedium,
                    fontWeight = weight, color = accent)
            }
        }
    } else {
        Row(modifier, verticalAlignment = Alignment.CenterVertically) {
            Text(title, Modifier.weight(1.15f), style = MaterialTheme.typography.bodyMedium, fontWeight = FontWeight.Medium)
            Text(before, Modifier.weight(1f), textAlign = TextAlign.End, style = MaterialTheme.typography.bodyMedium,
                color = colors.onSurfaceVariant)
            Text(destination, Modifier.weight(1f), textAlign = TextAlign.End, style = MaterialTheme.typography.bodyMedium,
                fontWeight = weight, color = accent)
        }
    }
}
