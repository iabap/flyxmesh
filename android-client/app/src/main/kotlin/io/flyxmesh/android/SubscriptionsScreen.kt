package io.flyxmesh.android

import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import io.flyxmesh.android.core.*
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

@Composable
internal fun SubscriptionsScreen(config: AppConfig, status: TunnelSnapshot, model: FlyxViewModel, nodes: () -> Unit, modifier: Modifier) {
    var link by rememberSaveable { mutableStateOf("") }
    var format by rememberSaveable { mutableStateOf<SubscriptionFormat?>(null) }
    var offline by rememberSaveable { mutableStateOf(false) }
    var exporting by rememberSaveable { mutableStateOf(false) }
    var secrets by rememberSaveable { mutableStateOf(false) }
    var editDelay by rememberSaveable { mutableStateOf(false) }
    var delete by remember { mutableStateOf<SubscriptionFeed?>(null) }
    var editingFilter by remember { mutableStateOf<SubscriptionFeed?>(null) }
    var nodeChanges by remember { mutableStateOf<SubscriptionNodeChanges?>(null) }
    val busy by model.syncBusy.collectAsState()
    val context = LocalContext.current
    val paste = rememberPaste()
    val importBackup = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { result -> result?.let(model::importBackup) }
    val exportBackup = rememberLauncherForActivityResult(ActivityResultContracts.CreateDocument("application/json")) { result ->
        result?.let { model.exportBackup(it, secrets) }
    }
    nodeChanges?.let { changes ->
        AlertDialog(
            onDismissRequest = { nodeChanges = null },
            title = { Text("节点变化") },
            text = {
                LazyColumn(Modifier.heightIn(max = 360.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                    if (changes.added.isNotEmpty()) item { Text("新增", fontWeight = FontWeight.SemiBold) }
                    items(changes.added) { Muted(it) }
                    if (changes.removed.isNotEmpty()) item { Text("移除", fontWeight = FontWeight.SemiBold) }
                    items(changes.removed) { Muted(it) }
                }
            },
            confirmButton = { TextButton({ nodeChanges = null }) { Text("关闭") } }
        )
    }
    Page(modifier) {
        item { PageTitle("订阅") }
        item {
            Panel {
                PanelHeader("快速订阅")
                Field(link, { link = it }, "订阅 URL", keyboard = KeyboardType.Uri)
                Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
                    TextButton({ paste()?.let { link = it.trim() } }, contentPadding = PaddingValues(horizontal = 6.dp)) { Text("粘贴") }
                    Picker(format?.label ?: "自动识别", listOf(null) + SubscriptionFormat.entries, { format = it }) { it?.label ?: "自动识别" }
                    Spacer(Modifier.weight(1f))
                    Button({ model.pull(link, format) { link = "" } }, enabled = link.isNotBlank() && link.trim() !in busy,
                        contentPadding = PaddingValues(horizontal = 12.dp)) { Text(if (link.trim() in busy) "拉取中" else "拉取") }
                }
                TextButton({ offline = true }) { Text("离线导入") }
            }
        }
        item {
            Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween, verticalAlignment = Alignment.CenterVertically) {
                Text("订阅来源", style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.SemiBold)
                Muted("同一时间仅启用一个")
            }
        }
        if (config.feeds.isNotEmpty() || config.profiles.any { it.feed.isEmpty() }) {
            item {
                val manualActive = config.activeFeedID == null
                Panel {
                    PanelHeader("手动节点") {
                        if (manualActive) Badge("使用中", MaterialTheme.colorScheme.secondary)
                        else TextButton({ model.update { it.activateFeed(null) } }) { Text("启用") }
                    }
                }
            }
        }
        if (config.feeds.isEmpty()) item { Panel { Muted("暂无订阅") } }
        items(config.feeds, key = { it.id }) { feed ->
            val active = config.activeFeedID == feed.id
            Panel {
                PanelHeader(feed.name) {
                    if (active) Badge("使用中", MaterialTheme.colorScheme.secondary)
                    else TextButton({ model.update { it.activateFeed(feed.id) } }) { Text("启用") }
                }
                Muted("${displayFormat(feed.kind)} · ${config.profiles.filter { it.feed == feed.id }.distinctBy { it.name }.size} 个节点")
                SettingRow("节点过滤", "已过滤 ${config.filteredNodeCount(feed)} 个节点", { editingFilter = feed })
                feed.url?.let {
                    val redacted = runCatching { subscriptionURI(it).host }.getOrDefault("")
                    Muted(redacted, maxLines = 1)
                }
                feed.meta?.let { Quota(it) }
                feed.syncedAt?.let {
                    val date = Date(((it + 978307200) * 1000).toLong())
                    val formatted = SimpleDateFormat("yyyy年M月d日 HH:mm", Locale.SIMPLIFIED_CHINESE).format(date)
                    Muted("上次同步 · $formatted")
                }
                feed.syncError?.let { Text(it, color = MaterialTheme.colorScheme.error, style = MaterialTheme.typography.labelSmall) }
                feed.syncSummary?.let { Muted("上次保存 · $it") }
                if (active || feed.syncSummary != null) {
                    val state = when {
                        !active -> "订阅未启用"
                        status.state == TunnelState.STARTING -> "等待内核启动"
                        status.state == TunnelState.STOPPED ->
                            if (status.lastError == null) "启动代理后应用" else "内核运行异常"
                        !status.matchesRunningConfig(config) || feed.syncedAt == null ||
                            status.activeFeedSyncedAt != feed.syncedAt -> "等待内核确认"
                        status.mode == RoutingMode.DIRECT -> "当前为直连模式"
                        !config.activeFeedHasEngineFormat() -> "当前内核没有此订阅配置"
                        else -> "已应用到运行中的内核"
                    }
                    Muted("运行状态 · $state")
                }
                feed.syncNodeChanges?.let { changes ->
                    TextButton({ nodeChanges = changes }) { Text("查看节点变化（+${changes.added.size} / -${changes.removed.size}）") }
                }
                if (feed.url != null) {
                    SettingRow("自动同步") {
                        Switch(feed.autoSync, { value ->
                            model.update(reload = false) { config -> config.copy(feeds = config.feeds.map {
                                if (it.id == feed.id) it.copy(autoSync = value) else it
                            }) }
                        })
                    }
                }
                Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                    feed.url?.let { url ->
                        TextButton({ model.pull(url, null, feed) }, enabled = feed.id !in busy,
                            contentPadding = PaddingValues(horizontal = 6.dp)) { Text(if (feed.id in busy) "同步中" else "同步") }
                    }
                    if (active) {
                        TextButton({ nodes() }, contentPadding = PaddingValues(horizontal = 6.dp)) { Text("查看节点") }
                    }
                    TextButton({ delete = feed }, contentPadding = PaddingValues(horizontal = 6.dp)) {
                        Text("删除", color = MaterialTheme.colorScheme.error)
                    }
                }
            }
        }
        item {
            Panel {
                PanelHeader("备份")
                Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                    OutlinedButton({ exporting = true }) { Text("导出备份") }
                    OutlinedButton({ importBackup.launch(arrayOf("application/json", "text/*", "application/octet-stream")) }) { Text("导入备份") }
                }
            }
        }
        item {
            Panel {
                SettingRow("延迟测试地址", config.testURL, { editDelay = true })
            }
        }
    }
    editingFilter?.let { feed ->
        NodeExclusionEditor(feed, { editingFilter = null }) { keywords ->
            model.saveNodeExclusions(feed.id, keywords)
            editingFilter = null
        }
    }
    if (offline) OfflineImport(model) { offline = false }
    if (exporting) AlertDialog(
        onDismissRequest = { exporting = false }, title = { Text("导出备份") },
        text = { SettingRow("包含节点和订阅凭据", "开启后，请妥善保存含有密码和订阅链接的备份。") { Switch(secrets, { secrets = it }) } },
        confirmButton = { Button({ exporting = false; exportBackup.launch("FlyxMesh-backup.json") }) { Text("选择保存位置") } },
        dismissButton = { TextButton({ exporting = false }) { Text("取消") } }
    )
    if (editDelay) DelayURLDialog(config.delayTestURL, { editDelay = false }) {
        model.update { config -> config.copy(delayTestURL = it) }
        editDelay = false
    }
    delete?.let { feed ->
        AlertDialog(onDismissRequest = { delete = null }, title = { Text("删除订阅？") }, text = { Text(feed.name) },
            confirmButton = { TextButton({
                runCatching { FlyxState.removeFeed(feed.id); FlyxVpnService.reload(context) }.onFailure { model.notify("删除订阅失败") }
                delete = null
            }) { Text("删除") } }, dismissButton = { TextButton({ delete = null }) { Text("取消") } })
    }
}

