package io.flyxmesh.android

import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.KeyboardArrowDown
import androidx.compose.material.icons.filled.KeyboardArrowUp
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.journeyapps.barcodescanner.ScanContract
import com.journeyapps.barcodescanner.ScanOptions
import io.flyxmesh.android.core.*
import io.flyxmesh.android.core.SubscriptionDirectory.Filter
import io.flyxmesh.android.core.SubscriptionDirectory.Order
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch

@OptIn(ExperimentalLayoutApi::class)
@Composable
internal fun SubscriptionsScreen(config: AppConfig, status: TunnelSnapshot, model: FlyxViewModel, nodes: () -> Unit,
                                 modifier: Modifier, showAdded: (String) -> Unit, requestBackup: Boolean = false,
                                 onBackupShown: () -> Unit = {}) {
    var adding by rememberSaveable { mutableStateOf(false) }
    var expandedID by rememberSaveable { mutableStateOf<String?>(null) }
    var search by rememberSaveable { mutableStateOf("") }
    var filter by rememberSaveable { mutableStateOf(Filter.ALL) }
    var order by rememberSaveable { mutableStateOf(Order.STANDARD) }
    val link by model.subscriptionDraft.collectAsState()
    var revealLink by remember { mutableStateOf(false) }
    val focus = LocalFocusManager.current
    val window = LocalWindowInfo.current
    LaunchedEffect(window.isWindowFocused, adding) {
        if (!window.isWindowFocused || !adding) revealLink = false
    }
    var format by rememberSaveable { mutableStateOf<SubscriptionFormat?>(null) }
    var offline by rememberSaveable { mutableStateOf(false) }
    var exporting by rememberSaveable { mutableStateOf(false) }
    var secrets by remember(exporting) { mutableStateOf(false) }
    val scope = rememberCoroutineScope()
    var editDelay by rememberSaveable { mutableStateOf(false) }
    var delete by remember { mutableStateOf<SubscriptionFeed?>(null) }
    var editingFilter by remember { mutableStateOf<SubscriptionFeed?>(null) }
    var nodeChanges by rememberSaveable { mutableStateOf<String?>(null) }
    val busy by model.syncBusy.collectAsState()
    val formKey by model.subscriptionFormKey.collectAsState()
    val paste = rememberPaste()
    val qrScan = rememberLauncherForActivityResult(ScanContract()) { result ->
        result.contents?.trim()?.let { address ->
            if (runCatching { subscriptionURI(address) }.isSuccess) {
                revealLink = false
                model.subscriptionDraft.value = address
                adding = true
            } else model.notify("二维码中没有可用的订阅链接")
        }
    }
    val counts = remember(config.profiles) {
        config.profiles.groupBy { it.feed }.mapValues { (_, nodes) -> nodes.distinctBy { it.name }.size }
    }
    val ids = remember(config.feeds) { config.feeds.map { it.id } }
    var knownIDs by rememberSaveable { mutableStateOf(ids) }
    LaunchedEffect(ids) {
        val known = knownIDs.toSet()
        if (ids.isEmpty() || ids.any { it !in known }) {
            search = ""
            filter = Filter.ALL
            order = Order.STANDARD
        }
        knownIDs = ids
        if (expandedID !in ids) expandedID = null
    }
    val now by produceState(System.currentTimeMillis(), config.feeds) {
        if (config.feeds.any { it.meta?.expiryMillis != null }) {
            while (true) { value = System.currentTimeMillis(); delay(60_000) }
        }
    }
    val directory = remember(config.feeds, config.activeFeedID, search, filter, order, now) {
        SubscriptionDirectory(config.feeds, config.activeFeedID, search, filter, order, now)
    }
    val backupPlan by model.backupPreview.collectAsState()
    val backupBusy by model.backupBusy.collectAsState()
    val importBackup = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { result -> result?.let(model::previewBackup) }
    val pickBackup = { importBackup.launch(arrayOf("application/json", "text/*", "application/octet-stream")) }
    backupPlan?.let { plan ->
        BackupReviewSheet(plan, config, status.state != TunnelState.STOPPED,
            dismiss = { model.backupPreview.compareAndSet(plan, null) },
            pickAgain = { if (model.backupPreview.compareAndSet(plan, null)) pickBackup() },
            confirm = { model.importBackup(plan, keepAppScope = it) })
    }
    val exportBackup = rememberLauncherForActivityResult(ActivityResultContracts.CreateDocument("application/json"), model::finishBackupExport)
    nodeChanges?.let { id ->
        val feed = config.feeds.firstOrNull { it.id == id }
        if (feed != null) {
            NodeChangesSheet(feed, config, close = { nodeChanges = null }, showAdded = {
                nodeChanges = null
                showAdded(id)
            })
        } else LaunchedEffect(id) { nodeChanges = null }
    }
    val listState = rememberLazyListState()
    LaunchedEffect(requestBackup) {
        if (!requestBackup) return@LaunchedEffect
        // Backup and the delay-test address are the two fixed trailing items.
        val count = snapshotFlow { listState.layoutInfo.totalItemsCount }.first { it >= 2 }
        listState.scrollToItem(count - 2)
        onBackupShown()
    }
    Page(modifier, listState) {
        item {
            PageTitle("订阅") {
                TextButton({ offline = true }) { Text("离线导入") }
                if (config.feeds.isNotEmpty()) {
                    FilledTonalIconButton({ adding = !adding }) {
                        Icon(if (adding) Icons.Default.KeyboardArrowUp else Icons.Default.Add,
                            if (adding) "收起添加表单" else "添加订阅")
                    }
                }
            }
        }
        if (adding || config.feeds.isEmpty()) item(key = "quick-subscribe") {
            val preview = remember(link, format, config.feeds) { SubscriptionPreview.from(link, format, config.feeds) }
            val existing = preview?.existingID?.let { id -> config.feeds.find { it.id == id } }
            val requestKey = formKey ?: existing?.id
            val step = requestKey?.let { busy[it] }
            var editing by remember { mutableStateOf(false) }
            fun submit() {
                if (step != null || preview == null) return
                focus.clearFocus()
                revealLink = false
                val draft = link
                val selected = format
                model.pull(draft, selected, existing, fromForm = true) {
                    if (selected == format && model.subscriptionDraft.compareAndSet(draft, "")) {
                        format = null
                        adding = false
                        search = ""
                        filter = Filter.ALL
                        order = Order.STANDARD
                    }
                }
            }
            Panel {
                PanelHeader("快速订阅")
                PrivateAddressField("订阅地址", link, revealLink, { revealLink = it },
                    { model.subscriptionDraft.value = it }, { editing = it }, ::submit)
                if (preview != null) {
                    Muted((if (preview.secure) "HTTPS" else "HTTP") + " · " + preview.host)
                    if (!preview.secure) {
                        Text("HTTP 明文传输，请确认网络和订阅来源可信。",
                            color = MaterialTheme.colorScheme.tertiary, style = MaterialTheme.typography.bodySmall)
                    }
                    if (existing != null) Muted("已添加此链接，将更新已有订阅。")
                    else if (!config.hasNoSources || status.state != TunnelState.STOPPED) {
                        Muted("拉取后保留当前来源，可在订阅列表中启用。")
                    }
                } else if (link.isNotEmpty() && (!editing || "://" in link)) {
                    Text("请填写不含用户名和密码的完整 HTTP(S) 链接。",
                        color = MaterialTheme.colorScheme.error, style = MaterialTheme.typography.bodySmall)
                }
                FlowRow(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    TextButton({
                        paste()?.trim()?.takeIf { it.isNotEmpty() }?.let {
                            revealLink = false
                            model.subscriptionDraft.value = it
                        }
                    }) { Text("粘贴") }
                    TextButton({
                        qrScan.launch(ScanOptions().setDesiredBarcodeFormats(ScanOptions.QR_CODE)
                            .setPrompt("扫描订阅二维码").setBeepEnabled(false))
                    }) { Text("扫码") }
                    Picker(format?.label ?: "自动识别", listOf(null) + SubscriptionFormat.entries, { format = it }) {
                        it?.label ?: "自动识别"
                    }
                }
                Button({
                    if (step != null) model.cancelDownload(requestKey) else submit()
                }, Modifier.fillMaxWidth(), enabled = step != SyncStep.SAVING && (preview != null || step != null)) {
                    if (step != null) {
                        CircularProgressIndicator(Modifier.size(16.dp), color = LocalContentColor.current, strokeWidth = 2.dp)
                        Spacer(Modifier.width(8.dp))
                    }
                    Text(when (step) {
                        SyncStep.QUEUED -> "取消排队"
                        SyncStep.DOWNLOADING -> "取消下载"
                        SyncStep.SAVING -> "保存中"
                        null -> if (existing != null) "更新订阅" else "拉取订阅"
                    })
                }
            }
        }
        if (config.feeds.isNotEmpty() || counts.containsKey("")) {
            item {
                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    val refine = config.feeds.size > 1 || filter != Filter.ALL
                    PanelHeader("订阅来源") {
                        if (refine) Picker(order.label, Order.entries, { order = it }) { it.label }
                        else Muted("同时仅启用一个来源")
                    }
                    if (config.feeds.size >= 4 || search.isNotEmpty()) {
                        SearchField(search, { search = it }, "搜索名称、域名或格式", compact = "搜索订阅")
                    }
                    if (refine) {
                        val options = Filter.entries.filter { it == Filter.ALL || it == filter || it in directory.counts }
                        CountFilters(options, filter, { "${it.label} ${directory.counts[it] ?: 0}" }) {
                            filter = if (filter == it) Filter.ALL else it
                        }
                        when (filter) {
                            Filter.ATTENTION -> Muted("同步异常、7 天内到期（含已到期）或剩余流量不超过 10%")
                            Filter.EXPIRING -> Muted("已到期或将在 7 天内到期")
                            Filter.LOW -> Muted("剩余流量不超过总配额的 10%")
                            else -> Unit
                        }
                    }
                }
            }
            if (directory.showsManual) item(key = "manual") {
                val manualActive = config.activeFeedID == null
                Panel {
                    AdaptiveRow(leading = { space ->
                        Column(space) {
                            Text("手动节点", style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold)
                            Muted("${counts[""] ?: 0} 个节点")
                        }
                    }, action = { space ->
                        Row(space, verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(6.dp, Alignment.End)) {
                            if (manualActive) {
                                Badge("使用中", MaterialTheme.colorScheme.secondary)
                                TextButton(nodes) { Text("查看节点") }
                            } else TextButton({ model.chooseFeed(null) }, enabled = status.state != TunnelState.STARTING) { Text("启用") }
                        }
                    })
                }
            }
        }
        if (directory.sources.isEmpty() && !directory.showsManual) item {
            Panel {
                Muted("没有匹配的订阅")
                OutlinedButton({ search = ""; filter = Filter.ALL }) { Text("清除筛选") }
            }
        }
        items(directory.sources, key = { "feed:${it.id}" }) { feed ->
            val active = config.activeFeedID == feed.id
            val expanded = expandedID == feed.id
            val syncing = feed.id in busy
            Panel {
                AdaptiveRow(leading = { space ->
                    Column(space.heightIn(min = 48.dp)
                        .clickable(role = Role.Button, onClickLabel = if (expanded) "收起订阅详情" else "展开订阅详情") {
                            expandedID = if (expanded) null else feed.id
                        }.semantics { stateDescription = if (expanded) "已展开" else "已折叠" },
                        verticalArrangement = Arrangement.Center) {
                        Row(verticalAlignment = Alignment.CenterVertically) {
                            Text(feed.name, Modifier.weight(1f, fill = false), style = MaterialTheme.typography.titleMedium,
                                fontWeight = FontWeight.SemiBold, maxLines = if (expanded) Int.MAX_VALUE else 2,
                                overflow = TextOverflow.Ellipsis)
                            Icon(if (expanded) Icons.Default.KeyboardArrowUp else Icons.Default.KeyboardArrowDown, null, Modifier.size(18.dp))
                        }
                        Muted("${displayFormat(feed.kind)} · ${counts[feed.id] ?: 0} 个节点")
                    }
                }, action = { space ->
                    Row(space, verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(6.dp, Alignment.End)) {
                        SubscriptionSyncButton(model, feed, busy[feed.id], compact = true)
                        if (active) Badge("使用中", MaterialTheme.colorScheme.secondary)
                        else TextButton({ model.chooseFeed(feed.id) }, enabled = status.state != TunnelState.STARTING) { Text("启用") }
                    }
                })
                feed.meta?.let { Quota(it, compact = !expanded) }
                SubscriptionSyncNotice(feed, expanded)
                val lastUpdate = remember(feed.syncedAt, feed.url) {
                    feed.syncedAt?.let {
                        "${if (feed.url == null) "导入于" else "上次成功"} ${subscriptionDate(it)}"
                    } ?: if (feed.url != null) "尚未成功同步" else "离线配置"
                }
                Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                    Muted(lastUpdate, Modifier.weight(1f))
                    if (active) TextButton(nodes) { Text("查看节点") }
                }
                if (expanded) {
                    HorizontalDivider(color = MaterialTheme.colorScheme.outlineVariant)
                    feed.url?.let { url ->
                        val redacted = remember(url) { runCatching { subscriptionURI(url).host }.getOrNull() }
                        if (redacted != null) Muted(redacted, maxLines = 1)
                    }
                    feed.syncDetail?.let { Muted("上次保存 · $it") }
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
                    feed.syncNodeChanges?.takeIf { it.added.isNotEmpty() || it.removed.isNotEmpty() }?.let { changes ->
                        SettingRow("节点变化", onClick = { focus.clearFocus(); nodeChanges = feed.id }) {
                            Badge("+${changes.added.size}", MaterialTheme.colorScheme.secondary)
                            Spacer(Modifier.width(6.dp))
                            Badge("−${changes.removed.size}", MaterialTheme.colorScheme.error)
                            Spacer(Modifier.width(6.dp))
                        }
                    }
                    val count = remember(config, feed) { config.filteredNodeCount(feed) }
                    SettingRow("节点过滤", "已过滤 $count 个节点", { editingFilter = feed })
                    if (feed.url != null) {
                        ToggleSetting("自动同步", feed.autoSync) { value ->
                            model.update(reload = false) { current -> current.copy(feeds = current.feeds.map {
                                if (it.id == feed.id) it.copy(autoSync = value) else it
                            }) }
                        }
                    }
                    TextButton({ delete = feed }, enabled = !syncing) { Text("删除订阅", color = MaterialTheme.colorScheme.error) }
                }
            }
        }
        item {
            Panel {
                PanelHeader("备份")
                Muted("导入前可核对设置、规则和订阅的变化。脱敏备份仍包含自定义规则和绕过名单，分享前请检查内容。")
                FlowRow(horizontalArrangement = Arrangement.spacedBy(10.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    OutlinedButton({ exporting = true }, enabled = !backupBusy) { Text("导出备份") }
                    OutlinedButton(pickBackup, enabled = !backupBusy) { Text("导入备份") }
                }
                if (backupBusy) Muted("正在处理备份…")
            }
        }
        item {
            Panel {
                SettingRow("延迟测试地址", config.delayTarget?.label ?: "地址无效，请重新设置", { editDelay = true })
            }
        }
    }
    editingFilter?.let { feed ->
        NodeExclusionEditor(config, feed, { editingFilter = null }) { original, keywords ->
            model.saveNodeExclusions(feed.id, original, keywords)
        }
    }
    if (offline) LocalImportDialog(model, config, offline = true) { model.offlineDraft.value = ""; offline = false }
    if (exporting) AlertDialog(
        onDismissRequest = { exporting = false }, title = { Text("导出备份") },
        text = {
            val focused = LocalWindowInfo.current.isWindowFocused
            LaunchedEffect(focused) { if (!focused) secrets = false }
            Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(7.dp)) {
                ToggleSetting("仅本次包含凭据", secrets, "完整备份会明文保存密码、订阅链接、测速地址和分应用列表。") { secrets = it }
                if (!secrets && '?' in config.delayTestURL) Muted("脱敏备份将省略带参数的测速地址。")
            }
        },
        confirmButton = {
            Button({
                val full = secrets
                exporting = false
                scope.launch {
                    if (model.prepareBackupExport(config, full)) {
                        try {
                            exportBackup.launch(if (full) "FlyxMesh-full-backup.json" else "FlyxMesh-backup.json")
                        } catch (_: RuntimeException) {
                            model.finishBackupExport(null)
                            model.notify("无法打开文件选择器，请稍后重试。")
                        }
                    }
                }
            }, enabled = !backupBusy) { Text(if (secrets) "导出完整备份" else "导出脱敏备份") }
        },
        dismissButton = { TextButton({ exporting = false }) { Text("取消") } }
    )
    if (editDelay) DelaySettings(config.delayTestURL, model) { editDelay = false }
    delete?.let { feed ->
        val stale = feed !in config.feeds
        val count = counts[feed.id] ?: 0
        AlertDialog(onDismissRequest = { delete = null }, title = { Text("删除订阅？") }, text = {
            Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text(feed.name, fontWeight = FontWeight.SemiBold)
                if (stale) Text("订阅已变化，请核对后再删除。", color = MaterialTheme.colorScheme.error)
                else {
                    Muted(if (count > 0) "将同时删除 $count 个节点和本地缓存。" else "将同时删除此订阅的节点和本地缓存。")
                    if (config.activeFeedID == feed.id) Muted("这是当前来源，删除后将切换到手动节点。")
                }
            }
        }, confirmButton = { TextButton({
            model.removeSubscription(feed)
            delete = null
        }, enabled = !stale && feed.id !in busy, colors = ButtonDefaults.textButtonColors(contentColor = MaterialTheme.colorScheme.error)) {
            Text("删除订阅")
        } }, dismissButton = { TextButton({ delete = null }) { Text("取消") } })
    }
}

private fun displayFormat(kind: String) = if (kind == "flyx") "FLYX" else SubscriptionFormat.entries.find { it.key == kind }?.label ?: "订阅"
