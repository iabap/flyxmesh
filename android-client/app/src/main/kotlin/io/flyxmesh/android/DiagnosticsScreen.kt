package io.flyxmesh.android

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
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

private enum class ProbeTab(val label: String) { HEALTH("当前出口体检"), MATRIX("多节点对比") }

@Composable
internal fun DiagnosticsScreen(config: AppConfig, model: FlyxViewModel, modifier: Modifier) {
    val exit by model.exit.collectAsState()
    val exitBusy by model.exitBusy.collectAsState()
    val sites by model.sites.collectAsState()
    val siteBusy by model.siteBusy.collectAsState()
    val matrix by model.matrix.collectAsState()
    val matrixBusy by model.matrixBusy.collectAsState()
    val records by FlyxState.connections.collectAsState()
    var tab by rememberSaveable { mutableStateOf(ProbeTab.HEALTH) }
    var custom by rememberSaveable { mutableStateOf("") }
    var url by rememberSaveable { mutableStateOf("") }
    var showIp by rememberSaveable { mutableStateOf(false) }
    var paused by rememberSaveable { mutableStateOf(false) }
    var hold by remember { mutableStateOf<List<ConnectionRecord>>(emptyList()) }
    var searching by rememberSaveable { mutableStateOf("") }
    var ruleTarget by rememberSaveable { mutableStateOf<String?>(null) }
    var selected by remember(config.activeFeedID, config.engine) { mutableStateOf(setOf<String>()) }
    val context = LocalContext.current
    val targets = Diagnostics.sites
    val matrixTargets = targets.filter { it.name in setOf("Google", "YouTube", "GitHub", "ChatGPT", "Claude", "Netflix") }

    Page(modifier) {
        item { PageTitle("检测") }
        item { Segments(ProbeTab.entries, tab, ProbeTab::label) { tab = it } }
        if (tab == ProbeTab.HEALTH) {
            item {
                Panel {
                    PanelHeader("出口信息") { TextButton(model::checkExit, enabled = !exitBusy) { Text(if (exitBusy) "查询中…" else "刷新") } }
                    val info = exit
                    if (info == null) Muted("查看代理出口 IP 与地理位置")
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
                        SiteTile(Diagnostics.Site("自定义", custom), sites["自定义"], "自定义" in sites, "自定义" in siteBusy,
                            { model.checkSites(listOf(Diagnostics.Site("自定义", custom))) }, Modifier.fillMaxWidth())
                    }
                }
            }
            items(targets.chunked(3)) { targetRow ->
                Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    targetRow.forEach { target ->
                        SiteTile(target, sites[target.name], target.name in sites, target.name in siteBusy,
                            { model.checkSites(listOf(target)) }, Modifier.weight(1f))
                    }
                }
            }
            item {
                Panel {
                    PanelHeader("实时连接") {
                        TextButton({
                            paused = !paused
                            if (paused) hold = records
                        }) { Text(if (paused) "恢复" else "暂停") }
                    }
                    Field(searching, { searching = it }, "搜索域名或路由")
                    if ((if (paused) hold else records).isEmpty()) Muted("当前没有连接记录")
                }
            }
            val list = (if (paused) hold else records).filter { it.host.contains(searching, true) || it.route.contains(searching, true) }
            items(list, key = { it.id }) { item ->
                Panel {
                    Text(item.host.ifEmpty { item.network.uppercase() }, fontWeight = FontWeight.Medium,
                        maxLines = 1, overflow = TextOverflow.Ellipsis)
                    Muted("${item.network.uppercase()}  ·  ${item.route}  ·  ↑ ${byteCount(item.upload)}  ↓ ${byteCount(item.download)}")
                    if (item.host.isNotBlank()) TextButton({ ruleTarget = item.host }) { Text("添加规则") }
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
                                        Latency(result[target.name]?.takeIf { it.reachable }?.delay ?: -1)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    ruleTarget?.let { host ->
        AlertDialog(onDismissRequest = { ruleTarget = null }, title = { Text("添加路由规则") }, text = {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text(host)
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
        }, confirmButton = { TextButton({ ruleTarget = null }) { Text("取消") } })
    }
}

@Composable
private fun SiteTile(target: Diagnostics.Site, result: ProbeResult?, tested: Boolean, checking: Boolean,
                     onClick: () -> Unit, modifier: Modifier) {
    Surface(onClick = onClick, modifier = modifier.heightIn(min = 89.dp), shape = Compact, color = MaterialTheme.colorScheme.surface) {
        Column(Modifier.padding(horizontal = 8.dp, vertical = 10.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            SiteBrandIcon(target.name, Modifier.size(22.dp))
            Text(target.name, style = MaterialTheme.typography.labelLarge, maxLines = 1, overflow = TextOverflow.Ellipsis)
            when {
                checking -> Muted("检测中…")
                result?.reachable == true -> Latency(result.delay)
                tested -> Muted(if (result == null) "连接失败" else "HTTP ${result.status}")
                else -> Muted("未检测")
            }
        }
    }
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