@Composable
internal fun NodeExclusionEditor(feed: SubscriptionFeed, dismiss: () -> Unit, save: (List<String>) -> Unit) {
    var text by rememberSaveable(feed.id) { mutableStateOf(feed.excludeKeywords.joinToString("\n")) }
    var error by rememberSaveable(feed.id) { mutableStateOf<String?>(null) }
    val preset = listOf("流量", "到期", "官网", "重置")
    val hasPreset = preset.all { it in text.lineSequence().map(String::trim).toList() }
    AlertDialog(
        onDismissRequest = dismiss,
        title = { Text("节点过滤") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Muted(feed.name)
                Field(text, { text = it; error = null }, "关键词或 /正则/", lines = 3)
                Muted("每行一项，匹配节点名称，忽略大小写。")
                FilterChip(hasPreset, {
                    val current = text.lines().map(String::trim).filter(String::isNotEmpty)
                    text = (if (hasPreset) current - preset.toSet() else (current + preset).distinct()).joinToString("\n")
                    error = null
                }, { Text("流量/到期/官网/重置") })
                error?.let { Text(it, color = MaterialTheme.colorScheme.error) }
            }
        },
        confirmButton = {
            Button({
                runCatching { NodeExclusions.normalize(text.lines()) }
                    .onSuccess(save).onFailure { error = it.localizedMessage }
            }) { Text("保存") }
        },
        dismissButton = { TextButton(dismiss) { Text("取消") } }
    )
}

