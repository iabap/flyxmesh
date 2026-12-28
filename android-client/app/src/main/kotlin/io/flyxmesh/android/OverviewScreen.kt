package io.flyxmesh.android

import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Check
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.KeyboardArrowDown
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import io.flyxmesh.android.core.*
import com.journeyapps.barcodescanner.ScanContract
import com.journeyapps.barcodescanner.ScanOptions
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

@Composable
internal fun OverviewScreen(config: AppConfig, status: TunnelSnapshot, model: FlyxViewModel, toggle: () -> Unit,
                            nodes: () -> Unit, subscriptions: () -> Unit, diagnostics: () -> Unit, logs: () -> Unit, modifier: Modifier) {
    val versions by model.versions.collectAsState()
    val delays by model.delays.collectAsState()
    val testing by model.testing.collectAsState()
    val updateState by model.updateState.collectAsState()
    val syncing by model.syncBusy.collectAsState()
    val firstRun = config.profiles.isEmpty() && config.feeds.isEmpty()
    val needsSetup = config.needsInitialSetup && status.state == TunnelState.STOPPED
    val noRoute = status.state == TunnelState.STOPPED && !config.canStartRuntime && !needsSetup
    val changeMode: (RoutingMode) -> Unit = model::chooseMode
    val context = LocalContext.current
    val color = MaterialTheme.colorScheme
    val connected = status.state == TunnelState.RUNNING
    var editPorts by rememberSaveable { mutableStateOf(false) }
    if (editPorts) LocalProxySettings(config, model) { editPorts = false }
    val setup = rememberSaveable { mutableStateOf<SetupSheet?>(null) }
    SetupDialogs(setup, config, model)
    val live = status.takeIf { it.matchesRunningConfig(config) }
    val group = remember(config) { config.primaryGroup.takeIf { config.mode == RoutingMode.RULE } }
    val name = remember(config, live?.activeNodeName, live?.policyMembers) {
        if (group == null) live?.activeNodeName ?: config.displayedNode() else config.displayedNode(live?.policyMembers.orEmpty())
    }
    val profile = remember(config, live?.activeNodeID, name) {
        if (name == null || config.mode == RoutingMode.DIRECT) null
        else if (group != null) config.nodesByName[name]
        else live?.activeNodeID?.let(config.nodesByID::get) ?: config.activeProfile
    }
    val scope = rememberCoroutineScope()
    var quick by remember(config) { mutableStateOf<QuickNodeSelection?>(null) }
    var preparing by remember(config) { mutableStateOf(false) }
    val directOnly = config.activeProfiles.isEmpty() && config.activeGroups.isNotEmpty() &&
        config.activeGroups.all { it.type == GroupKind.DIRECT }
    val canChoose = !noRoute && !directOnly && config.mode != RoutingMode.DIRECT && (group == null || group.type == GroupKind.SELECTOR)
    val starting = status.state == TunnelState.STARTING
    fun showChoices() {
        if (!canChoose) return nodes()
        if (preparing || starting) return
        preparing = true
        val favorites = model.favoriteKeys.value
        val measurements = delays
        scope.launch {
            val snapshot = withContext(Dispatchers.Default) {
                QuickNodeSelection(config, profile?.id, favorites, measurements).also {
                    if (it.nodes.size > 8) config.nodeSearchIndex
                }
            }
            preparing = false
            if (snapshot.canChoose) quick = snapshot else nodes()
        }
    }
    quick?.let { QuickNodeSheet(it, model, { quick = null }, nodes, profile?.id, starting) }
    val activeTitle = when {
        name == "DIRECT" && (profile == null || group != null) -> "直连"
        name == "REJECT" && (profile == null || group != null) -> "拒绝"
        name == null -> when {
            firstRun -> "添加节点"
            directOnly -> "直连策略"
            noRoute -> "暂无兼容节点"
            group == null -> "选择节点"
            connected -> "等待策略组选择节点"
            else -> "连接后查看策略组节点"
        }
        else -> CountryFlag.labeledName(profile?.takeIf { it.name == name }?.let(config.nodeLabels::title) ?: name)
    }
    val engines = ProxyEngine.entries.filter { BuildConfig.HAS_FLYX_CORE || it == ProxyEngine.HTTPS }
    val heading: @Composable () -> Unit = {
        AdaptiveRow(leading = { space ->
            Row(space, verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                Box(Modifier.size(40.dp).clip(Compact).background(color.primary.copy(alpha = .10f)), contentAlignment = Alignment.Center) {
                    FlyxBrandMark(color.primary, Modifier.size(36.dp))
                }
                Text("FlyxMesh", style = MaterialTheme.typography.headlineSmall, fontWeight = FontWeight.Bold,
                    maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
        }) {
            if (engines.size > 1) Picker(config.engine.title, engines, model::chooseEngine, ProxyEngine::title)
            else Badge("HTTPS")
        }
    }
    val connection: @Composable () -> Unit = {
        Panel {
            ConnectionStatus(status)
            if (needsSetup) {
                SetupActions(subscriptions) { setup.value = it }
                Segments("分流模式", RoutingMode.entries, config.mode, RoutingMode::title, onSelect = changeMode)
                return@Panel
            }
            val route = group?.name ?: profile?.protocolName?.uppercase()
            AdaptiveRow(leading = { space ->
                Column(space) {
                    Row(
                        Modifier.clip(Compact).clickable(enabled = !preparing && (!canChoose || !starting), role = Role.Button,
                            onClickLabel = if (canChoose) "快捷切换" else "查看节点", onClick = ::showChoices)
                            .heightIn(min = 44.dp),
                        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(4.dp)
                    ) {
                        Text(activeTitle, Modifier.weight(1f, fill = false), style = MaterialTheme.typography.titleLarge,
                            fontSize = 20.sp, fontWeight = FontWeight.SemiBold, maxLines = 2, overflow = TextOverflow.Ellipsis)
                        if (preparing) CircularProgressIndicator(Modifier.size(16.dp), strokeWidth = 2.dp)
                        else if (canChoose) Icon(Icons.Default.KeyboardArrowDown, null, Modifier.size(18.dp), tint = color.onSurfaceVariant)
                        else Text("›", style = MaterialTheme.typography.titleLarge, color = color.onSurfaceVariant)
                    }
                    if (route != null) {
                        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                            Muted(route, Modifier.weight(1f, fill = false), maxLines = 1)
                            profile?.let { node ->
                                val pending = node.id in testing
                                Row(Modifier.clip(Compact).clickable(enabled = !pending, role = Role.Button,
                                    onClickLabel = "测试当前节点延迟") { model.test(listOf(node)) }
                                    .heightIn(min = 44.dp).padding(horizontal = 2.dp),
                                    verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(5.dp)) {
                                    if (!pending) Icon(Icons.Filled.Refresh, null, Modifier.size(16.dp), tint = color.primary)
                                    else CircularProgressIndicator(Modifier.size(15.dp), strokeWidth = 2.dp)
                                    NodeLatency(delays[node.id], pending, badge = true)
                                }
                            }
                        }
                    }
                }
            }) { space ->
                if (noRoute) {
                    val manual = config.activeFeedID == null
                    FilledTonalButton(if (manual) nodes else subscriptions, space.heightIn(min = 48.dp), shape = Compact,
                        colors = ButtonDefaults.filledTonalButtonColors(color.primaryContainer, color.onPrimaryContainer)) {
                        Text(if (manual) "添加节点" else "管理订阅")
                    }
                } else ConnectButton(status.state, toggle, space, retry = !status.lastError.isNullOrBlank())
            }
            if (noRoute) EngineAlternatives(config, model, offerFilter = true)
            status.lastError?.takeIf(String::isNotBlank)?.let { error ->
                ConnectionIssue(error, status, config.activeFeed != null, nodes, subscriptions, diagnostics, logs,
                    ports = { editPorts = true }, retryUpdate = {
                        runCatching { FlyxVpnService.reload(context) }
                            .onSuccess { model.notify("正在重新应用已保存的配置") }
                            .onFailure { model.notify("无法重新应用配置，请断开后重连") }
                    })
            }
            Segments("分流模式", RoutingMode.entries, config.mode, RoutingMode::title, onSelect = changeMode)
            AdaptiveRow(leading = { space ->
                Text(config.activeFeed?.name ?: if (firstRun) "添加订阅" else "手动节点",
                    space.clip(Compact).clickable(role = Role.Button, onClickLabel = "管理订阅", onClick = subscriptions)
                        .padding(vertical = 13.dp), color = color.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium,
                    maxLines = 2, overflow = TextOverflow.Ellipsis)
            }) {
                TextButton(diagnostics) {
                    Icon(painterResource(R.drawable.nav_diagnostics), null, Modifier.size(17.dp))
                    Spacer(Modifier.width(5.dp))
                    Text("出口体检")
                }
            }
        }
    }
    val subscription: @Composable () -> Unit = {
        val feed = config.activeFeed
        Panel {
            PanelHeader("订阅流量") {
                if (feed?.url != null) SubscriptionSyncButton(model, feed, syncing[feed.id])
                TextButton(subscriptions) { Text(if (feed == null) "添加订阅" else "管理") }
            }
            if (feed != null) {
                Text(feed.name, fontWeight = FontWeight.Medium, maxLines = 2, overflow = TextOverflow.Ellipsis)
                feed.meta?.let { Quota(it) } ?: Muted("未提供额度信息")
                SubscriptionSyncNotice(feed)
            } else Muted("启用订阅后可查看剩余流量和到期时间。")
        }
    }
    val details: @Composable () -> Unit = {
        Panel {
            PanelHeader("运行详情") { status.transport?.let { Badge(it) } }
            val engine = if (connected) status.engine else config.engine
            var expanded by rememberSaveable { mutableStateOf(false) }
            val engineTitle = listOfNotNull(engine.title, versions[engine]).joinToString(" · ")
            Row(Modifier.fillMaxWidth().heightIn(min = 48.dp)
                .semantics { stateDescription = if (expanded) "已展开" else "已收起" }
                .clickable(role = Role.Button, onClickLabel = if (expanded) "收起版本" else "展开版本") { expanded = !expanded },
                verticalAlignment = Alignment.CenterVertically) {
                Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(3.dp)) {
                    Text("内核版本", style = MaterialTheme.typography.bodyMedium, fontWeight = FontWeight.Medium)
                    if (!expanded) Muted(engineTitle)
                }
                Icon(Icons.Filled.KeyboardArrowDown, null, Modifier.rotate(if (expanded) 180f else 0f), tint = color.onSurfaceVariant)
            }
            if (expanded) CoreVersionList(versions, engine)
            HorizontalDivider(color = color.outlineVariant)
            FailoverSetting(config, model)
            HorizontalDivider(color = color.outlineVariant)
            val activePort = status.localProxyPort?.takeIf { connected && it > 0 }
            if (activePort == null) {
                SettingRow("本地 HTTP 代理", "未监听")
                return@Panel
            }
            ProxyAddress("HTTP", activePort, config.settings.httpPort, model)
            if (status.engine == ProxyEngine.XRAY) status.localSocksPort?.takeIf { it > 0 }?.let {
                ProxyAddress("SOCKS5", it, config.settings.socksPort, model)
            }
        }
    }
    val showUpdate = !updateState.dismissed && updateState.hasUpdate
    val update: @Composable () -> Unit = { Panel { AppUpdateContent(model, updateState, summary = true) } }
    BoxWithConstraints(modifier) {
        val wide = !needsSetup && maxWidth >= 720.dp * LocalDensity.current.fontScale.coerceAtLeast(1f)
        Page(Modifier.fillMaxSize()) {
            item(key = "heading") { heading() }
            if (wide) {
                item(key = "dashboard") {
                    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(14.dp)) {
                        Column(Modifier.weight(0.47f), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                            connection()
                            subscription()
                            if (showUpdate) update()
                        }
                        Column(Modifier.weight(0.53f), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                            TrafficPanel(status, model.trafficInspection)
                            details()
                        }
                    }
                }
            } else {
                item(key = "connection") { connection() }
                if (showUpdate) item(key = "app-update") { update() }
                if (!needsSetup) {
                    item(key = "traffic") { TrafficPanel(status, model.trafficInspection) }
                    item(key = "subscription") { subscription() }
                }
                item(key = "details") { details() }
            }
        }
    }
}

