package io.flyxmesh.android

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.KeyboardArrowRight
import androidx.compose.material.icons.filled.KeyboardArrowDown
import androidx.compose.material.icons.filled.MoreVert
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.text
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.rememberTextMeasurer
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import io.flyxmesh.android.core.*
import kotlinx.coroutines.launch
import java.net.ConnectException
import java.net.SocketTimeoutException
import java.net.UnknownHostException
import javax.net.ssl.SSLException

private enum class ProbeTab(val label: String) { HEALTH("出口体检"), CONNECTIONS("最近连接"), MATRIX("多节点对比") }
internal enum class ConnectionFilter(val label: String) { ALL("全部"), DIRECT("直连"), PROXY("代理"), REJECT("拦截"), ACTIVE("活跃"), FAILED("失败") }

// The activity ViewModel holds this only in memory. Neither connection
// records nor the user's search belong in the saved state Bundle.
internal class ConnectionReview {
    val held = mutableStateOf<List<ConnectionRecord>?>(null)
    val since = mutableStateOf<Long?>(null)
    val search = mutableStateOf("")
    val filter = mutableStateOf(ConnectionFilter.ALL)
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
internal fun DiagnosticsScreen(config: AppConfig, model: FlyxViewModel, locateRule: (ConnectionRule) -> Unit,
                               modifier: Modifier, review: ConnectionReview, overview: () -> Unit) {
    val exit by model.exit.collectAsState()
    val exitFailure by model.exitFailure.collectAsState()
    val exitBusy by model.exitBusy.collectAsState()
    val sites by model.sites.collectAsState()
    val siteBusy by model.siteBusy.collectAsState()
    val trace by model.domainTrace.collectAsState()
    var editingTraceRule by remember(trace) { mutableStateOf(false) }
    val traceBusy by model.domainTraceBusy.collectAsState()
    var tab by rememberSaveable { mutableStateOf(ProbeTab.HEALTH) }
    val custom by model.customSite.collectAsState()
    val batchSize by model.siteBatchSize.collectAsState()
    val status by FlyxState.status.collectAsState()
    var issuesOnly by rememberSaveable { mutableStateOf(false) }
    var url by remember { mutableStateOf("") }
    var traceInput by remember { mutableStateOf(trace?.domain.orEmpty()) }
    val pageState = rememberLazyListState()
    val scope = rememberCoroutineScope()
    var showIp by remember(exit?.ip) { mutableStateOf(false) }
    val focus = LocalFocusManager.current
    val window = LocalWindowInfo.current
    LaunchedEffect(window.isWindowFocused) {
        if (!window.isWindowFocused) {
            showIp = false
            focus.clearFocus()
        }
    }
    val canRead = status.state == TunnelState.RUNNING && status.engine == config.engine && status.activeFeedID == config.activeFeedID
    var hold by review.held
    val paused = hold != null
    var since by review.since
    var searching by review.search
    var connectionFilter by review.filter
    var ruleTarget by remember(review) { mutableStateOf<ConnectionRecord?>(null) }
    var siteDetail by remember(config.engine, config.activeFeedID) { mutableStateOf<Diagnostics.Site?>(null) }
    val context = LocalContext.current
    val targets = listOfNotNull(custom) + Diagnostics.sites
    val busy = siteBusy.isNotEmpty()
    val issues = targets.filter { target ->
        sites[target.name]?.let { it.getOrNull().siteOutcome != SiteOutcome.PASSED } == true
    }
    val stats = ProbeSummary.of(sites.values.map { it.getOrNull() })
    val filtered = if (issuesOnly && issues.isNotEmpty()) issues else targets
    val density = LocalDensity.current
    val width = with(density) { window.containerSize.width.toDp() }
    val largeText = density.fontScale > 1.25f
    val columns = when {
        density.fontScale > 1.7f && width < 400.dp -> 1
        width < 344.dp || largeText && width < 490.dp -> 2
        width >= 600.dp -> 4
        else -> 3
    }
    LaunchedEffect(issues.isEmpty(), busy) { if (!busy && issues.isEmpty()) issuesOnly = false }
    val time = remember { java.text.SimpleDateFormat("HH:mm:ss", java.util.Locale.getDefault()) }
    val query = remember(searching) { ConnectionSearch(searching) }
    val records = if (tab != ProbeTab.CONNECTIONS) emptyList()
        else hold ?: if (canRead) FlyxState.connections.collectAsState().value else emptyList()
    val connectionRecords = remember(records, query, since) {
        records.filter { it.startedAt >= (since ?: 0L) && query.matches(it) }
    }
    fun matches(filter: ConnectionFilter, record: ConnectionRecord) = when (filter) {
        ConnectionFilter.ALL -> true
        ConnectionFilter.DIRECT -> record.action == RuleAction.DIRECT
        ConnectionFilter.PROXY -> record.action == RuleAction.PROXY
        ConnectionFilter.REJECT -> record.action == RuleAction.REJECT
        ConnectionFilter.ACTIVE -> !record.dispatchOnly && record.endedAt == null && record.error == null
        ConnectionFilter.FAILED -> record.error != null
    }
    val visibleConnections = remember(connectionRecords, connectionFilter) {
        connectionRecords.filter { matches(connectionFilter, it) }
    }
    fun traceSite(site: Diagnostics.Site) {
        focus.clearFocus()
        traceInput = if (site.name == "自定义") DiagnosticAddressPreview.from(site.url)?.origin ?: site.url else site.url
        model.traceDomain(traceInput)
        scope.launch { pageState.animateScrollToItem(2) }
    }

    fun runTrace() {
        if (traceBusy || traceInput.isBlank()) return
        focus.clearFocus()
        model.traceDomain(traceInput.trim())
    }

    fun checkCustomSite() {
        if (busy || url.isBlank()) return
        focus.clearFocus()
        runCatching { subscriptionURI(url.trim()).toASCIIString() }
            .onSuccess {
                issuesOnly = false
                model.checkSites(listOf(Diagnostics.Site("自定义", it)))
                if (model.customSite.value?.url == it) url = ""
            }.onFailure { model.notify("请输入有效的 HTTP(S) 地址") }
    }

    Page(modifier, pageState) {
        item { PageTitle("检测") }
        item {
            Segments("检测方式", ProbeTab.entries, tab, { section ->
                if (section == ProbeTab.MATRIX && columns <= 2) "节点对比" else section.label
            }) { next ->
                if (next != ProbeTab.HEALTH) showIp = false
                tab = next
            }
        }
        if (tab == ProbeTab.HEALTH) {
            item {
                Panel {
                    val traceAction: @Composable () -> Unit = {
                        Button({
                            if (traceBusy) model.resetDomainTrace() else runTrace()
                        }, enabled = traceBusy || traceInput.isNotBlank(), contentPadding = PaddingValues(horizontal = 14.dp)) {
                            Text(if (traceBusy) "停止诊断" else "开始诊断")
                        }
                    }
                    PanelHeader("域名链路诊断") { if (!largeText) traceAction() }
                    val change: (String) -> Unit = { model.resetDomainTrace(); traceInput = it }
                    val preview = remember(traceInput) { DiagnosticAddressPreview.from(traceInput) }
                    DiagnosticAddressField(traceInput, change, "域名或 URL", preview, onSubmit = ::runTrace)
                    DiagnosticAddressOptions(preview, change)
                    QuickDomains(enabled = !traceBusy) { domain ->
                        focus.clearFocus()
                        model.resetDomainTrace()
                        traceInput = domain
                    }
                    if (largeText) traceAction()
                    if (traceBusy) LinearProgressIndicator(Modifier.fillMaxWidth())
                    trace?.let { result ->
                        HorizontalDivider(color = MaterialTheme.colorScheme.outlineVariant)
                        DomainTraceStages(result)
                        val summary = remember(result) { result.routingSummary() }
                        FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp), itemVerticalAlignment = Alignment.CenterVertically) {
                            if (result.domain.isNotBlank()) OutlinedButton({ editingTraceRule = true }) { Text("快速分流") }
                            if (summary != null) TextButton({
                                context.copyText("FlyxMesh 分流摘要", summary, sensitive = true)
                                model.notify("已复制分流摘要，可粘贴到面板的分流预演")
                            }) { Text("复制分流摘要") }
                        }
                    }
                }
            }
            item {
                Panel {
                    PanelHeader("出口信息") { TextButton({ showIp = false; model.checkExit() }, enabled = !exitBusy) {
                        Text(if (exitBusy) "查询中…" else "刷新")
                    } }
                    when (status.state) {
                        TunnelState.STOPPED -> Muted("代理未连接，出口查询和站点检测将使用当前网络直连。")
                        TunnelState.STARTING -> Muted("代理正在连接，请稍后检测。")
                        TunnelState.RUNNING -> Muted(listOfNotNull(status.engine.title, status.mode.title, status.activeNodeName).joinToString(" · "))
                    }
                    val info = exit
                    exitFailure?.let {
                        FailureText(listOfNotNull(networkFailure(it), "仍显示上次查询结果".takeIf { info != null }).joinToString(" · "))
                    }
                    if (info == null) {
                        if (exitFailure == null && status.state == TunnelState.RUNNING) Muted("刷新以查看出口 IP 与地理位置。")
                    }
                    else {
                        if (info.ip.isNotBlank()) {
                            FlowRow(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween,
                                itemVerticalAlignment = Alignment.CenterVertically) {
                                val masked = if (':' in info.ip) "••••:••••:••••" else "•••.•••.•••.•••"
                                Text(if (showIp) info.ip.replace(":", ":\u200B") else masked,
                                    Modifier.clearAndSetSemantics { contentDescription = if (showIp) info.ip else "IP 已隐藏" },
                                    fontFamily = FontFamily.Monospace, style = MaterialTheme.typography.bodyMedium)
                                Row {
                                    TextButton({ showIp = !showIp }) { Text(if (showIp) "隐藏 IP" else "显示 IP") }
                                    TextButton({ context.copyText("出口 IP", info.ip, sensitive = true); model.notify("已复制 IP") }) { Text("复制") }
                                }
                            }
                        }
                        val location = listOfNotNull(CountryFlag.flagForCountryCode(info.countryCode),
                            info.country, info.city).filter(String::isNotBlank).distinct().joinToString("  ")
                        if (location.isNotBlank()) Muted(location)
                        if (info.isp.isNotBlank() || info.asn.isNotBlank()) Muted(listOf(info.isp, info.asn).filter(String::isNotBlank).joinToString("  ·  "))
                    }
                }
            }
            item {
                Panel {
                    PanelHeader("站点连通性") {
                        TextButton({
                            if (busy) model.cancelSites()
                            else {
                                issuesOnly = false
                                model.checkSites(Diagnostics.sites)
                            }
                        }) {
                            Text(if (busy) "停止检测" else if (custom == null) "全部检测" else "检测预设")
                        }
                    }
                    if (busy) {
                        val done = (batchSize - siteBusy.size).coerceAtLeast(0)
                        LinearProgressIndicator(progress = { done.toFloat() / batchSize.coerceAtLeast(1) }, modifier = Modifier.fillMaxWidth())
                        Muted("检测中 · 已完成 $done / $batchSize")
                    }
                    val preview = remember(url) { DiagnosticAddressPreview.from(url) }
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
                        DiagnosticAddressField(url, { url = it }, if (largeText || width < 344.dp) "网址" else "自定义检测 URL",
                            preview, Modifier.weight(1f), ::checkCustomSite)
                        FilledTonalButton(::checkCustomSite, enabled = url.isNotBlank() && !busy) { Text("检测") }
                    }
                    DiagnosticAddressOptions(preview) { url = it }
                    if (stats.completed > 0) {
                        HorizontalDivider(color = MaterialTheme.colorScheme.outlineVariant)
                        Muted("已检测 ${stats.completed}/${targets.size}" + (stats.medianMs?.let { " · 响应中位 $it ms" } ?: ""))
                        FlowRow(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                            Badge("通过 ${stats.passed}", MaterialTheme.colorScheme.secondary)
                            Badge("受限 ${stats.restricted}", if (stats.restricted > 0) MaterialTheme.colorScheme.tertiary else MaterialTheme.colorScheme.onSurfaceVariant)
                            Badge("失败 ${stats.failed}", if (stats.failed > 0) MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.onSurfaceVariant)
                        }
                    }
                    if (issues.isNotEmpty()) {
                        FlowRow(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                            FlyxFilterChip(issuesOnly, { issuesOnly = !issuesOnly }, { Text(if (issuesOnly) "显示全部" else "只看异常") },
                                enabled = !busy)
                            TextButton({ model.checkSites(issues) }, enabled = !busy) { Text("重测异常 ${issues.size}") }
                        }
                    }
                    custom?.let { site ->
                        if (site in filtered) {
                            Row(verticalAlignment = Alignment.CenterVertically) {
                                Muted(subscriptionURI(site.url).host, Modifier.weight(1f), maxLines = 2)
                                TextButton(model::removeCustomSite, enabled = !busy) { Text("移除") }
                            }
                            SiteTile(site, sites[site.name], site.name in siteBusy, !busy,
                                { model.checkSites(listOf(site)) }, { traceSite(site) }, !traceBusy, { siteDetail = site }, Modifier.fillMaxWidth())
                        }
                    }
                }
            }
            items(filtered.filterNot { it == custom }.chunked(columns)) { targetRow ->
                Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    targetRow.forEach { target ->
                        SiteTile(target, sites[target.name], target.name in siteBusy, !busy,
                            { model.checkSites(listOf(target)) }, { traceSite(target) }, !traceBusy, { siteDetail = target }, Modifier.weight(1f))
                    }
                    repeat(columns - targetRow.size) { Spacer(Modifier.weight(1f)) }
                }
            }
        } else if (tab == ProbeTab.CONNECTIONS) {
            if (!canRead && !paused) {
                item {
                    Panel {
                        PanelHeader("连接记录")
                        Muted(when (status.state) {
                            TunnelState.STARTING -> "连接状态变更中…"
                            TunnelState.RUNNING -> "实际运行的内核或来源与当前配置不同，请先在概览核对。"
                            TunnelState.STOPPED -> "启动代理并访问目标应用后，返回这里查看连接记录。"
                        })
                        TextButton(overview) { Text("前往概览") }
                    }
                }
                return@Page
            }
            item {
                Panel {
                    PanelHeader(if (!canRead) "上次记录" else if (paused) "已暂停" else "连接记录") {
                        if (paused && canRead) TextButton({ hold = FlyxState.connections.value }) { Text("刷新") }
                        TextButton({
                            if (!canRead) {
                                searching = ""
                                since = null
                                connectionFilter = ConnectionFilter.ALL
                            }
                            hold = if (paused) null else FlyxState.connections.value
                        }) {
                            Text(if (paused && !canRead) "结束回看" else if (paused) "继续" else "暂停")
                        }
                    }
                    if (paused && !canRead) Muted("当前显示上次暂停时的记录，重新连接后将自动清除。")
                    FlowRow(horizontalArrangement = Arrangement.spacedBy(6.dp), itemVerticalAlignment = Alignment.CenterVertically) {
                        if (canRead || since != null) TextButton({
                            focus.clearFocus()
                            if (since == null) {
                                hold = null
                                since = System.currentTimeMillis()
                                connectionFilter = ConnectionFilter.ALL
                            } else since = null
                        }, enabled = canRead || since != null) { Text(since?.let { "${time.format(java.util.Date(it))} 起 · 重置" } ?: "从现在看") }
                        Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                            listOf("淘宝", "饿了么").forEach { name ->
                                FlyxFilterChip(searching == name, {
                                    focus.clearFocus()
                                    searching = if (searching == name) "" else name
                                    connectionFilter = ConnectionFilter.ALL
                                }, { Text(name) })
                            }
                        }
                    }
                    Muted("仅系统确认时显示来源应用。共用域名可能来自多个应用。")
                    SearchField(searching, { searching = it }, "应用、域名、出口或规则，空格组合", compact = "搜索连接")
                    val options = ConnectionFilter.entries.filterNot { it == ConnectionFilter.ACTIVE && config.engine == ProxyEngine.XRAY }
                    CountFilters(options, connectionFilter, { filter ->
                        "${filter.label} ${connectionRecords.count { matches(filter, it) }}"
                    }) { connectionFilter = if (connectionFilter == it) ConnectionFilter.ALL else it }
                    if (visibleConnections.isEmpty()) {
                        val filtering = !query.isEmpty || since != null || connectionFilter != ConnectionFilter.ALL
                        Muted(when {
                            canRead && since != null && records.none { it.startedAt >= (since ?: 0L) } ->
                                "还没有新连接。已复用的连接不会重复显示。"
                            !query.isEmpty && connectionRecords.isEmpty() -> "没有匹配的连接。可减少关键词或清除筛选。"
                            connectionFilter == ConnectionFilter.FAILED && config.engine != ProxyEngine.HTTPS -> "当前内核未提供失败记录"
                            connectionFilter == ConnectionFilter.FAILED -> "当前没有失败记录"
                            connectionFilter == ConnectionFilter.ACTIVE -> "当前没有活跃连接"
                            filtering -> "当前条件下没有匹配的连接。"
                            !canRead -> "暂停时没有连接记录。"
                            paused -> "列表已暂停，继续刷新以查看新连接。"
                            else -> "暂无记录。访问目标应用后，返回这里查看新连接。"
                        })
                        if (filtering) TextButton({
                            searching = ""
                            since = null
                            connectionFilter = ConnectionFilter.ALL
                        }) { Text("清除筛选") }
                    }
                }
            }
            items(visibleConnections, key = { it.id }) { item ->
                ConnectionCard(item, time.format(java.util.Date(item.startedAt))) {
                    focus.clearFocus()
                    ruleTarget = item
                }
            }
        } else {
            item { ComparisonPanel(config, model) }
        }
    }
    if (editingTraceRule) trace?.let { result ->
        QuickRuleSheet("链路诊断", result.domain, config, model, { editingTraceRule = false }) {
            SelectionContainer { Text(result.domain, fontFamily = FontFamily.Monospace) }
            result.rule?.let { rule ->
                Text((if (rule.estimated) "规则推断" else "分流结果") + " · " + rule.action.title)
                if (rule.label.isNotBlank()) Muted(rule.label)
            }
            result.route?.chain?.takeIf { it.isNotEmpty() }?.let { Muted(it.joinToString(" → ")) }
        }
    }
    siteDetail?.let { site ->
        val host = remember(site) { subscriptionURI(site.url).host }
        QuickRuleSheet("站点详情", host, config, model, { siteDetail = null }) {
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                SiteBrandIcon(site.name, Modifier.size(26.dp))
                Text(site.name, Modifier.weight(1f), fontWeight = FontWeight.SemiBold)
                if (site.name in siteBusy) Muted("检测中…")
                else sites[site.name]?.let { check -> ProbeStatus(check.getOrNull()) }
            }
            SelectionContainer { Muted(host) }
            if (site.name !in siteBusy) sites[site.name]?.let { check ->
                val result = check.getOrNull()
                when {
                    result == null -> FailureText(networkFailure(check.exceptionOrNull()))
                    result.status !in 100..599 -> FailureText("无有效 HTTP 响应")
                    else -> Muted("HTTP ${result.status} · ${result.delay} ms")
                }
                result?.restriction?.let { Muted(it.explanation) }
            }
            FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                OutlinedButton({ model.checkSites(listOf(site)) }, enabled = !busy) { Text("检测此站点") }
                TextButton({ siteDetail = null; traceSite(site) }, enabled = !traceBusy) { Text("链路追踪") }
            }
        }
    }
    ruleTarget?.let { record ->
        QuickRuleSheet("连接详情", record.host, config, model, { ruleTarget = null }) {
            SelectionContainer { Text(record.endpoint, fontFamily = FontFamily.Monospace) }
            Text("实际分流 · ${record.action?.title ?: "未确认"}")
            record.destinationIP?.takeIf { it != record.host }?.let { Muted("目标 IP · $it") }
            record.owner?.let { Muted("来源应用 · $it") }
            if (record.dispatchOnly) Muted("Xray 已选择出口，未报告连接是否成功。")
            else Muted(listOf(time.format(java.util.Date(record.startedAt)), record.network.uppercase(),
                "↓ ${byteCount(record.download)}", "↑ ${byteCount(record.upload)}").joinToString(" · "))
            record.rule?.let { rule ->
                val source = when (rule.source) { "custom" -> "自定义规则"; "feed" -> "订阅规则"; else -> "命中规则" }
                Muted(listOf(source, rule.type, rule.value).filter(String::isNotBlank).joinToString(" · "))
                val customMatch = config.customRules.any { it.enabled && it.id == rule.customID && rule.matches(it.type, it.value) }
                val feedMatch = config.feeds.firstOrNull { it.id == rule.feedID }
                    ?.rules?.any { rule.matches(it.type, it.value) } == true
                if (customMatch || feedMatch) {
                    TextButton({
                        ruleTarget = null
                        locateRule(rule)
                    }) { Text("定位规则") }
                }
            } ?: Muted("当前内核未提供命中规则")
            if (record.chain.size > 1) Muted("策略链 · ${record.chain.joinToString(" → ")}")
            val exit = record.chain.lastOrNull() ?: record.route
            if (exit.isNotBlank()) Muted("出口 · $exit")
            record.error?.let { FailureText(LogPrivacy.redact(it)) }
            record.webTraceTarget?.let { target ->
                OutlinedButton({
                    ruleTarget = null
                    focus.clearFocus()
                    model.resetDomainTrace()
                    traceInput = target
                    tab = ProbeTab.HEALTH
                    scope.launch { pageState.scrollToItem(2) }
                }, enabled = !traceBusy) { Text("带入链路诊断") }
            }
        }
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun ConnectionCard(record: ConnectionRecord, time: String, details: () -> Unit) {
    val colors = MaterialTheme.colorScheme
    val actionColor = when (record.action) {
        RuleAction.DIRECT -> colors.secondary
        RuleAction.PROXY -> colors.primary
        RuleAction.REJECT -> colors.error
        null -> colors.onSurfaceVariant
    }
    val large = LocalDensity.current.fontScale > 1.25f
    val canOpen = record.host.isNotBlank()
    val link = if (canOpen) Modifier.clip(RoundedCornerShape(18.dp))
        .clickable(onClickLabel = "查看连接详情", role = Role.Button, onClick = details) else Modifier
    Panel(link) {
        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            val endpoint = (if (large) record.host else record.endpoint).ifEmpty { record.network.uppercase() }
            val address = if (large) endpoint.replace(".", ".\u200B").replace(":", ":\u200B") else endpoint
            Text(address, Modifier.weight(1f).clearAndSetSemantics { text = AnnotatedString(endpoint) },
                style = MaterialTheme.typography.bodyMedium, fontFamily = FontFamily.Monospace, fontWeight = FontWeight.Medium,
                maxLines = if (large) 3 else 1, overflow = if (large) TextOverflow.Ellipsis else TextOverflow.MiddleEllipsis)
            if (!large) Badge(record.action?.title ?: "未确认", actionColor)
            if (canOpen) Icon(Icons.AutoMirrored.Filled.KeyboardArrowRight, null,
                tint = colors.onSurfaceVariant, modifier = Modifier.size(18.dp))
        }
        FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp), itemVerticalAlignment = Alignment.CenterVertically) {
            if (large) Badge(record.action?.title ?: "未确认", actionColor)
            Muted(time)
            val transport = record.network.uppercase()
            if (large && record.port > 0) {
                Muted(if (transport.isBlank()) "端口 ${record.port}" else "$transport :${record.port}")
            } else if (transport.isNotBlank()) Muted(transport)
            if (record.endedAt != null && record.error == null) Muted("已结束")
            if (record.action == RuleAction.PROXY && record.route.isNotBlank()) Muted(record.route, maxLines = 2)
        }
        record.owner?.let { Muted(it) }
        if (record.error != null) FailureText(LogPrivacy.redact(record.error.orEmpty()))
        else if (!record.dispatchOnly && (record.download > 0 || record.upload > 0)) {
            val down = byteCount(record.download)
            val up = byteCount(record.upload)
            FlowRow(Modifier.clearAndSetSemantics { contentDescription = "下载 $down，上传 $up" },
                horizontalArrangement = Arrangement.spacedBy(16.dp), itemVerticalAlignment = Alignment.CenterVertically) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text("↓ ", color = colors.primary, style = MaterialTheme.typography.labelMedium)
                    Muted(down)
                }
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text("↑ ", color = colors.secondary, style = MaterialTheme.typography.labelMedium)
                    Muted(up)
                }
            }
        }
    }
}