private fun displayFormat(kind: String) = if (kind == "flyx") "FLYX" else SubscriptionFormat.entries.find { it.key == kind }?.label ?: "订阅"

@Composable
private fun OfflineImport(model: FlyxViewModel, dismiss: () -> Unit) {
    var text by rememberSaveable { mutableStateOf("") }
    var format by rememberSaveable { mutableStateOf<SubscriptionFormat?>(null) }
    val picker = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { result ->
        result?.let { model.importOffline(null, it, format, dismiss) }
    }
    val paste = rememberPaste()
    AlertDialog(onDismissRequest = dismiss, title = { Text("离线导入") }, text = {
        Column(verticalArrangement = Arrangement.spacedBy(7.dp)) {
            Picker(format?.label ?: "自动识别", listOf(null) + SubscriptionFormat.entries, { format = it }) { it?.label ?: "自动识别" }
            Field(text, { text = it }, "粘贴订阅内容", lines = 5)
            Row {
                TextButton({ paste()?.let { text = it } }) { Text("粘贴") }
                TextButton({ picker.launch(arrayOf("*/*")) }) { Text("选择文件") }
            }
        }
    }, confirmButton = { Button({ model.importOffline(text, null, format, dismiss) }, enabled = text.isNotBlank()) { Text("导入") } },
        dismissButton = { TextButton(dismiss) { Text("取消") } })
}

@Composable
private fun DelayURLDialog(initial: String, dismiss: () -> Unit, save: (String) -> Unit) {
    var value by rememberSaveable { mutableStateOf(initial) }
    var error by rememberSaveable { mutableStateOf<String?>(null) }
    AlertDialog(onDismissRequest = dismiss, title = { Text("延迟测试地址") }, text = {
        Column(verticalArrangement = Arrangement.spacedBy(7.dp)) {
            SettingRow("Google gstatic", AppConfig.DEFAULT_DELAY_URL, { value = "" })
            SettingRow("Cloudflare", "https://cp.cloudflare.com/generate_204", { value = "https://cp.cloudflare.com/generate_204" })
            Field(value, { value = it }, "自定义 URL", keyboard = KeyboardType.Uri)
            error?.let { Text(it, color = MaterialTheme.colorScheme.error, maxLines = 3, overflow = TextOverflow.Ellipsis) }
        }
    }, confirmButton = { Button({ runCatching { BackupService.normalizeDelayURL(value) }.onSuccess(save).onFailure { error = it.localizedMessage } }) {
        Text("保存")
    } }, dismissButton = { TextButton(dismiss) { Text("取消") } })
}