@Composable
private fun ProxyAddress(protocol: String, port: Int, preferred: Int, model: FlyxViewModel) {
    val context = LocalContext.current
    val address = "127.0.0.1:$port"
    val label = "$protocol 地址"
    SettingRow(label, address) {
        TextButton({
            context.copyText(label, address)
            model.notify("已复制 $protocol 地址")
        }, modifier = Modifier.semantics { contentDescription = "复制本地 $label" }) { Text("复制") }
    }
    if (port != preferred) Muted("当前使用 $port，设置中的端口为 $preferred。")
}

@Composable
private fun ConnectButton(state: TunnelState, toggle: () -> Unit, modifier: Modifier, retry: Boolean = false) {
    val color = MaterialTheme.colorScheme
    val colors = when (state) {
        TunnelState.STOPPED -> ButtonDefaults.buttonColors()
        TunnelState.RUNNING -> ButtonDefaults.buttonColors(color.secondaryContainer, color.onSecondaryContainer)
        TunnelState.STARTING -> ButtonDefaults.buttonColors(color.primaryContainer, color.onPrimaryContainer)
    }
    Button(toggle, modifier.heightIn(min = 48.dp), colors = colors,
        shape = Compact, contentPadding = PaddingValues(horizontal = 14.dp, vertical = 8.dp)) {
        if (state == TunnelState.STARTING) CircularProgressIndicator(Modifier.size(16.dp), strokeWidth = 2.dp)
        else Icon(painterResource(R.drawable.connection_power), null, Modifier.size(18.dp))
        Spacer(Modifier.width(6.dp))
        Text(when (state) {
            TunnelState.RUNNING -> "断开"
            TunnelState.STARTING -> "取消连接"
            TunnelState.STOPPED -> if (retry) "重试" else "连接"
        })
    }
}