@Composable
private fun QuickDomains(enabled: Boolean, choose: (String) -> Unit) {
    val domains = remember { listOf("openai.com", "google.com", "github.com") }
    val style = MaterialTheme.typography.labelLarge
    val density = LocalDensity.current
    val measurer = rememberTextMeasurer()
    val gap = 6.dp
    val widths = remember(style, density) {
        domains.map { name -> with(density) { measurer.measure(name, style, softWrap = false).size.width.toDp() + 34.dp } }
    }
    BoxWithConstraints(Modifier.fillMaxWidth()) {
        val visible = (domains.size downTo 1).firstOrNull { count ->
            val extra = if (count == domains.size) 0.dp else 48.dp + gap
            widths.take(count).fold(extra) { total, width -> total + width } + gap * (count - 1) <= maxWidth
        } ?: 0
        Row(horizontalArrangement = Arrangement.spacedBy(gap), verticalAlignment = Alignment.CenterVertically) {
            domains.take(visible).forEach { name ->
                AssistChip({ choose(name) }, { Text(name, style = style) }, enabled = enabled)
            }
            if (visible < domains.size) {
                var expanded by remember { mutableStateOf(false) }
                Box {
                    if (visible == 0) {
                        OutlinedButton({ expanded = true }, enabled = enabled) {
                            Text("常用域名")
                            Icon(Icons.Default.KeyboardArrowDown, null)
                        }
                    } else {
                        OutlinedIconButton({ expanded = true }, enabled = enabled) {
                            Icon(Icons.Default.KeyboardArrowDown, "更多常用域名")
                        }
                    }
                    DropdownMenu(expanded && enabled, { expanded = false }) {
                        domains.drop(visible).forEach { domain ->
                            DropdownMenuItem(text = { Text(domain) }, onClick = { expanded = false; choose(domain) })
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun DiagnosticAddressField(value: String, onValue: (String) -> Unit, label: String,
                                   preview: DiagnosticAddressPreview?, modifier: Modifier = Modifier, onSubmit: () -> Unit) {
    var editing by remember { mutableStateOf(false) }
    val masked = if (editing && LocalWindowInfo.current.isWindowFocused) null else preview?.display
    Field(masked ?: value, { if (it != masked) onValue(it) }, label,
        modifier.onFocusChanged { editing = it.isFocused }, keyboard = KeyboardType.Uri,
        wrapPreview = !editing && value.isNotBlank(), onSubmit = onSubmit)
}

@Composable
@OptIn(ExperimentalLayoutApi::class)
private fun DiagnosticAddressOptions(preview: DiagnosticAddressPreview?, onValue: (String) -> Unit) {
    if (preview == null) return
    val focus = LocalFocusManager.current
    val colors = MaterialTheme.colorScheme
    FlowRow(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween,
        itemVerticalAlignment = Alignment.CenterVertically) {
        Text(preview.hint, style = MaterialTheme.typography.bodySmall,
            color = if (preview.hasCredentials || preview.origin == null) colors.error else colors.onSurfaceVariant)
        TextButton({ focus.clearFocus(); onValue(preview.origin.orEmpty()) }) {
            Text(if (preview.origin == null) "清空" else "仅保留站点")
        }
    }
}

@Composable
private fun DomainTraceStages(trace: DomainTraceResult) {
    val dns = trace.dns
    val rule = trace.rule
    val route = trace.route
    val handshake = trace.handshake
    val layer = when (rule?.layer) {
        "custom" -> "自定义规则"
        "feed" -> "订阅规则"
        "bypass" -> "绕过规则"
        "fallback" -> "默认动作"
        "mode" -> "代理模式"
        else -> null
    }
    if (trace.domain.isNotBlank()) {
        Text(trace.domain, style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.SemiBold)
        Muted("${trace.engine.title} · ${trace.mode.title} · ${trace.totalMs} ms")
    }
    TraceStage("① DNS 解析", when {
        dns.error != null -> TraceState.FAILED
        dns.warning != null -> TraceState.NOTE
        else -> TraceState.PASSED
    }) {
        Muted((dns.ips + "${dns.latencyMs} ms").joinToString(" · "))
        dns.warning?.let { Muted(it) }
        dns.error?.let { FailureText(it) }
    }
    TraceStage("② 规则匹配", when {
        rule == null -> TraceState.SKIPPED
        trace.failedStage == "rule" -> TraceState.REJECTED
        rule.estimated -> TraceState.ESTIMATED
        else -> TraceState.PASSED
    }) {
        if (rule != null) Muted(listOfNotNull(rule.label, layer, rule.action.title, rule.target)
            .filter(String::isNotBlank).joinToString(" · "))
    }
    TraceStage("③ 策略链", when {
        route == null -> TraceState.SKIPPED
        trace.failedStage == "route" -> TraceState.FAILED
        route.warning != null -> TraceState.NOTE
        rule?.estimated == true -> TraceState.ESTIMATED
        else -> TraceState.PASSED
    }) {
        if (route != null && route.chain.isNotEmpty()) Muted(route.chain.joinToString(" → "))
        route?.warning?.let { Muted(it) }
    }
    TraceStage("④ 握手状态", when {
        handshake == null -> TraceState.SKIPPED
        handshake.error != null -> TraceState.FAILED
        else -> TraceState.PASSED
    }) {
        if (handshake != null) {
            if (handshake.status != null || handshake.latencyMs > 0) {
                Muted(listOfNotNull(if (handshake.viaLocalProxy) "经本地代理" else "直连",
                    handshake.status?.let { "HTTP $it" }, "${handshake.latencyMs} ms").joinToString(" · "))
            }
            handshake.error?.let { FailureText(it) }
        }
    }
}

private enum class TraceState(val label: String) {
    PASSED("通过"), ESTIMATED("推算"), NOTE("提示"), FAILED("失败"), REJECTED("已拦截"), SKIPPED("已跳过")
}

@Composable
private fun TraceStage(title: String, state: TraceState, content: @Composable ColumnScope.() -> Unit) {
    val colors = MaterialTheme.colorScheme
    val tone = when (state) {
        TraceState.PASSED -> colors.secondary
        TraceState.ESTIMATED, TraceState.NOTE -> colors.tertiary
        TraceState.FAILED, TraceState.REJECTED -> colors.error
        TraceState.SKIPPED -> colors.onSurfaceVariant
    }
    Surface(shape = Compact, color = colors.surfaceVariant) {
        Column(Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 9.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(5.dp)) {
                Text(title, Modifier.weight(1f), style = MaterialTheme.typography.titleSmall)
                Badge(state.label, tone)
            }
            content()
        }
    }
}

@Composable
private fun SiteTile(target: Diagnostics.Site, check: Result<ProbeResult>?, checking: Boolean, canCheck: Boolean,
                     onClick: () -> Unit, trace: () -> Unit, canTrace: Boolean, details: () -> Unit, modifier: Modifier) {
    val result = check?.getOrNull()
    Surface(modifier = modifier, shape = Compact, color = MaterialTheme.colorScheme.surface,
        border = BorderStroke(0.6.dp, MaterialTheme.colorScheme.outlineVariant)) {
        Column {
            Column(Modifier.fillMaxWidth().clickable(enabled = canCheck, role = Role.Button, onClickLabel = "检测站点", onClick = onClick)
                .padding(start = 10.dp, end = 10.dp, top = 11.dp, bottom = 4.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween,
                    verticalAlignment = Alignment.CenterVertically) {
                    SiteBrandIcon(target.name, Modifier.size(22.dp))
                    if (checking) {
                        CircularProgressIndicator(Modifier.size(15.dp), strokeWidth = 2.dp)
                    } else if (check != null) ProbeStatus(result)
                }
                Text(target.name, style = MaterialTheme.typography.labelLarge, maxLines = 1, overflow = TextOverflow.Ellipsis)
                when {
                    checking -> Muted("检测中…")
                    result != null -> ProbeDetail(result)
                    check != null -> FailureText(networkFailure(check.exceptionOrNull()))
                    else -> Muted("未检测")
                }
            }
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                TextButton(trace, enabled = canTrace, modifier = Modifier.weight(1f), contentPadding = PaddingValues(0.dp)) {
                    Text(if (LocalDensity.current.fontScale > 1.05f) "追踪" else "链路追踪",
                        Modifier.clearAndSetSemantics { contentDescription = "${target.name} 链路追踪" },
                        style = MaterialTheme.typography.labelSmall, maxLines = 1)
                }
                IconButton(details, modifier = Modifier.size(48.dp)) {
                    Icon(Icons.Default.MoreVert, "${target.name} 详情与快速分流", Modifier.size(20.dp))
                }
            }
        }
    }
}

@Composable
private fun ProbeStatus(result: ProbeResult?) {
    val colors = MaterialTheme.colorScheme
    val (label, tone) = when (result.siteOutcome) {
        SiteOutcome.PASSED -> "通过" to colors.secondary
        SiteOutcome.RESTRICTED -> "受限" to colors.tertiary
        SiteOutcome.FAILED -> "失败" to colors.error
    }
    Text(label, color = tone, style = MaterialTheme.typography.labelSmall)
}

@Composable
private fun ProbeDetail(result: ProbeResult) {
    when {
        result.status !in 100..599 -> FailureText("无有效 HTTP 响应")
        result.siteOutcome == SiteOutcome.FAILED -> FailureText("HTTP ${result.status}")
        result.siteOutcome == SiteOutcome.RESTRICTED -> Text(result.restriction?.label ?: "HTTP ${result.status}", style = MaterialTheme.typography.bodySmall,
            color = MaterialTheme.colorScheme.tertiary)
        else -> Latency(result.delay)
    }
}

private fun networkFailure(error: Throwable?): String = when (error) {
    is UnknownHostException -> "域名解析失败"
    is SocketTimeoutException -> "请求超时"
    is SSLException -> "TLS 连接失败"
    is ConnectException -> "无法建立连接"
    else -> "连接失败"
}

@Composable
private fun FailureText(reason: String) {
    Text(reason, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.error,
        maxLines = 2, overflow = TextOverflow.Ellipsis)
}

@Composable
internal fun SiteBrandIcon(name: String, modifier: Modifier) {
    val primary = MaterialTheme.colorScheme.onSurface
    val surface = MaterialTheme.colorScheme.surface
    Canvas(modifier) {
        val u = size.minDimension / 24
        fun pt(x: Float, y: Float) = Offset(x * u, y * u)
        fun poly(vararg coordinates: Float): Path = Path().apply {
            moveTo(coordinates[0] * u, coordinates[1] * u)
            for (i in 2 until coordinates.size step 2) lineTo(coordinates[i] * u, coordinates[i + 1] * u)
            close()
        }
        when (name) {
            "Google" -> {
                val colors = listOf(Color(0xFF4285F4), Color(0xFF34A853), Color(0xFFFBBC05), Color(0xFFEA4335))
                listOf(3f to 60f, 63f to 75f, 138f to 67f, 205f to 102f).forEachIndexed { index, (start, sweep) ->
                    drawArc(colors[index], start, sweep, false, pt(3f, 3f), Size(18*u, 18*u), style = Stroke(4*u))
                }
                drawLine(colors[0], pt(12f, 12f), pt(23f, 12f), 4*u)
            }
            "YouTube" -> {
                drawRoundRect(Color(0xFFFF0033), pt(1f, 4f), Size(22*u, 16*u), CornerRadius(4*u))
                drawPath(poly(10f, 8f, 16f, 12f, 10f, 16f), Color.White)
            }
            "GitHub" -> {
                drawCircle(primary, 11*u, pt(12f, 12f))
                drawPath(poly(6f, 10f, 6f, 5f, 10f, 8f, 14f, 8f, 18f, 5f, 18f, 10f, 20f, 13f,
                    17f, 17f, 15f, 18f, 15f, 22f, 9f, 22f, 9f, 18f, 6f, 17f, 4f, 13f), surface)
                drawCircle(primary, .9f*u, pt(9f, 13f))
                drawCircle(primary, .9f*u, pt(15f, 13f))
            }
            "ChatGPT" -> {
                val color = Color(0xFF159273)
                repeat(6) { index ->
                    val theta = index * Math.PI / 3
                    val x = 12f + kotlin.math.cos(theta).toFloat() * 4.8f
                    val y = 12f + kotlin.math.sin(theta).toFloat() * 4.8f
                    drawArc(color, index * 60f - 80f, 245f, false, pt(x - 5f, y - 5f), Size(10*u, 10*u),
                        style = Stroke(1.7f*u, cap = StrokeCap.Round))
                }
            }
            "Claude" -> {
                repeat(12) { index ->
                    val theta = index * Math.PI / 6
                    val outer = if (index % 3 == 0) 10.9f else 9.4f
                    val x = kotlin.math.cos(theta).toFloat()
                    val y = kotlin.math.sin(theta).toFloat()
                    drawLine(Color(0xFFCC7655), pt(12f + x*2f, 12f + y*2f), pt(12f + x*outer, 12f + y*outer), 2*u, StrokeCap.Round)
                }
            }
            "Telegram" -> {
                drawCircle(Color(0xFF229ED9), 11*u, pt(12f, 12f))
                drawPath(poly(4f, 11f, 20f, 5f, 17f, 20f, 12f, 16f, 9f, 19f, 9f, 14f), Color.White)
                drawPath(poly(9f, 14f, 17f, 8f, 12f, 16f, 9f, 19f), Color(0xFFBFDEF3))
            }
            "X" -> {
                drawPath(poly(2f, 2f, 7.5f, 2f, 22f, 22f, 16.5f, 22f), primary, style = Stroke(1.5f*u))
                drawLine(primary, pt(3f, 22f), pt(21f, 2f), 2*u)
            }
            "Netflix" -> {
                drawPath(poly(6f, 2f, 10f, 2f, 10f, 21f, 6f, 22f), Color(0xFFB20710))
                drawPath(poly(14f, 2f, 18f, 2f, 18f, 22f, 14f, 21f), Color(0xFFB20710))
                drawPath(poly(6f, 2f, 10f, 2f, 18f, 22f, 14f, 21f), Color(0xFFE50914))
            }
            "Apple" -> {
                val fruit = Path().apply {
                    moveTo(12*u, 7*u); cubicTo(8*u, 3*u, 2*u, 6*u, 3*u, 13*u)
                    cubicTo(4*u, 18*u, 7*u, 23*u, 10*u, 21*u)
                    cubicTo(12*u, 20*u, 13*u, 20*u, 15*u, 21*u)
                    cubicTo(18*u, 22*u, 20*u, 18*u, 21*u, 15*u)
                    cubicTo(16*u, 13*u, 16*u, 8*u, 20*u, 7*u)
                    cubicTo(17*u, 4*u, 15*u, 4*u, 12*u, 7*u); close()
                }
                drawPath(fruit, primary)
                drawOval(primary, pt(12f, 0f), Size(5*u, 4*u))
            }
            else -> {
                drawCircle(primary, 9*u, pt(12f, 12f), style = Stroke(1.5f*u))
                drawLine(primary, pt(4f, 12f), pt(20f, 12f), 1.5f*u)
                drawOval(primary, pt(8f, 3f), Size(8*u, 18*u), style = Stroke(1.5f*u))
            }
        }
    }
}
