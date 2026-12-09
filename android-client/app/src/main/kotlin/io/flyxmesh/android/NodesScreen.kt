package io.flyxmesh.android

import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.Check
import androidx.compose.material.icons.filled.KeyboardArrowDown
import androidx.compose.material.icons.filled.KeyboardArrowUp
import androidx.compose.material.icons.filled.MoreVert
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.journeyapps.barcodescanner.ScanContract
import com.journeyapps.barcodescanner.ScanOptions
import io.flyxmesh.android.core.*
import java.net.SocketTimeoutException

private enum class NodeFilter(val label: String) { ALL("全部"), OK("可用"), TIMEOUT("超时"), FAILED("失败") }

@OptIn(ExperimentalLayoutApi::class)
@Composable
internal fun NodesScreen(config: AppConfig, status: TunnelSnapshot, model: FlyxViewModel, modifier: Modifier) {
    var search by rememberSaveable(config.activeFeedID) { mutableStateOf("") }
    var filter by rememberSaveable(config.activeFeedID) { mutableStateOf(NodeFilter.ALL) }
    var sorted by rememberSaveable { mutableStateOf(false) }
    var addMenu by remember { mutableStateOf(false) }
    var editor by remember { mutableStateOf<ProxyProfile?>(null) }
    var linkSheet by rememberSaveable { mutableStateOf(false) }
    var delete by remember { mutableStateOf<ProxyProfile?>(null) }
    var editingFilter by rememberSaveable(config.activeFeedID) { mutableStateOf(false) }
    var openNodes by rememberSaveable { mutableStateOf(true) }
    val primaryName = config.primaryGroup?.name
    var expanded by remember(config.activeFeedID, config.engine, primaryName) { mutableStateOf(setOfNotNull(primaryName)) }
    val liveMembers = status.policyMembers.takeIf { status.matchesRunningConfig(config) }.orEmpty()
    val qrScan = rememberLauncherForActivityResult(ScanContract()) { result ->
        result.contents?.let { model.importLinks(it) {} }
    }
    val delays by model.delays.collectAsState()
    val testing by model.testing.collectAsState()
    val activeNodes = config.activeProfiles
    val lookup = activeNodes.distinctBy { it.name }.associateBy { it.name }
    val groups = config.activeGroups.associateBy { it.name }
    fun groupNodes(name: String, visited: Set<String> = emptySet()): List<ProxyProfile> {
        if (name in visited || visited.size >= 32) return emptyList()
        lookup[name]?.let { return listOf(it) }
        return groups[name]?.members.orEmpty().flatMap { groupNodes(it, visited + name) }.distinctBy { it.id }
    }
    fun show(name: String, node: ProxyProfile? = lookup[name]): Boolean {
        val delay = node?.id?.let(delays::get)
        return (search.isBlank() || name.contains(search, true) || node?.host?.contains(search, true) == true) &&
            when (filter) {
                NodeFilter.ALL -> true
                NodeFilter.OK -> delay?.isSuccess == true
                NodeFilter.TIMEOUT -> delay?.exceptionOrNull() is SocketTimeoutException
                NodeFilter.FAILED -> delay?.isFailure == true && delay.exceptionOrNull() !is SocketTimeoutException
            }
    }
    fun ordering(node: ProxyProfile?) = node?.id?.let(delays::get)?.getOrNull() ?: Int.MAX_VALUE
    val visible = activeNodes.filter { show(it.name, it) }.let { if (sorted) it.sortedBy(::ordering) else it }
    val groupList = config.activeGroups.filter { group ->
        (search.isBlank() && filter == NodeFilter.ALL) || (filter == NodeFilter.ALL && group.name.contains(search, true)) ||
            group.members.any { show(it) }
    }.sortedBy { it.name != primaryName }

    Page(modifier) {
        item {
            PageTitle("节点") {
                Box {
                    FilledTonalIconButton({ addMenu = true }) { Icon(Icons.Default.Add, "添加节点") }
                    DropdownMenu(addMenu, { addMenu = false }) {
                        DropdownMenuItem(text = { Text("添加 HTTPS 节点") }, onClick = {
                            addMenu = false; editor = ProxyProfile(host = "", port = 443)
                        })
                        DropdownMenuItem(text = { Text("粘贴分享链接") }, onClick = { addMenu = false; linkSheet = true })
                        DropdownMenuItem(text = { Text("扫描二维码") }, onClick = {
                            addMenu = false
                            qrScan.launch(ScanOptions().setDesiredBarcodeFormats(ScanOptions.QR_CODE)
                                .setPrompt("扫描节点二维码").setBeepEnabled(false))
                        })
                    }
                }
            }
        }
        item {
            Muted("当前来源 · ${config.activeFeed?.name ?: "手动节点"}", maxLines = 2)
            Field(search, { search = it }, "搜索节点或策略组")
            FlowRow(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                NodeFilter.entries.forEach { item ->
                    FilterChip(filter == item, { filter = item }, { Text(item.label) })
                }
            }
            FlowRow(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                FilterChip(config.interruptOnSwitch, { model.setInterruptOnSwitch(!config.interruptOnSwitch) },
                    { Text("切换时断开旧连接") })
                config.activeFeed?.let { feed ->
                    AssistChip({ editingFilter = true }, { Text("已过滤 ${config.filteredNodeCount(feed)} 个节点") })
                }
            }
            FlowRow(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp, Alignment.End)) {
                TextButton({ sorted = !sorted }) {
                    Text(if (sorted) "延迟 ↑" else "延迟排序")
                }
                TextButton({ model.test(visible) }, enabled = visible.any { it.id !in testing }) { Text("测速") }
            }
        }
        items(groupList, key = { "group:${it.name}" }) { group ->
            val filterExpanded = search.isNotBlank() || filter != NodeFilter.ALL
            val open = group.name in expanded || filterExpanded
            val current = config.selectedMember(group, liveMembers)
            val resolved = config.resolvedMember(group, liveMembers)
            val currentNode = resolved?.let(lookup::get)
            val eligible = groupNodes(group.name)
            Panel {
                GroupHeader(group, resolved ?: current, open, filterExpanded,
                    canTest = eligible.any { it.id !in testing }, groupTesting = eligible.any { it.id in testing },
                    toggle = { expanded = if (group.name in expanded) expanded - group.name else expanded + group.name },
                    test = { model.test(eligible) },
                    latency = { currentNode?.let { NodeLatency(delays[it.id], it.id in testing) } })
                AnimatedVisibility(open) {
                    val members = group.members.filter { show(it) || (filter == NodeFilter.ALL && search.isNotBlank() && group.name.contains(search, true)) }
                        .let { if (sorted) it.sortedBy { name -> ordering(lookup[name]) } else it }
                    Column(verticalArrangement = Arrangement.spacedBy(7.dp)) {
                        if (group.type == GroupKind.URLTEST || group.type == GroupKind.FALLBACK) {
                            FilterChip(config.groupSelections[group.name] == null, { model.selectGroup(group, null) }, { Text("自动选择") })
                        }
                        for (row in members.chunked(2)) Row(horizontalArrangement = Arrangement.spacedBy(7.dp)) {
                            row.forEach { member ->
                                val node = lookup[member]
                                NodeTile(member, member == current, node != null, node?.id?.let(delays::get), node?.id in testing,
                                    { model.selectGroup(group, member) }, node?.let { item -> { editor = item } }, Modifier.weight(1f))
                            }
                            if (row.size < 2) Spacer(Modifier.weight(1f))
                        }
                    }
                }
            }
        }
        item {
            Panel {
                SettingRow("全部节点", "${visible.size} / ${activeNodes.size}", { openNodes = !openNodes }) {
                    Text(if (openNodes) "收起" else "展开", style = MaterialTheme.typography.labelSmall)
                }
                if (openNodes && visible.isEmpty()) Muted(if (activeNodes.isEmpty()) "此来源没有当前内核支持的节点" else "未找到匹配的节点")
            }
        }
        if (openNodes) items(visible, key = { it.id }) { node ->
            NodeRow(node, node.id == config.activeProfile?.id, delays[node.id], node.id in testing,
                select = { model.update { it.copy(active = node.id) } }, test = { model.test(listOf(node)) },
                speed = { model.bandwidth(node) }, edit = { editor = node }, delete = { delete = node })
        }
    }
    config.activeFeed?.takeIf { editingFilter }?.let { feed ->
        NodeExclusionEditor(feed, { editingFilter = false }) { keywords ->
            model.saveNodeExclusions(feed.id, keywords)
            editingFilter = false
        }
    }
    editor?.let { profile ->
        NodeEditor(profile, onDismiss = { editor = null }, onSave = { updated ->
            model.saveNode(updated)
            if (profile.id.isBlank()) model.update { it.activateFeed(null) }
            editor = null
        })
    }
    if (linkSheet) {
        var links by rememberSaveable { mutableStateOf("") }
        val paste = rememberPaste()
        AlertDialog(onDismissRequest = { linkSheet = false }, title = { Text("粘贴分享链接") },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Field(links, { links = it }, "分享链接或 Base64", lines = 4)
                    TextButton({ paste()?.let { links = it } }) { Text("从剪贴板粘贴") }
                }
            },
            confirmButton = { Button({ model.importLinks(links) { linkSheet = false } }, enabled = links.isNotBlank()) { Text("导入") } },
            dismissButton = { TextButton({ linkSheet = false }) { Text("取消") } })
    }
    delete?.let { node ->
        AlertDialog(onDismissRequest = { delete = null }, title = { Text("删除节点？") }, text = { Text(node.name) },
            confirmButton = { TextButton({
                model.update { config -> config.copy(profiles = config.profiles.filterNot { it.id == node.id }).migrated() }
                delete = null
            }) { Text("删除") } }, dismissButton = { TextButton({ delete = null }) { Text("取消") } })
    }
}

