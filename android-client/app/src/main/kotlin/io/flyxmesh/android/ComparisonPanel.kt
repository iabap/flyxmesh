package io.flyxmesh.android

import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.toggleable
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.Star
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import io.flyxmesh.android.core.*
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

private enum class ComparisonFilter(val label: String) {
    ALL("全部"), FAVORITES("收藏"), CHOSEN("已选")
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
internal fun ComparisonPanel(config: AppConfig, model: FlyxViewModel) {
    val nodes = remember(config) { config.activeProfiles }
    val selected by model.matrixSelection.collectAsState()
    val rows by model.matrix.collectAsState()
    val total by model.matrixTotal.collectAsState()
    val busy by model.matrixBusy.collectAsState()
    val favoriteKeys by model.favoriteKeys.collectAsState()
    val favorites = remember(nodes, favoriteKeys, config.engine) {
        if (favoriteKeys.isEmpty()) emptySet()
        else nodes.filter { it.favoriteKey(config.engine) in favoriteKeys }.mapTo(hashSetOf()) { it.id }
    }
    val byID = config.nodesByID
    var picking by rememberSaveable(config.activeFeedID, config.engine) { mutableStateOf(false) }
    var site by rememberSaveable(config.activeFeedID, config.engine) { mutableStateOf<String?>(null) }
    val ranked = remember(rows, site, busy) { if (busy) rows else NodeComparison.ranked(rows, site) }
    val limit = NodeComparison.LIMIT

    Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
        Panel {
            PanelHeader("对比节点") { Badge("已选 ${selected.size} / $limit") }
            if (nodes.isEmpty()) {
                Muted("暂无可对比节点。请先添加节点、导入订阅或切换内核。")
                return@Panel
            }
            if (selected.isEmpty()) {
                Muted("独立检测 ${NodeComparison.targets.size} 个站点，保留当前代理线路。")
            } else {
                Row(Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    selected.forEach { id ->
                        val node = byID[id] ?: return@forEach
                        InputChip(true, { model.setComparisonSelection(selected - id) }, enabled = !busy,
                            label = { Text(CountryFlag.labeledName(config.nodeLabels.title(node)), Modifier.widthIn(max = 200.dp),
                                maxLines = 1, overflow = TextOverflow.Ellipsis) },
                            trailingIcon = { Icon(Icons.Default.Close, "移出对比", Modifier.size(16.dp)) })
                    }
                }
            }
            if (busy) {
                LinearProgressIndicator(progress = { rows.size.toFloat() / total.coerceAtLeast(1) }, modifier = Modifier.fillMaxWidth())
                Muted("正在对比 · 已完成 ${rows.size} / $total")
            } else {
                FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.Center) {
                    OutlinedButton({ picking = true }) { Text(if (selected.isEmpty()) "选择节点" else "调整选择") }
                    if (selected.isNotEmpty()) {
                        TextButton({ model.setComparisonSelection(emptyList()) }) { Text("清空") }
                    } else {
                        val quick = if (favorites.isNotEmpty()) nodes.filter { it.id in favorites } else nodes
                        val batch = quick.take(limit)
                        TextButton({ model.setComparisonSelection(batch.map { it.id }) }) {
                            Text(if (favorites.isNotEmpty()) "选取收藏 ${batch.size} 个" else "选择前 ${batch.size} 个")
                        }
                    }
                }
                if (total > rows.size) Muted("已停止 · 已完成 ${rows.size} / $total")
            }
            Button({ if (busy) model.cancelComparison() else model.compare() },
                modifier = Modifier.fillMaxWidth(), enabled = busy || selected.isNotEmpty()) {
                Text(if (busy) "停止对比" else "开始对比")
            }
        }
        if (rows.isNotEmpty()) {
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                Text(if (busy) "检测进度" else "上次对比", Modifier.weight(1f),
                    style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold)
                if (!busy) ComparisonSort(site) { site = it }
            }
            if (!busy) Muted(when {
                site != null && rows.none { it.results[site].siteOutcome == SiteOutcome.PASSED } ->
                    "本轮没有节点通过该站点，按综合表现排列。"
                site != null -> "优先显示通过所选站点且响应更快的节点。"
                rows.none { it.summary.passed > 0 } -> "本轮没有节点通过检测，请检查连接后重试。"
                else -> "优先显示通过站点更多的节点，数量相同时比较响应时间中位数。"
            })
            val group = remember(config) { config.primaryGroup }
            val status by FlyxState.status.collectAsState()
            val live = status.takeIf { it.matchesRunningConfig(config) }
            val active = if (group == null || config.mode == RoutingMode.GLOBAL) live?.activeNodeID ?: config.activeProfile?.id
                else config.displayedNode(live?.policyMembers.orEmpty())?.let { name -> nodes.firstOrNull { it.name == name }?.id }
            ranked.forEach { row ->
                val node = row.node
                val useGroup = group != null && config.mode == RoutingMode.RULE
                val canChoose = status.state != TunnelState.STARTING && config.mode != RoutingMode.DIRECT &&
                    (config.mode == RoutingMode.GLOBAL || config.activeGroups.isEmpty() ||
                        (group?.type == GroupKind.SELECTOR && node.name in group.members &&
                            (config.nodeLabels[node.id] ?: 1) == 1))
                key(node.id) {
                    ComparisonCard(row, config.nodeLabels.title(node), site.takeUnless { busy }, node.id == active && config.mode != RoutingMode.DIRECT,
                        node.id in favorites, { model.toggleFavorite(node) },
                        if (canChoose && !busy) ({
                            if (useGroup) model.selectGroup(config, group, node.name)
                            else model.selectNode(config, node)
                        }) else null)
                }
            }
        }
    }
    if (picking && !busy) ComparisonPicker(config, nodes, favorites, selected, model::setComparisonSelection) { picking = false }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun ComparisonPicker(config: AppConfig, nodes: List<ProxyProfile>, favorites: Set<String>, selected: List<String>,
                             update: (List<String>) -> Unit, close: () -> Unit) {
    var query by rememberSaveable { mutableStateOf("") }
    var filter by rememberSaveable { mutableStateOf(ComparisonFilter.ALL) }
    val lookup = config.nodesByName
    LaunchedEffect(nodes) { withContext(Dispatchers.Default) { config.nodeSearchIndex } }
    val matches = remember(query, nodes, config.activeGroups, favorites) {
        NodeSearch(query).filter(nodes, config.activeGroups, lookup, emptyMap(), favorites, false, NodeFilter.ALL, false,
            index = if (query.isBlank()) null else config.nodeSearchIndex).nodes
    }
    val visible = remember(matches, filter, selected, favorites) {
        when (filter) {
            ComparisonFilter.ALL -> matches
            ComparisonFilter.FAVORITES -> matches.filter { it.id in favorites }
            ComparisonFilter.CHOSEN -> matches.filter { it.id in selected }
        }
    }
    val limit = NodeComparison.LIMIT
    val batch = visible.asSequence().map { it.id }.filterNot(selected::contains).take((limit - selected.size).coerceAtLeast(0)).toList()
    val listState = rememberLazyListState()
    LaunchedEffect(filter, query) { listState.scrollToItem(0) }
    ModalBottomSheet(onDismissRequest = close, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
        containerColor = MaterialTheme.colorScheme.surface) {
        Column(Modifier.fillMaxWidth().padding(horizontal = 18.dp).imePadding(), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            PanelHeader("选择节点 · ${selected.size}/$limit") { TextButton(close) { Text("完成") } }
            SearchField(query, { query = it }, "节点、协议、地址或组名", compact = "搜索节点")
            Segments("筛选范围", ComparisonFilter.entries, filter, ComparisonFilter::label) { filter = it }
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                Muted("${visible.size} 个节点", Modifier.weight(1f))
                TextButton({ update(selected + batch) }, enabled = batch.isNotEmpty()) {
                    Text(if (batch.isEmpty()) "批量选择" else "加选 ${batch.size} 个")
                }
                TextButton({ update(emptyList()) }, enabled = selected.isNotEmpty()) { Text("清空") }
            }
            LazyColumn(Modifier.fillMaxWidth().weight(1f, fill = false), state = listState, contentPadding = PaddingValues(bottom = 18.dp)) {
                if (visible.isEmpty()) item {
                    Muted(when {
                        query.isNotBlank() -> "未找到匹配的节点。"
                        filter == ComparisonFilter.FAVORITES -> "点按节点上的星标，即可加入收藏。"
                        else -> "尚未选择节点。"
                    })
                    TextButton({ query = ""; filter = ComparisonFilter.ALL }) { Text("显示全部") }
                }
                items(visible, key = { it.id }) { node ->
                    val picked = node.id in selected
                    val enabled = picked || selected.size < limit
                    Row(Modifier.fillMaxWidth().toggleable(picked, enabled, Role.Checkbox) {
                        update(if (it) selected + node.id else selected - node.id)
                    }.heightIn(min = 52.dp), verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                        Checkbox(picked, null, enabled = enabled)
                        Column(Modifier.weight(1f).padding(vertical = 6.dp)) {
                            Text(CountryFlag.labeledName(config.nodeLabels.title(node)), maxLines = 2, overflow = TextOverflow.Ellipsis,
                                color = if (picked) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.onSurface)
                            if (config.nodeLabels[node.id] != null) NodeEndpoint(node)
                        }
                        if (node.id in favorites) Icon(Icons.Default.Star, "已收藏", Modifier.size(16.dp), tint = MaterialTheme.colorScheme.tertiary)
                        Muted(node.protocolName.uppercase(), maxLines = 1)
                    }
                }
            }
        }
    }
}

