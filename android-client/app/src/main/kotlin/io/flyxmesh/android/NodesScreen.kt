package io.flyxmesh.android

import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.animateContentSize
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.MoreVert
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.journeyapps.barcodescanner.ScanContract
import com.journeyapps.barcodescanner.ScanOptions
import io.flyxmesh.android.core.*

private enum class NodeFilter(val label: String) { ALL("全部"), OK("可用"), TIMEOUT("超时") }

@Composable
internal fun NodesScreen(config: AppConfig, status: TunnelSnapshot, model: FlyxViewModel, modifier: Modifier) {
    var search by rememberSaveable { mutableStateOf("") }
    var filter by rememberSaveable { mutableStateOf(NodeFilter.ALL) }
    var sorted by rememberSaveable { mutableStateOf(false) }
    var addMenu by remember { mutableStateOf(false) }
    var editor by remember { mutableStateOf<ProxyProfile?>(null) }
    var linkSheet by rememberSaveable { mutableStateOf(false) }
    var delete by remember { mutableStateOf<ProxyProfile?>(null) }
    var openNodes by rememberSaveable { mutableStateOf(true) }
    var expanded by remember(config.activeFeedID) { mutableStateOf(setOf<String>()) }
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
            when (filter) { NodeFilter.ALL -> true; NodeFilter.OK -> delay != null && delay > 0; NodeFilter.TIMEOUT -> delay != null && delay < 0 }
    }
    fun ordering(node: ProxyProfile?) = node?.id?.let(delays::get)?.takeIf { it > 0 } ?: Int.MAX_VALUE
    val visible = activeNodes.filter { show(it.name, it) }.let { if (sorted) it.sortedBy(::ordering) else it }
    val groupList = config.activeGroups.filter { group ->
        (search.isBlank() && filter == NodeFilter.ALL) || (filter == NodeFilter.ALL && group.name.contains(search, true)) ||
            group.members.any { show(it) }
    }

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
            LazyRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                item {
                    val manualActive = config.activeFeedID == null
                    FilterChip(manualActive, { model.update { it.activateFeed(null) } }, {
                        Text(if (manualActive) "● 手动节点" else "手动节点")
                    })
                }
                items(config.feeds, key = { it.id }) { feed ->
                    val feedActive = config.activeFeedID == feed.id
                    FilterChip(feedActive, { model.update { it.activateFeed(feed.id) } }, {
                        Text(if (feedActive) "● ${feed.name}" else feed.name,
                            maxLines = 1, overflow = TextOverflow.Ellipsis, modifier = Modifier.widthIn(max = 160.dp))
                    })
                }
            }
        }
        item {
            Field(search, { search = it }, "搜索节点或策略组")
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(5.dp)) {
                NodeFilter.entries.forEach { item ->
                    FilterChip(filter == item, { filter = item }, { Text(item.label) })
                }
                Spacer(Modifier.weight(1f))
                TextButton({ sorted = !sorted }, contentPadding = PaddingValues(horizontal = 4.dp)) {
                    Text(if (sorted) "延迟 ↑" else "延迟排序", maxLines = 1)
                }
                TextButton({ model.test(visible.ifEmpty { activeNodes }) }, enabled = activeNodes.isNotEmpty(),
                    contentPadding = PaddingValues(horizontal = 3.dp)) { Text("测速", maxLines = 1) }
            }
        }
        items(groupList, key = { "group:${it.name}" }) { group ->
            val open = group.name in expanded || search.isNotBlank()
            val current = config.selectedMember(group, status.policyMembers.takeIf { status.state == TunnelState.RUNNING }.orEmpty())
            val currentNode = current?.let(lookup::get)
            val eligible = groupNodes(group.name)
            Panel(Modifier.animateContentSize()) {
                SettingRow(
                    (when (group.type) { GroupKind.SELECTOR -> "◈"; GroupKind.URLTEST -> "↯"; GroupKind.FALLBACK -> "⇆"; GroupKind.DIRECT -> "◎" }) +
                        "  ${group.name}",
                    current?.let(CountryFlag::labeledName) ?: "自动选择",
                    { expanded = if (group.name in expanded) expanded - group.name else expanded + group.name }
                ) {
                    currentNode?.let { Latency(delays[it.id], it.id in testing); Spacer(Modifier.width(7.dp)) }
                    if (group.type != GroupKind.SELECTOR) Badge(group.type.title)
                }
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Muted("${group.members.size} 个成员", Modifier.weight(1f))
                    TextButton({ model.test(eligible) }, enabled = eligible.isNotEmpty()) { Text("组内测速") }
                }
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
                                NodeTile(member, member == current, node?.id?.let(delays::get), node?.id in testing,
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

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun NodeTile(name: String, selected: Boolean, delay: Int?, testing: Boolean,
                     select: () -> Unit, edit: (() -> Unit)?, modifier: Modifier) {
    val colors = MaterialTheme.colorScheme
    Column(modifier.clip(Compact).background(if (selected) colors.primaryContainer else colors.surfaceContainer)
        .combinedClickable(onClick = select, onLongClick = edit).padding(horizontal = 8.dp, vertical = 9.dp),
        verticalArrangement = Arrangement.spacedBy(4.dp)) {
        Text(CountryFlag.labeledName(name), maxLines = 1, overflow = TextOverflow.Ellipsis,
            style = MaterialTheme.typography.bodySmall, fontWeight = if (selected) FontWeight.Bold else FontWeight.Medium)
        Latency(delay, testing)
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun NodeRow(node: ProxyProfile, selected: Boolean, delay: Int?, testing: Boolean, select: () -> Unit,
                    test: () -> Unit, speed: () -> Unit, edit: () -> Unit, delete: () -> Unit) {
    var menu by remember { mutableStateOf(false) }
    val colors = MaterialTheme.colorScheme
    Row(Modifier.fillMaxWidth().clip(Compact).background(if (selected) colors.primaryContainer else colors.surface)
        .combinedClickable(onClick = select, onLongClick = { menu = true }).padding(start = 12.dp, end = 3.dp, top = 4.dp, bottom = 4.dp),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
        Text(CountryFlag.flag(node.name), style = MaterialTheme.typography.titleLarge)
        Column(Modifier.weight(1f).padding(start = 3.dp)) {
            Text(CountryFlag.unflaggedName(node.name), maxLines = 1, overflow = TextOverflow.Ellipsis, fontWeight = FontWeight.SemiBold)
            Muted("${node.protocolName.uppercase()}  ·  ${node.host}:${node.port}", maxLines = 1)
        }
        Latency(delay, testing)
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
