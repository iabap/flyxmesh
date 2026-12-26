package io.flyxmesh.android

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import io.flyxmesh.android.core.*
import kotlinx.coroutines.launch
import java.net.ConnectException
import java.net.SocketTimeoutException
import java.net.UnknownHostException
import javax.net.ssl.SSLException

private enum class ProbeTab(val label: String) { HEALTH("出口体检"), CONNECTIONS("最近连接"), MATRIX("多节点对比") }
private enum class ConnectionFilter(val label: String) { ALL("全部"), DIRECT("直连"), PROXY("代理"), REJECT("拦截"), ACTIVE("活跃"), FAILED("失败") }

@OptIn(ExperimentalLayoutApi::class)
@Composable
internal fun DiagnosticsScreen(config: AppConfig, model: FlyxViewModel, locateRule: (ConnectionRule) -> Unit, modifier: Modifier) {
    val exit by model.exit.collectAsState()
    val exitFailure by model.exitFailure.collectAsState()
    val exitBusy by model.exitBusy.collectAsState()
    val sites by model.sites.collectAsState()
    val siteBusy by model.siteBusy.collectAsState()
    val trace by model.domainTrace.collectAsState()
    val traceBusy by model.domainTraceBusy.collectAsState()
    val matrix by model.matrix.collectAsState()
    val matrixBusy by model.matrixBusy.collectAsState()
    val records by FlyxState.connections.collectAsState()
    var tab by rememberSaveable { mutableStateOf(ProbeTab.HEALTH) }
    var custom by rememberSaveable { mutableStateOf("") }
    var url by rememberSaveable { mutableStateOf("") }
    var traceInput by rememberSaveable { mutableStateOf("") }
    val pageState = rememberLazyListState()
    val scope = rememberCoroutineScope()
    var showIp by remember(exit?.ip) { mutableStateOf(false) }
    var paused by remember(config.engine, config.activeFeedID) { mutableStateOf(false) }
    var hold by remember(config.engine, config.activeFeedID) { mutableStateOf<List<ConnectionRecord>>(emptyList()) }
    var since by rememberSaveable { mutableStateOf<Long?>(null) }
    var searching by rememberSaveable { mutableStateOf("") }
    var connectionFilter by rememberSaveable(config.engine) { mutableStateOf(ConnectionFilter.ALL) }
    var ruleTarget by remember { mutableStateOf<ConnectionRecord?>(null) }
    var selected by remember(config.activeFeedID, config.engine) { mutableStateOf(setOf<String>()) }
    val context = LocalContext.current
    val targets = Diagnostics.sites
    val matrixTargets = targets.filter { it.name in setOf("Google", "YouTube", "GitHub", "ChatGPT", "Claude", "Netflix") }
    val time = remember { java.text.SimpleDateFormat("HH:mm:ss", java.util.Locale.getDefault()) }
    val query = searching.trim()
    val connectionRecords = (if (paused) hold else records).filter {
        it.startedAt >= (since ?: 0L) && it.matchesDestination(query)
    }
    fun matches(filter: ConnectionFilter, record: ConnectionRecord) = when (filter) {
        ConnectionFilter.ALL -> true
        ConnectionFilter.DIRECT -> record.action == RuleAction.DIRECT
        ConnectionFilter.PROXY -> record.action == RuleAction.PROXY
        ConnectionFilter.REJECT -> record.action == RuleAction.REJECT
        ConnectionFilter.ACTIVE -> !record.dispatchOnly && record.endedAt == null && record.error == null
        ConnectionFilter.FAILED -> record.error != null
    }
    val visibleConnections = connectionRecords.filter { matches(connectionFilter, it) }
    fun traceSite(site: Diagnostics.Site) {
        traceInput = site.url
        model.traceDomain(site.url)
        scope.launch { pageState.animateScrollToItem(2) }
    }

    Page(modifier, pageState) {
        item { PageTitle("检测") }
        item {
            Segments(ProbeTab.entries, tab, ProbeTab::label) { next ->
                if (next != ProbeTab.HEALTH) showIp = false
                tab = next
            }
        }
        if (tab == ProbeTab.HEALTH) {
            item {
                Panel {
                    PanelHeader("域名链路诊断")
                    Field(traceInput, { traceInput = it }, "域名或 URL", keyboard = KeyboardType.Uri)
                    FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        listOf("openai.com", "google.com", "github.com").forEach { domain ->
                            AssistChip({ traceInput = domain }, { Text(domain) })
                        }
                    }
                    Button({ model.traceDomain(traceInput) }, enabled = traceInput.isNotBlank() && !traceBusy) {
                        Text(if (traceBusy) "诊断中…" else "开始诊断")
                    }
                    trace?.let { DomainTraceStages(it) }
                }
            }
            item {
                Panel {
                    PanelHeader("出口信息") { TextButton(model::checkExit, enabled = !exitBusy) { Text(if (exitBusy) "查询中…" else "刷新") } }
                    val info = exit
                    exitFailure?.let {
                        FailureText(listOfNotNull(networkFailure(it), "仍显示上次查询结果".takeIf { info != null }).joinToString(" · "))
                    }
                    if (info == null) {
                        if (exitFailure == null) Muted("查看代理出口 IP 与地理位置")
                    }
                    else {
                        Row(verticalAlignment = Alignment.CenterVertically) {
                            Text(if (showIp) info.ip else if (':' in info.ip) "••••:••••:••••" else "•••.•••.•••.•••",
                                Modifier.weight(1f), fontFamily = FontFamily.Monospace, maxLines = 1, overflow = TextOverflow.Ellipsis)
                            TextButton({ showIp = !showIp }) { Text(if (showIp) "隐藏 IP" else "显示 IP") }
                            TextButton({ context.copyText("出口 IP", info.ip); model.notify("已复制 IP") }) { Text("复制") }
                        }
                        Muted(listOfNotNull(CountryFlag.flagForCountryCode(info.countryCode),
                            info.country.takeIf(String::isNotBlank), info.city.takeIf(String::isNotBlank)).joinToString("  "))
                        if (info.isp.isNotBlank() || info.asn.isNotBlank()) Muted(listOf(info.isp, info.asn).filter(String::isNotBlank).joinToString("  ·  "))
                    }
                }
            }
            item {
                Panel {
                    PanelHeader("站点连通性") { TextButton({ model.checkSites(targets) }, enabled = siteBusy.isEmpty()) { Text("全部检测") } }
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
                        Field(url, { url = it }, "自定义检测 URL", Modifier.weight(1f), KeyboardType.Uri)
                        FilledTonalButton({
                            runCatching { subscriptionURI(url).toASCIIString() }
                                .onSuccess {
                                    custom = it
                                    model.checkSites(listOf(Diagnostics.Site("自定义", it)))
                                }.onFailure { model.notify("请输入有效的 HTTP(S) 地址") }
                        }, enabled = url.isNotBlank() && "自定义" !in siteBusy) { Text("检测") }
                    }
                    if (custom.isNotBlank()) {
                        val site = Diagnostics.Site("自定义", custom)
                        SiteTile(site, sites[site.name], site.name in siteBusy,
                            { model.checkSites(listOf(site)) }, { traceSite(site) }, !traceBusy, Modifier.fillMaxWidth())
                    }
                }
            }
            items(targets.chunked(3)) { targetRow ->
                Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    targetRow.forEach { target ->
                        SiteTile(target, sites[target.name], target.name in siteBusy,
                            { model.checkSites(listOf(target)) }, { traceSite(target) }, !traceBusy, Modifier.weight(1f))
                    }
                }
            }
        } else if (tab == ProbeTab.CONNECTIONS) {
            item {
                Panel {
                    PanelHeader("连接记录") {
                        TextButton({
                            paused = !paused
                            if (paused) hold = records
                        }) { Text(if (paused) "恢复" else "暂停") }
                    }
                    Row(Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                        TextButton({
                            if (since == null) {
                                paused = false
                                since = System.currentTimeMillis()
                                connectionFilter = ConnectionFilter.ALL
                            } else since = null
                        }) { Text(since?.let { "${time.format(java.util.Date(it))} 起 · 重置" } ?: "从现在看") }
                        listOf("淘宝", "饿了么").forEach { name ->
                            FilterChip(searching == name, {
                                searching = if (searching == name) "" else name
                                connectionFilter = ConnectionFilter.ALL
                            }, { Text(name) })
                        }
                    }
                    Muted("切到目标应用操作后返回。仅系统确认时显示来源应用，域名筛选可能包含其他应用。")
                    Field(searching, { searching = it }, "搜索应用、域名、IP、出口或规则")
                    Row(Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                        ConnectionFilter.entries.forEach { filter ->
                            if (filter == ConnectionFilter.ACTIVE && config.engine == ProxyEngine.XRAY) return@forEach
                            val count = connectionRecords.count { matches(filter, it) }
                            FilterChip(connectionFilter == filter, { connectionFilter = filter }, { Text("${filter.label} $count") })
                        }
                    }
                    if (visibleConnections.isEmpty()) Muted(when {
                        query.isNotEmpty() && connectionRecords.isNotEmpty() -> "未找到匹配的连接"
                        connectionFilter == ConnectionFilter.FAILED && config.engine != ProxyEngine.HTTPS -> "当前内核未提供失败记录"
                        connectionFilter == ConnectionFilter.FAILED -> "当前没有失败记录"
                        connectionFilter == ConnectionFilter.ACTIVE -> "当前没有活跃连接"
                        else -> "当前没有连接记录"
                    })
                }
            }
            items(visibleConnections, key = { it.id }) { item ->
                Panel {
                    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(3.dp)) {
                            Text(item.endpoint.ifEmpty { item.network.uppercase() }, fontWeight = FontWeight.Medium,
                                maxLines = 1, overflow = TextOverflow.Ellipsis)
                            Text(listOfNotNull(item.action?.title ?: "未确认", time.format(java.util.Date(item.startedAt)), item.network.uppercase(),
                                item.route.takeIf { item.action == RuleAction.PROXY },
                                "已结束".takeIf { item.endedAt != null && item.error == null }).joinToString(" · "),
                                color = MaterialTheme.colorScheme.primary, maxLines = 2, overflow = TextOverflow.Ellipsis)
                            item.owner?.let { Muted(it) }
                            if (item.error != null) FailureText(item.error.orEmpty())
                            else if (!item.dispatchOnly) Muted("↑ ${byteCount(item.upload)}  ↓ ${byteCount(item.download)}")
                        }
                        if (item.host.isNotBlank()) TextButton({ ruleTarget = item }) { Text("详情") }
                    }
                }
            }
        } else {
            val active = config.activeProfiles
            item {
                Panel {
                    PanelHeader("选择节点") { TextButton({ selected = active.take(8).map { it.id }.toSet() }) { Text("选择前 8 个") } }
                    Muted("选择节点以比较固定站点的响应时间")
                    Button({ model.compare(active.filter { it.id in selected }, matrixTargets) },
                        enabled = selected.isNotEmpty() && !matrixBusy) { Text(if (matrixBusy) "正在对比…" else "开始对比") }
                }
            }
            items(active, key = { it.id }) { node ->
                Panel {
                    SettingRow(CountryFlag.labeledName(node.name), node.protocolName.uppercase()) {
                        Checkbox(node.id in selected, { value ->
                            if (value && selected.size >= 8) model.notify("最多选择 8 个节点")
                            else selected = if (value) selected + node.id else selected - node.id
                        })
                    }
                    val result = matrix[node.id]
                    if (result != null) {
                        matrixTargets.chunked(3).forEach { chunk ->
                            Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(7.dp)) {
                                chunk.forEach { target ->
                                    Column(Modifier.weight(1f)) {
                                        Muted(target.name)
                                        val probe = result[target.name]
                                        if (probe == null) FailureText("连接失败") else ProbeDetail(probe)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    ruleTarget?.let { record ->
        val host = record.host
        AlertDialog(onDismissRequest = { ruleTarget = null }, title = { Text("连接详情") }, text = {
            Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text(record.endpoint)
                Text("实际分流 · ${record.action?.title ?: "未确认"}")
                record.destinationIP?.takeIf { it != host }?.let { Muted("目标 IP · $it") }
                record.owner?.let { Muted("来源应用 · $it") }
                if (record.dispatchOnly) Muted("Xray 已选择出口，未报告连接是否成功。")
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
                record.error?.let { FailureText(it) }
                Text("快速分流", fontWeight = FontWeight.SemiBold)
                RuleAction.entries.forEach { action ->
                    SettingRow(action.title, onClick = {
                        val rule = runCatching {
                            CustomRule(ProxyProfile.newID(), if (IPPrefix.parse(host) == null) RuleType.DOMAIN else RuleType.IP_CIDR,
                                host, action, enabled = true).normalized()
                        }.getOrNull()
                        if (rule == null) model.notify("无法为此地址创建规则")
                        else {
                            model.update { it.copy(customRules = listOf(rule) + it.customRules.filterNot { old ->
                                old.type == rule.type && old.value == rule.value
                            }) }
                            ruleTarget = null
                        }
                    })
                }
            }
        }, confirmButton = { TextButton({ ruleTarget = null }) { Text("关闭") } })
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
        Muted("${trace.domain} · ${trace.engine.title} · ${trace.mode.title} · ${trace.totalMs} ms", maxLines = 2)
    }
    TraceStage("① DNS 解析", "${dns.latencyMs} ms") {
        if (dns.ips.isNotEmpty()) Muted(dns.ips.joinToString(" · "), maxLines = 4)
        dns.warning?.let { Muted(it, maxLines = 3) }
        dns.error?.let { FailureText(it) }
    }
    TraceStage("② 规则匹配", listOfNotNull(layer, "依据配置推算".takeIf { rule?.estimated == true }).joinToString(" · ").ifBlank { null }) {
        if (rule == null) Muted("已跳过")
        else {
            Muted(listOfNotNull(rule.label, rule.action.title, rule.target).joinToString(" · "), maxLines = 3)
            if (trace.failedStage == "rule") FailureText("规则已拒绝连接")
        }
    }
    TraceStage("③ 策略链", "依据配置推算".takeIf { rule?.estimated == true }) {
        if (route == null) Muted("已跳过")
        else {
            if (route.chain.isNotEmpty()) Muted(route.chain.joinToString(" → "), maxLines = 5)
            route.warning?.let { Muted(it, maxLines = 3) }
        }
    }
    TraceStage("④ 握手状态", handshake?.let { "${it.latencyMs} ms" }) {
        if (handshake == null) Muted("已跳过")
        else {
            if (handshake.status != null) Muted("HTTP ${handshake.status}")
            if (trace.ok) Muted(if (handshake.viaLocalProxy) "经本地代理" else "直连")
            handshake.error?.let { FailureText(it) }
        }
    }
}

@Composable
private fun TraceStage(title: String, detail: String? = null, content: @Composable ColumnScope.() -> Unit) {
    HorizontalDivider(color = MaterialTheme.colorScheme.outlineVariant)
    Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
        Text(listOfNotNull(title, detail).joinToString(" · "), style = MaterialTheme.typography.titleSmall)
        content()
    }
}

@Composable
private fun SiteTile(target: Diagnostics.Site, check: Result<ProbeResult>?, checking: Boolean,
                     onClick: () -> Unit, trace: () -> Unit, canTrace: Boolean, modifier: Modifier) {
    Surface(modifier = modifier.heightIn(min = 89.dp),
        shape = Compact, color = MaterialTheme.colorScheme.surface) {
        Column {
            Column(Modifier.fillMaxWidth().clickable(enabled = !checking, onClickLabel = "检测站点", onClick = onClick)
                .padding(horizontal = 8.dp, vertical = 10.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                SiteBrandIcon(target.name, Modifier.size(22.dp))
                Text(target.name, style = MaterialTheme.typography.labelLarge, maxLines = 1, overflow = TextOverflow.Ellipsis)
                val result = check?.getOrNull()
                when {
                    checking -> Muted("检测中…")
                    result != null -> ProbeDetail(result)
                    check != null -> FailureText(networkFailure(check.exceptionOrNull()))
                    else -> Muted("未检测")
                }
            }
            TextButton(trace, enabled = canTrace, contentPadding = PaddingValues(horizontal = 8.dp)) {
                Text("链路追踪", style = MaterialTheme.typography.labelSmall, maxLines = 1)
            }
        }
    }
}

@Composable
private fun ProbeDetail(result: ProbeResult) {
    when {
        result.status !in 100..599 -> FailureText("无有效 HTTP 响应")
        !result.reachable -> FailureText("HTTP ${result.status}")
        result.status >= 400 -> Muted("HTTP ${result.status}", maxLines = 1)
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