@Composable
private fun ComparisonSort(site: String?, select: (String?) -> Unit) {
    var expanded by remember { mutableStateOf(false) }
    Box {
        TextButton({ expanded = true }) { Text("排序 · ${site ?: "综合表现"} ▾") }
        DropdownMenu(expanded, { expanded = false }) {
            (listOf(null) + NodeComparison.targets.map { it.name }).forEach { name ->
                DropdownMenuItem(text = { Text((if (name == site) "✓  " else "") + (name ?: "综合表现")) },
                    onClick = { select(name); expanded = false })
            }
        }
    }
}

@Composable
private fun ComparisonCard(row: NodeComparison, title: String, site: String?, active: Boolean, favorite: Boolean,
                           toggleFavorite: () -> Unit, select: (() -> Unit)?) {
    val colors = MaterialTheme.colorScheme
    val columns = if (LocalDensity.current.fontScale > 1.25f) 2 else 3
    Panel {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Text(CountryFlag.labeledName(title), Modifier.weight(1f), fontWeight = FontWeight.SemiBold,
                maxLines = 2, overflow = TextOverflow.Ellipsis)
            FavoriteButton(title, favorite, toggleFavorite)
            if (active) Badge("当前", colors.secondary)
            else if (select != null) TextButton(select) { Text("设为当前") }
        }
        val stats = row.summary
        Muted("通过 ${stats.passed}/${NodeComparison.targets.size}" + (stats.medianMs?.let { " · 中位 $it ms" } ?: ""))
        NodeComparison.targets.chunked(columns).forEach { chunk ->
            Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                chunk.forEach { target ->
                    val result = row.results[target.name]
                    Surface(Modifier.weight(1f), shape = Compact,
                        color = if (site == target.name) colors.primaryContainer else colors.surfaceVariant) {
                        Column(Modifier.padding(8.dp), verticalArrangement = Arrangement.spacedBy(3.dp)) {
                            Text(target.name, style = MaterialTheme.typography.labelMedium, maxLines = 1, overflow = TextOverflow.Ellipsis)
                            val (label, tone) = when (result.siteOutcome) {
                                SiteOutcome.PASSED -> "${result?.delay} ms" to colors.secondary
                                SiteOutcome.RESTRICTED -> (result?.restriction?.label ?: "HTTP ${result?.status}") to colors.tertiary
                                SiteOutcome.FAILED -> (result?.status?.takeIf { it in 100..599 }?.let { "HTTP $it" } ?: "失败") to colors.error
                            }
                            Text(label, style = MaterialTheme.typography.labelMedium, color = tone)
                        }
                    }
                }
            }
        }
    }
}