@Composable
private fun GroupHeader(group: PolicyGroup, memberName: String?, expanded: Boolean, filterExpanded: Boolean,
                        canTest: Boolean, groupTesting: Boolean, toggle: () -> Unit, test: () -> Unit,
                        latency: @Composable () -> Unit) {
    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
        Row(
            Modifier.weight(1f).clip(Compact).heightIn(min = 48.dp)
                .clickable(enabled = !filterExpanded, role = Role.Button, onClickLabel = if (expanded) "收起" else "展开", onClick = toggle)
                .semantics { stateDescription = if (expanded) "已展开" else "已折叠" }
                .padding(end = 2.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(4.dp)
        ) {
            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(5.dp)) {
                    Text(group.name, Modifier.weight(1f, fill = false), style = MaterialTheme.typography.titleSmall,
                        fontWeight = FontWeight.SemiBold, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    Muted("${group.members.size} 个成员", maxLines = 1)
                }
                val member = when (memberName) {
                    "DIRECT" -> "直连"
                    "REJECT", "REJECT-DROP" -> "拒绝"
                    null -> if (group.type == GroupKind.SELECTOR) "未选择" else "自动选择"
                    else -> CountryFlag.labeledName(memberName)
                }
                Muted(
                    if (group.type == GroupKind.SELECTOR || memberName == null) member else "$member · ${group.type.title}",
                    maxLines = 1
                )
            }
            latency()
            if (!filterExpanded) {
                Icon(if (expanded) Icons.Default.KeyboardArrowUp else Icons.Default.KeyboardArrowDown, contentDescription = null)
            }
        }
        IconButton(test, modifier = Modifier.size(48.dp).semantics {
            contentDescription = "测试 ${group.name} 延迟"
            if (groupTesting) stateDescription = "测速中"
        }, enabled = canTest) {
            if (groupTesting) {
                CircularProgressIndicator(Modifier.size(20.dp), strokeWidth = 2.dp)
            } else {
                LatencyTestIcon()
            }
        }
    }
}