@Composable
private fun ConnectionIssue(error: String, status: TunnelSnapshot, hasSubscription: Boolean, nodes: () -> Unit,
                            subscriptions: () -> Unit, diagnostics: () -> Unit, logs: () -> Unit, ports: () -> Unit,
                            retryUpdate: () -> Unit) {
    val safe = remember(error) { LogPrivacy.redact(error).take(400) }
    val issue = remember(safe) { LogIssue.from(safe) }
    val kept = status.state == TunnelState.RUNNING
    val colors = MaterialTheme.colorScheme
    val tone = if (kept) colors.tertiary else colors.error
    val next = when (issue) {
        LogIssue.PORT -> (if (kept) "查看端口" else "修改端口") to ports
        LogIssue.AUTH -> if (hasSubscription) "管理订阅" to subscriptions else "检查节点" to nodes
        LogIssue.SYNC -> "管理订阅" to subscriptions
        LogIssue.TLS, LogIssue.NODES, LogIssue.NETWORK -> "检查节点" to nodes
        LogIssue.DNS, LogIssue.TIMEOUT -> "出口体检" to diagnostics
        LogIssue.PERMISSION, null -> null
    }
    Column(Modifier.fillMaxWidth().clip(Compact).background(tone.copy(alpha = .07f))
        .padding(start = 12.dp, end = 12.dp, top = 12.dp, bottom = 2.dp),
        verticalArrangement = Arrangement.spacedBy(5.dp)) {
        Text(if (kept) "新配置未生效" else issue?.label ?: "连接未成功", color = tone,
            style = MaterialTheme.typography.labelLarge, fontWeight = FontWeight.SemiBold,
            modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite })
        if (kept) {
            val actual = listOfNotNull(status.engine.title, status.mode.title, status.activeNodeName?.let(LogPrivacy::redact))
            Text("仍在使用 " + actual.joinToString(" · "), style = MaterialTheme.typography.bodySmall,
                maxLines = 3, overflow = TextOverflow.Ellipsis)
        }
        Text(safe, style = MaterialTheme.typography.bodySmall, maxLines = 4, overflow = TextOverflow.Ellipsis)
        if (issue != null) Muted(issue.advice)
        FlowRow(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(4.dp)) {
            if (kept) TextButton(retryUpdate) { Text("重新应用") }
            next?.let { (label, action) -> TextButton(action) { Text(label) } }
            TextButton(logs) { Text("查看日志") }
        }
    }
}

private enum class SetupSheet { OFFLINE, MANUAL, SHARE, SCAN }

@Composable
internal fun EngineAlternatives(config: AppConfig, model: FlyxViewModel, offerFilter: Boolean = false) {
    val manual = config.activeFeedID == null
    val filtered = config.activeFeed?.excludeKeywords?.isNotEmpty() == true
    val source = if (manual) "当前手动节点" else "此订阅"
    val reason = when {
        manual && config.sourceNodes.isEmpty() -> "还没有手动节点，也可以在「订阅」启用已有来源。"
        filtered -> "筛选后没有适用于 ${config.engine.title} 的节点，请检查排除关键词。"
        else -> "${source}暂无适用于 ${config.engine.title} 的节点。"
    }
    Muted(reason)
    if (offerFilter && filtered) {
        var editing by rememberSaveable(config.activeFeedID) { mutableStateOf(false) }
        TextButton({ editing = true }) { Text("检查过滤") }
        config.activeFeed?.takeIf { editing }?.let { feed ->
            NodeExclusionEditor(config, feed, { editing = false }) { original, keywords ->
                model.saveNodeExclusions(feed.id, original, keywords)
            }
        }
    }
    if (!BuildConfig.HAS_FLYX_CORE || config.sourceNodes.isEmpty()) return
    var matches by remember(config) { mutableStateOf(emptyMap<ProxyEngine, Int>()) }
    LaunchedEffect(config) {
        matches = withContext(Dispatchers.Default) { config.matchingEngines() }
    }
    if (matches.isEmpty()) return
    if (matches.size > 1) {
        Picker("切换到兼容内核", matches.keys.toList(), model::chooseEngine) { engine ->
            "${engine.title} · ${matches[engine]} 个节点"
        }
    } else {
        val engine = matches.keys.first()
        OutlinedButton({ model.chooseEngine(engine) }) { Text("切换到 ${engine.title} · ${matches[engine]} 个节点") }
    }
}