@Composable
private fun LatencyTestIcon() {
    val color = LocalContentColor.current
    Canvas(Modifier.size(24.dp)) {
        val unit = size.width / 24f
        val strokeWidth = 2 * unit
        drawArc(
            color = color, startAngle = 145f, sweepAngle = 250f, useCenter = false,
            topLeft = Offset(3 * unit, 4 * unit), size = Size(18 * unit, 18 * unit),
            style = Stroke(strokeWidth, cap = StrokeCap.Round)
        )
        drawLine(color, Offset(12 * unit, 13 * unit), Offset(16 * unit, 9 * unit), strokeWidth, StrokeCap.Round)
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun NodeTile(name: String, selected: Boolean, testable: Boolean, delay: Result<Int>?, testing: Boolean,
                     select: () -> Unit, edit: (() -> Unit)?, modifier: Modifier) {
    val colors = MaterialTheme.colorScheme
    Column(modifier.clip(Compact).background(if (selected) colors.primaryContainer else colors.surfaceContainer).heightIn(min = 48.dp)
        .combinedClickable(role = Role.Button, onClick = select, onLongClick = edit).semantics { this.selected = selected }
        .padding(horizontal = 8.dp, vertical = 7.dp),
        verticalArrangement = Arrangement.spacedBy(4.dp)) {
        Text(CountryFlag.labeledName(name), maxLines = 2, overflow = TextOverflow.Ellipsis,
            style = MaterialTheme.typography.bodySmall, fontWeight = FontWeight.Medium)
        if (testable || selected) {
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                if (testable) NodeLatency(delay, testing)
                if (selected) {
                    Spacer(Modifier.weight(1f))
                    Icon(Icons.Default.Check, contentDescription = null, modifier = Modifier.size(16.dp), tint = colors.primary)
                }
            }
        }
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun NodeRow(node: ProxyProfile, selected: Boolean, delay: Result<Int>?, testing: Boolean, select: () -> Unit,
                    test: () -> Unit, speed: () -> Unit, edit: () -> Unit, delete: () -> Unit) {
    var menu by remember { mutableStateOf(false) }
    val colors = MaterialTheme.colorScheme
    Row(Modifier.fillMaxWidth().clip(Compact).background(if (selected) colors.primaryContainer else colors.surface)
        .combinedClickable(role = Role.Button, onClick = select, onLongClick = { menu = true }).semantics { this.selected = selected }
        .padding(start = 12.dp, end = 3.dp, top = 4.dp, bottom = 4.dp),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
        Text(CountryFlag.flag(node.name), style = MaterialTheme.typography.titleLarge)
        Column(Modifier.weight(1f).padding(start = 3.dp)) {
            Text(CountryFlag.unflaggedName(node.name), maxLines = 1, overflow = TextOverflow.Ellipsis, fontWeight = FontWeight.SemiBold)
            Muted("${node.protocolName.uppercase()}  ·  ${node.host}:${node.port}", maxLines = 1)
        }
        if (selected) Icon(Icons.Default.Check, contentDescription = null, modifier = Modifier.size(16.dp), tint = colors.primary)
        NodeLatency(delay, testing)
        Box {
            IconButton({ menu = true }, Modifier.size(44.dp)) { Icon(Icons.Default.MoreVert, "节点操作") }
            DropdownMenu(menu, { menu = false }) {
                DropdownMenuItem(text = { Text("测试延迟") }, onClick = { menu = false; test() })
                DropdownMenuItem(text = { Text("带宽测试") }, onClick = { menu = false; speed() })
                DropdownMenuItem(text = { Text("编辑") }, onClick = { menu = false; edit() })
                DropdownMenuItem(text = { Text("删除") }, onClick = { menu = false; delete() })
            }
        }
    }
}

@Composable
private fun NodeEditor(profile: ProxyProfile, onDismiss: () -> Unit, onSave: (ProxyProfile) -> Unit) {
    var name by rememberSaveable { mutableStateOf(profile.name) }
    var host by rememberSaveable { mutableStateOf(profile.host) }
    var port by rememberSaveable { mutableStateOf(profile.port.toString()) }
    var sni by rememberSaveable { mutableStateOf(profile.sni) }
    var ip by rememberSaveable { mutableStateOf(profile.upstreamIP) }
    var user by rememberSaveable { mutableStateOf(profile.username) }
    var pass by rememberSaveable { mutableStateOf(profile.password) }
    var insecure by rememberSaveable { mutableStateOf(profile.insecure) }
    var error by rememberSaveable { mutableStateOf<String?>(null) }
    val basic = profile.protocolName in ProxyProfile.simpleProtocols
    AlertDialog(onDismissRequest = onDismiss, title = { Text(if (profile.id.isBlank()) "添加 HTTPS 节点" else "编辑节点") },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(7.dp)) {
                Field(name, { name = it }, "节点名称")
                Field(host, { host = it }, "服务器地址", keyboard = KeyboardType.Uri)
                Field(port, { port = it }, "端口", keyboard = KeyboardType.Number)
                Field(sni, { sni = it }, "SNI")
                Field(ip, { ip = it }, "上游 IP（可选）")
                if (basic) {
                    Field(user, { user = it }, "用户名")
                    Field(pass, { pass = it }, "密码", secret = true)
                }
                SettingRow("跳过 TLS 证书验证") { Switch(insecure, { insecure = it }) }
                error?.let { Text(it, color = MaterialTheme.colorScheme.error) }
            }
        },
        confirmButton = {
            Button({
                runCatching { profile.copy(name = name, host = host, port = port.toIntOrNull() ?: 0,
                    sni = sni, upstreamIP = ip, username = user, password = pass, insecure = insecure).normalized() }
                    .onSuccess(onSave).onFailure { error = it.localizedMessage }
            }) { Text("保存") }
        },
        dismissButton = { TextButton(onDismiss) { Text("取消") } })
}