@Composable
private fun SetupDialogs(sheet: MutableState<SetupSheet?>, config: AppConfig, model: FlyxViewModel) {
    val scanner = rememberLauncherForActivityResult(ScanContract()) { result ->
        result.contents?.trim()?.takeIf(String::isNotEmpty)?.let {
            model.shareDraft.value = it
            sheet.value = SetupSheet.SHARE
        }
    }
    when (sheet.value) {
        SetupSheet.SCAN -> LaunchedEffect(Unit) {
            sheet.value = null
            scanner.launch(ScanOptions().setDesiredBarcodeFormats(ScanOptions.QR_CODE)
                .setPrompt("扫描节点二维码").setBeepEnabled(false))
        }
        SetupSheet.OFFLINE -> LocalImportDialog(model, config, offline = true) {
            model.offlineDraft.value = ""
            sheet.value = null
        }
        SetupSheet.SHARE -> LocalImportDialog(model, config, offline = false) {
            model.shareDraft.value = ""
            sheet.value = null
        }
        SetupSheet.MANUAL -> {
            val draft by model.nodeDraft.collectAsState()
            val fresh = remember { NodeDraft() }
            NodeEditor(draft ?: fresh, config, { model.nodeDraft.value = it }, {
                model.nodeDraft.value = null
                sheet.value = null
            }) { candidate -> model.saveNode(candidate).also { if (it) sheet.value = null } }
        }
        null -> Unit
    }
}

@Composable
private fun SetupActions(subscriptions: () -> Unit, show: (SetupSheet) -> Unit) {
    var menu by remember { mutableStateOf(false) }
    Text("添加第一条线路", style = MaterialTheme.typography.headlineSmall, fontWeight = FontWeight.Bold)
    Muted("先选择来源，确认节点后再连接。")
    SetupOption("导入在线订阅", "粘贴链接或扫描订阅二维码", R.drawable.nav_subscriptions, subscriptions, true)
    SetupOption("离线导入", "从本地文件或配置文本添加", R.drawable.import_folder, { show(SetupSheet.OFFLINE) })
    Box {
        SetupOption("添加节点", "手动填写、粘贴分享链接或扫码", R.drawable.nav_nodes, { menu = true })
        DropdownMenu(menu, { menu = false }) {
            fun open(item: SetupSheet) {
                menu = false
                show(item)
            }
            DropdownMenuItem(text = { Text("新增 HTTPS 节点") }, onClick = { open(SetupSheet.MANUAL) })
            DropdownMenuItem(text = { Text("粘贴分享链接") }, onClick = { open(SetupSheet.SHARE) })
            DropdownMenuItem(text = { Text("扫描节点二维码") }, onClick = { open(SetupSheet.SCAN) })
        }
    }
    HorizontalDivider()
}

@Composable
private fun SetupOption(label: String, detail: String, icon: Int, action: () -> Unit, primary: Boolean = false) {
    val colors = MaterialTheme.colorScheme
    Row(Modifier.fillMaxWidth().clip(Compact).background(if (primary) colors.primary.copy(alpha = .09f) else colors.surfaceVariant)
        .clickable(role = Role.Button, onClick = action).padding(12.dp),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
        Icon(painterResource(icon), null, Modifier.size(20.dp), tint = colors.primary)
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(3.dp)) {
            Text(label, color = if (primary) colors.primary else colors.onSurface, fontWeight = FontWeight.SemiBold,
                style = MaterialTheme.typography.bodyLarge)
            Muted(detail)
        }
        Icon(Icons.Filled.KeyboardArrowDown, null, Modifier.size(17.dp).rotate(-90f), tint = colors.onSurfaceVariant)
    }
}

@Composable
private fun ConnectionStatus(status: TunnelSnapshot) {
    val colors = MaterialTheme.colorScheme
    val connected = status.state == TunnelState.RUNNING
    val stateColor = when {
        connected -> colors.secondary
        status.state == TunnelState.STARTING -> colors.tertiary
        status.lastError != null -> colors.error
        else -> colors.onSurfaceVariant
    }
    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        Box(Modifier.size(14.dp).background(stateColor.copy(alpha = .13f), CircleShape)
            .padding(3.dp).background(stateColor, CircleShape))
        Text(status.state.label, Modifier.weight(1f), style = MaterialTheme.typography.titleSmall,
            fontWeight = FontWeight.SemiBold, color = stateColor)
        status.startedAt?.takeIf { connected }?.let { since ->
            val seconds = ((status.updatedAt - since) / 1000).coerceAtLeast(0)
            val elapsed = durationLabel(seconds)
            Muted(elapsed, Modifier.semantics { contentDescription = "已连接时长 $elapsed" })
        }
    }
}

private fun durationLabel(seconds: Long) =
    String.format(Locale.ROOT, "%02d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)

@Composable
private fun LastUsagePanel(usage: SessionUsage) {
    val colors = MaterialTheme.colorScheme
    val measured = remember(usage) {
        val stamp = Date(usage.measuredAt)
        val date = SimpleDateFormat("yyyyMMdd", Locale.ROOT)
        val pattern = if (date.format(stamp) == date.format(Date())) "HH:mm:ss" else "MM/dd HH:mm:ss"
        "统计至 " + SimpleDateFormat(pattern, Locale.ROOT).format(stamp)
    }
    val totals = usage.totals
    val values = listOf(
        Triple("下载", byteCount(totals.downloadedBytes), colors.primary),
        Triple("上传", byteCount(totals.uploadedBytes), colors.secondary),
        Triple("统计时长", durationLabel(usage.seconds), colors.onSurfaceVariant)
    )
    val scale = LocalDensity.current.fontScale
    Panel {
        BoxWithConstraints(Modifier.fillMaxWidth()) {
            val stacked = maxWidth < 290.dp * scale
            Column(verticalArrangement = Arrangement.spacedBy(9.dp)) {
                PanelHeader("上次连接") {
                    if (!stacked) Muted(measured)
                    IconButton({ FlyxState.clearLastUsage(usage) }) {
                        Icon(Icons.Default.Close, "清除上次连接用量", Modifier.size(18.dp), tint = colors.onSurfaceVariant)
                    }
                }
                if (stacked) {
                    Muted(measured)
                    values.forEach { (label, value, tint) ->
                        FlowRow(Modifier.fillMaxWidth().semantics(mergeDescendants = true) {},
                            horizontalArrangement = Arrangement.SpaceBetween, itemVerticalAlignment = Alignment.CenterVertically) {
                            Text(label, style = MaterialTheme.typography.labelMedium, color = tint, modifier = Modifier.padding(end = 6.dp))
                            Text(value, style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold)
                        }
                    }
                } else {
                    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                        values.forEach { (label, value, tint) ->
                            Column(Modifier.semantics(mergeDescendants = true) {}, verticalArrangement = Arrangement.spacedBy(2.dp)) {
                                Text(label, style = MaterialTheme.typography.labelMedium, color = tint)
                                Text(value, style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold)
                            }
                        }
                    }
                }
                val track = if (totals.uploadedBytes > 0) colors.secondary else colors.surfaceVariant
                Box(Modifier.fillMaxWidth().height(5.dp).clip(CircleShape).background(track)) {
                    Box(Modifier.fillMaxHeight().fillMaxWidth(usage.downloadFraction).background(colors.primary))
                }
                Muted("仅统计本机用量，订阅计费以服务商为准。")
            }
        }
    }
}

internal data class TrafficReview(val samples: List<TrafficSample>, val index: Int)

internal class TrafficInspection {
    val direction = mutableStateOf<TrafficDirection?>(null)
    val review = mutableStateOf<TrafficReview?>(null)

    fun reset(clearDirection: Boolean = true) {
        if (clearDirection) direction.value = null
        review.value = null
    }
}

@Composable
private fun TrafficPanel(status: TunnelSnapshot, inspection: TrafficInspection) {
    val lastUsage by FlyxState.lastUsage.collectAsState()
    if (status.state == TunnelState.STOPPED) lastUsage?.let {
        LastUsagePanel(it)
        return
    }
    var direction by inspection.direction
    var review by inspection.review
    val samples = review?.samples ?: status.samples
    val selection = review?.index
    val sample = selection?.let(samples::get) ?: samples.lastOrNull()
    val connected = status.state == TunnelState.RUNNING
    val total = status.totals
    val first = samples.firstOrNull()?.measuredAt
    val last = samples.lastOrNull()?.measuredAt
    Panel {
        val large = LocalDensity.current.fontScale > 1.25f
        PanelHeader(if (selection == null) "实时流量" else "流量回看") {
            if (connected) {
                Box(Modifier.heightIn(min = 48.dp), contentAlignment = Alignment.CenterEnd) {
                    if (selection != null) {
                        val stamp = sample?.measuredAt
                        val time = remember(stamp) { stamp?.let { SimpleDateFormat("HH:mm:ss", Locale.ROOT).format(Date(it)) } }
                        TextButton({ review = null }, contentPadding = PaddingValues(horizontal = 4.dp, vertical = 0.dp),
                            modifier = Modifier.semantics { contentDescription = "返回实时速率" }) {
                            if (!large && time != null) Text(time, style = MaterialTheme.typography.labelMedium)
                            if (!large && time != null) Spacer(Modifier.width(8.dp))
                            Text("返回实时")
                        }
                    } else if (first != null && last != null && last > first) Muted("近 ${(last - first) / 1000} 秒")
                }
            }
        }
        if (!connected) {
            Muted("连接后显示实时速率和本次用量")
            return@Panel
        }
        if (large && selection != null) sample?.measuredAt?.let {
            Muted(SimpleDateFormat("HH:mm:ss", Locale.ROOT).format(Date(it)))
        }
        val metrics: @Composable (Modifier) -> Unit = { modifier ->
            TrafficDirection.entries.forEach { item ->
                val bytes = if (item == TrafficDirection.DOWN) total.downloadedBytes else total.uploadedBytes
                val peak = review?.samples?.maxOfOrNull(item::rate)
                val detail = when {
                    peak != null -> "峰值 ${byteCount(peak)}/s"
                    sample == null -> "本次 —"
                    else -> "本次 ${byteCount(bytes)}"
                }
                Rate(item, sample, detail, item == direction, modifier) {
                    direction = if (direction == item) null else item
                }
            }
        }
        if (large) {
            Column(Modifier.fillMaxWidth()) { metrics(Modifier.fillMaxWidth()) }
        } else {
            Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                metrics(Modifier.weight(1f))
            }
        }
        TrafficChart(samples, direction, selection) { index ->
            review = index?.takeIf { it in samples.indices }?.let { TrafficReview(samples, it) }
        }
    }
}

@Composable
private fun Rate(item: TrafficDirection, sample: TrafficSample?, detail: String, active: Boolean,
                 modifier: Modifier, onSelect: () -> Unit) {
    val down = item == TrafficDirection.DOWN
    val color = if (down) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.secondary
    Column(modifier.clip(Compact).background(color.copy(alpha = if (active) .09f else 0f))
        .clickable(role = Role.Button, onClickLabel = if (active) "显示上传和下载曲线" else "只看${item.label}曲线", onClick = onSelect)
        .semantics { selected = active }.padding(horizontal = 6.dp, vertical = 5.dp),
        verticalArrangement = Arrangement.spacedBy(3.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Text(if (down) "↓ 下载" else "↑ 上传", style = MaterialTheme.typography.labelMedium, color = color)
            if (active) Icon(Icons.Filled.Check, null, modifier = Modifier.padding(start = 6.dp).size(15.dp), tint = color)
        }
        Text(sample?.let { "${byteCount(item.rate(it))}/s" } ?: "—", fontWeight = FontWeight.SemiBold,
            style = MaterialTheme.typography.titleLarge, maxLines = 2, overflow = TextOverflow.Ellipsis)
        Muted(detail)
    }
}
