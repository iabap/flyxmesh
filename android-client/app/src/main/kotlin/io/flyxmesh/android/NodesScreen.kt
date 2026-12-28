package io.flyxmesh.android

import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.Check
import androidx.compose.material.icons.filled.Close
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
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import com.journeyapps.barcodescanner.ScanContract
import com.journeyapps.barcodescanner.ScanOptions
import io.flyxmesh.android.core.*
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.util.Locale

private enum class NodeDisplay(val label: String) { AUTO("自动"), CARDS("卡片"), LIST("列表") }

@Composable
internal fun NodesScreen(config: AppConfig, status: TunnelSnapshot, model: FlyxViewModel, subscriptions: () -> Unit,
                         modifier: Modifier, requestedAddedFeed: String? = null, consumed: () -> Unit = {}) {
    BoxWithConstraints(modifier) {
        NodeBrowser(config, status, model, subscriptions, maxWidth, requestedAddedFeed, consumed)
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun NodeBrowser(config: AppConfig, status: TunnelSnapshot, model: FlyxViewModel, subscriptions: () -> Unit,
                        paneWidth: Dp, requestedAddedFeed: String?, consumed: () -> Unit) {
    var search by rememberSaveable(config.activeFeedID, config.engine) { mutableStateOf("") }
    var filter by rememberSaveable(config.activeFeedID, config.engine) { mutableStateOf(NodeFilter.ALL) }
    var favoritesOnly by rememberSaveable(config.activeFeedID, config.engine) { mutableStateOf(false) }
    var addedOnly by rememberSaveable(config.activeFeedID, config.engine) { mutableStateOf(false) }
    var filterMenu by remember { mutableStateOf(false) }
    var settingsMenu by remember { mutableStateOf(false) }
    var display by remember { mutableStateOf(NodeDisplay.entries.find { it.name == FlyxState.nodeDisplay } ?: NodeDisplay.AUTO) }
    var sorted by rememberSaveable { mutableStateOf(false) }
    var addMenu by remember { mutableStateOf(false) }
    val editor by model.nodeDraft.collectAsState()
    var detailsID by rememberSaveable(config.activeFeedID, config.engine) { mutableStateOf<String?>(null) }
    var linkSheet by rememberSaveable { mutableStateOf(false) }
    var delete by remember(config.activeFeedID, config.engine) { mutableStateOf<ProxyProfile?>(null) }
    var editingFilter by rememberSaveable(config.activeFeedID) { mutableStateOf(false) }
    val activeNodes = remember(config) { config.activeProfiles }
    val added = remember(config.activeFeed?.syncNodeChanges) { config.activeFeed?.syncNodeChanges?.added.orEmpty().toSet() }
    val addedCount = remember(added, activeNodes) { if (added.isEmpty()) 0 else activeNodes.count { it.name in added } }
    val live = status.takeIf { it.matchesRunningConfig(config) }
    val selectedID = remember(config, live?.activeNodeID) {
        live?.activeNodeID?.takeIf(config.nodesByID::containsKey) ?: config.activeProfile?.id
    }
    val lookup = config.nodesByName
    val activeGroups = remember(config) { config.activeGroups }
    val primaryName = config.primaryGroup?.name
    val groups = config.groupsByName
    val orderedGroups = remember(activeGroups, primaryName) { activeGroups.sortedBy { it.name != primaryName } }
    var byNode by rememberSaveable(config.activeFeedID, config.engine) { mutableStateOf(false) }
    var expanded by remember(config.activeFeedID, config.engine, primaryName) { mutableStateOf(setOfNotNull(primaryName)) }
    var collapsed by remember(search, filter, favoritesOnly, addedOnly) { mutableStateOf(emptySet<String>()) }
    val filtering = search.isNotBlank() || filter != NodeFilter.ALL || favoritesOnly || addedOnly
    fun clearFilters() {
        search = ""
        filter = NodeFilter.ALL
        favoritesOnly = false
        addedOnly = false
    }
    val listState = rememberLazyListState()
    LaunchedEffect(requestedAddedFeed) {
        if (requestedAddedFeed == null) return@LaunchedEffect
        if (requestedAddedFeed == config.activeFeedID) {
            clearFilters()
            addedOnly = true
            listState.scrollToItem(0)
        }
        consumed()
    }
    val liveMembers = live?.policyMembers.orEmpty()
    val qrScan = rememberLauncherForActivityResult(ScanContract()) { result ->
        result.contents?.let { model.shareDraft.value = it; linkSheet = true }
    }
    val delays by model.delays.collectAsState()
    val testing by model.testing.collectAsState()
    val progress by model.testProgress.collectAsState()
    val result by model.testResult.collectAsState()
    val batchSummary = progress ?: result
    val bandwidths by model.bandwidths.collectAsState()
    val bandwidthNode by model.bandwidthNode.collectAsState()
    val favoriteKeys by model.favoriteKeys.collectAsState()
    val favorites = remember(activeNodes, favoriteKeys, config.engine) {
        if (favoriteKeys.isEmpty()) emptySet()
        else activeNodes.filter { it.favoriteKey(config.engine) in favoriteKeys }.mapTo(hashSetOf()) { it.id }
    }
    LaunchedEffect(activeNodes) { withContext(Dispatchers.Default) { config.nodeSearchIndex } }
    val query = remember(search) { NodeSearch(search) }
    val batchOrder = remember(progress != null) { if (progress != null) delays else null }
    val matches = remember(query, activeNodes, orderedGroups, delays, favorites, favoritesOnly, filter, sorted, addedOnly, added, batchOrder) {
        query.filter(activeNodes, orderedGroups, lookup, delays, favorites, favoritesOnly, filter, sorted,
            if (addedOnly) added else null, if (search.isBlank()) null else config.nodeSearchIndex, batchOrder ?: delays)
    }
    val visible = matches.nodes
    val showGroups = orderedGroups.isNotEmpty() && !byNode
    val endpoints = if (showGroups) matches.ungrouped else visible
    val width = paneWidth.value.toInt()
    val scale = LocalDensity.current.fontScale
    val stacked = scale > 1.18f || width < 370
    val columns = if (display == NodeDisplay.LIST || scale > 1.25f) 1 else
        ((width - 23) / if (scale > 1.08f) 165 else 155).coerceIn(1, 4)
    val endpointColumns = when {
        display == NodeDisplay.CARDS -> columns
        width < 640 -> 1
        else -> ((width - 23) / (180 * scale.coerceAtLeast(1f))).toInt().coerceIn(1, columns)
    }
    val primaryNode = remember(config, orderedGroups, liveMembers) {
        orderedGroups.firstOrNull { it.name == primaryName }?.let { config.resolvedMember(it, liveMembers) }
    }
    val currentID = when {
        config.mode == RoutingMode.DIRECT -> null
        orderedGroups.isEmpty() || config.mode == RoutingMode.GLOBAL -> selectedID
        else -> lookup[primaryNode]?.id
    }
    val focus = LocalFocusManager.current
    var locateID by remember(config.activeFeedID, config.engine) { mutableStateOf<String?>(null) }
    LaunchedEffect(locateID) {
        val id = locateID ?: return@LaunchedEffect
        val position = endpoints.indexOfFirst { it.id == id }
        if (id == currentID && position >= 0) {
            // Two fixed headers, optional progress rows and the grouped-source explanation.
            val prefix = 2 + listOfNotNull(batchSummary, bandwidthNode, orderedGroups.firstOrNull()).size
            listState.scrollToItem(prefix + position / endpointColumns, -listState.layoutInfo.viewportEndOffset / 3)
        }
        locateID = null
    }

    val scope = rememberCoroutineScope()
    val showTop by remember(listState) { derivedStateOf { listState.firstVisibleItemIndex > 0 } }
    Page(Modifier.fillMaxSize(), listState) {
        stickyHeader(key = "nodes-title") {
            Surface(color = MaterialTheme.colorScheme.background) {
                PageTitle("节点") {
                    if (showTop) {
                        IconButton({ scope.launch { listState.scrollToItem(0) } }) {
                            Icon(Icons.Default.KeyboardArrowUp, "回到列表顶部")
                        }
                    }
                    IconButton({ model.test(visible, batch = true) },
                        enabled = progress == null && visible.any { it.id !in testing },
                        modifier = Modifier.semantics { contentDescription = "测速 ${visible.size} 个节点" }) {
                        LatencyTestIcon()
                    }
                    Box {
                        IconButton({ settingsMenu = true }) { Icon(Icons.Default.MoreVert, "节点设置") }
                        DropdownMenu(settingsMenu, { settingsMenu = false }) {
                            Column(Modifier.width(264.dp).padding(horizontal = 14.dp, vertical = 8.dp),
                                verticalArrangement = Arrangement.spacedBy(6.dp)) {
                                Muted("节点布局")
                                Segments("节点布局", NodeDisplay.entries, display, { it.label }) { next ->
                                    display = next
                                    FlyxState.nodeDisplay = next.name
                                    settingsMenu = false
                                }
                            }
                            HorizontalDivider()
                            DropdownMenuItem(text = { Text("按延迟排序") }, trailingIcon = {
                                if (sorted) Icon(Icons.Default.Check, null)
                            }, onClick = { sorted = !sorted; settingsMenu = false })
                            DropdownMenuItem(text = { Text("切换时断开旧连接") }, trailingIcon = {
                                if (config.interruptOnSwitch) Icon(Icons.Default.Check, null)
                            }, onClick = { model.setInterruptOnSwitch(!config.interruptOnSwitch); settingsMenu = false })
                            if (config.activeFeed != null) {
                                DropdownMenuItem(text = { Text("设置订阅排除关键词") },
                                    onClick = { settingsMenu = false; editingFilter = true })
                            }
                        }
                    }
                    Box {
                        FilledTonalIconButton({ addMenu = true }) { Icon(Icons.Default.Add, "添加节点") }
                        DropdownMenu(addMenu, { addMenu = false }) {
                            DropdownMenuItem(text = { Text("添加 HTTPS 节点") }, onClick = {
                                addMenu = false; model.nodeDraft.value = NodeDraft()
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
        }
        item {
            Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                val inline = paneWidth >= 616.dp * scale.coerceAtLeast(1f)
                val source: @Composable RowScope.() -> Unit = {
                    Muted("当前来源 · ${config.activeFeed?.name ?: "手动节点"}", Modifier.weight(1f), maxLines = 2)
                    config.activeFeed?.takeIf { it.excludeKeywords.isNotEmpty() }?.let { feed ->
                        val count = remember(config) { config.filteredNodeCount(feed) }
                        TextButton({ editingFilter = true }) { Text("已过滤 $count 个") }
                    }
                }
                val filters: @Composable FlowRowScope.() -> Unit = {
                    Box {
                        FlyxFilterChip(filter != NodeFilter.ALL, { filterMenu = true }, { Text(filter.label) },
                            trailingIcon = { Icon(Icons.Default.KeyboardArrowDown, null, Modifier.size(17.dp)) })
                        DropdownMenu(filterMenu, { filterMenu = false }) {
                            NodeFilter.entries.forEach { item ->
                                DropdownMenuItem(text = { Text("${item.label} · ${matches.counts[item] ?: 0}") }, trailingIcon = {
                                    if (filter == item) Icon(Icons.Default.Check, null)
                                }, onClick = { filter = item; filterMenu = false })
                            }
                        }
                    }
                    FlyxFilterChip(favoritesOnly, { favoritesOnly = !favoritesOnly },
                        { Text(if (matches.favoriteCount > 0) "收藏 ${matches.favoriteCount}" else "收藏") },
                        leadingIcon = { FavoriteIcon(favoritesOnly) })
                    if (addedCount > 0 || addedOnly) FlyxFilterChip(addedOnly, { addedOnly = !addedOnly },
                        { Text("新增 $addedCount") },
                        leadingIcon = { Icon(Icons.Default.Add, null, Modifier.size(17.dp)) },
                        modifier = Modifier.semantics { contentDescription = "只看上次同步新增的 $addedCount 个节点" })
                    if (filtering) TextButton(::clearFilters) { Text("清除筛选") }
                    else if (sorted) TextButton({ sorted = false }) { Text("延迟 ↑") }
                }
                val resultControls: @Composable RowScope.() -> Unit = {
                    Muted(if (filtering) "匹配 ${visible.size} / ${activeNodes.size} 个节点" else "${activeNodes.size} 个节点",
                        if (inline) Modifier else Modifier.weight(1f))
                    if (currentID != null && activeNodes.size > 1) {
                        IconButton({
                            focus.clearFocus()
                            if (visible.none { it.id == currentID }) clearFilters()
                            if (orderedGroups.isNotEmpty()) byNode = true
                            locateID = currentID
                        }, Modifier.semantics { contentDescription = "定位当前节点" }) { LocateNodeIcon() }
                    }
                    if (showGroups && matches.groups.size > 1) {
                        val names = matches.groups.mapTo(hashSetOf()) { it.first.name }
                        val allOpen = if (filtering) names.none { it in collapsed } else expanded.containsAll(names)
                        TextButton({
                            if (filtering) collapsed = if (allOpen) names else emptySet()
                            else expanded = if (allOpen) emptySet() else names
                        }) { Text(if (allOpen) "全部收起" else "展开全部") }
                    }
                }
                Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    source()
                    if (inline) resultControls()
                }
                if (inline) {
                    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                        SearchField(search, { search = it }, "搜索节点、协议或地址", Modifier.weight(1f), compact = "搜索节点")
                        FlowRow(Modifier.widthIn(max = paneWidth * 0.54f),
                            horizontalArrangement = Arrangement.spacedBy(8.dp), content = filters)
                    }
                } else {
                    SearchField(search, { search = it }, "搜索节点、协议或地址", compact = "搜索节点")
                    FlowRow(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp), content = filters)
                    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically, content = resultControls)
                }
                if (orderedGroups.isNotEmpty()) {
                    Segments("节点显示方式", listOf(false, true), byNode, { if (it) "按节点" else "按策略组" }) { byNode = it }
                }
            }
        }
        batchSummary?.let { current ->
            item(key = "test-progress") {
                BatchSummary(current, progress != null, testing.isEmpty(), model::cancelTests, model::resumeTests, model::dismissTestResult)
            }
        }
        bandwidthNode?.let { id ->
            item(key = "bandwidth") {
                val name = config.nodesByID[id]?.let(config.nodeLabels::title).orEmpty()
                Panel {
                    PanelHeader("带宽测试中") {
                        TextButton(model::cancelBandwidth) { Text("停止测试") }
                    }
                    Muted(name, maxLines = 2)
                    LinearProgressIndicator(Modifier.fillMaxWidth())
                }
            }
        }
        if (showGroups) matches.groups.forEach { (group, members) ->
            val open = if (filtering) group.name !in collapsed else group.name in expanded
            val current = config.selectedMember(group, liveMembers)
            item(key = "group:${group.name}") {
                val resolved = remember(config, group, liveMembers) { config.resolvedMember(group, liveMembers) }
                val currentNode = resolved?.let(lookup::get)
                val eligible = remember(group, members, filtering, groups, lookup) {
                    if (filtering) members.mapNotNull(lookup::get)
                    else groupNodes(group, groups, lookup)
                }
                Panel {
                    GroupHeader(group, currentNode?.let(config.nodeLabels::title) ?: resolved ?: current, open, members.size,
                        canTest = progress == null && eligible.any { it.id !in testing }, groupTesting = eligible.any { it.id in testing },
                        toggle = {
                            if (filtering) collapsed = if (open) collapsed + group.name else collapsed - group.name
                            else expanded = if (open) expanded - group.name else expanded + group.name
                        },
                        test = { model.test(eligible, batch = true) },
                        latency = { currentNode?.let { NodeLatency(delays[it.id], it.id in testing) } })
                    if (open && (group.type == GroupKind.URLTEST || group.type == GroupKind.FALLBACK)) {
                        FlyxFilterChip(config.groupSelections[group.name] == null, { model.selectGroup(config, group, null) }, { Text("自动选择") })
                    }
                }
            }
            if (open) {
                items((members.size + columns - 1) / columns, key = { "members:${group.name}:$it" }) { row ->
                    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(9.dp)) {
                        repeat(columns) { column ->
                            val member = members.getOrNull(row * columns + column)
                            if (member == null) Spacer(Modifier.weight(1f))
                            else {
                                val node = lookup[member]
                                NodeEntry(node?.let(config.nodeLabels::title) ?: member, member == current, node, node?.id?.let(delays::get), node?.id in testing,
                                    node?.id in favorites, { node?.let(model::toggleFavorite) },
                                    { model.selectGroup(config, group, member) }, node?.let { item -> { detailsID = item.id } },
                                    node?.let { bandwidths[it.id] }, Modifier.weight(1f), card = columns > 1,
                                    showEndpoint = false, stacked = stacked)
                            }
                        }
                    }
                }
            }
        }
        if ((!showGroups || matches.groups.isEmpty()) && visible.isEmpty()) {
            item(key = "empty") {
                Panel {
                    when {
                        filtering -> {
                            val missingFavorites = favoritesOnly && favorites.isEmpty()
                            PanelHeader(if (missingFavorites) "还没有收藏节点" else "没有匹配的节点")
                            Muted(if (missingFavorites) "点按节点上的星标，将它加入收藏。" else "试试其他搜索词，或清除当前筛选条件。")
                            OutlinedButton(::clearFilters) { Text("清除筛选") }
                        }
                        config.activeFeedID == null -> {
                            PanelHeader("当前内核暂无手动节点")
                            if (config.sourceNodes.isEmpty()) Muted("添加 HTTPS 节点，或用右上角的加号导入分享链接。")
                            else EngineAlternatives(config, model)
                            OutlinedButton({ model.nodeDraft.value = NodeDraft() }) { Text("添加 HTTPS 节点") }
                        }
                        else -> {
                            PanelHeader("此订阅暂无兼容节点")
                            EngineAlternatives(config, model)
                            FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                if (config.activeFeed?.excludeKeywords?.isNotEmpty() == true) {
                                    OutlinedButton({ editingFilter = true }) { Text("检查过滤") }
                                }
                                OutlinedButton(subscriptions) { Text("管理订阅") }
                            }
                        }
                    }
                }
            }
        }
        if (orderedGroups.isNotEmpty() && endpoints.isNotEmpty()) {
            item(key = "endpoints") {
                Muted(if (showGroups) "未分组 · ${endpoints.size} 个节点，可测速或收藏"
                    else "每个节点只列一次，点按可查看所属策略组。")
            }
        }
        items((endpoints.size + endpointColumns - 1) / endpointColumns,
            key = { "node:${endpoints[it * endpointColumns].id}" }) { row ->
            Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(9.dp)) {
                repeat(endpointColumns) { column ->
                    val node = endpoints.getOrNull(row * endpointColumns + column)
                    if (node == null) Spacer(Modifier.weight(1f))
                    else NodeEntry(config.nodeLabels.title(node), node.id == currentID, node, delays[node.id], node.id in testing,
                        favorite = node.id in favorites, toggleFavorite = { model.toggleFavorite(node) },
                        select = {
                            if (orderedGroups.isNotEmpty()) detailsID = node.id
                            else model.selectNode(config, node)
                        }, bandwidth = bandwidths[node.id], details = { detailsID = node.id },
                        modifier = Modifier.weight(1f), card = endpointColumns > 1, showEndpoint = true, stacked = stacked)
                }
            }
        }
    }
    detailsID?.let { id ->
        val node = config.nodesByID[id]
        if (node == null) LaunchedEffect(id) { detailsID = null }
        else NodeDetails(node, config.nodeLabels.title(node), node.id in favorites, delays[id], id in testing, bandwidths[id], bandwidthNode,
            model, dismiss = { detailsID = null }, edit = { detailsID = null; model.nodeDraft.value = NodeDraft(node) },
            delete = { detailsID = null; delete = node }, memberships = {
                if (orderedGroups.isNotEmpty()) {
                    if (config.mode == RoutingMode.GLOBAL && node.id != selectedID) {
                        OutlinedButton({
                            if (model.selectNode(config, node)) detailsID = null
                        }) { Text("设为全局节点") }
                    }
                    val parents = remember(node, lookup, orderedGroups) {
                        if (lookup[node.name]?.id != node.id) emptyList()
                        else orderedGroups.filter { it.type != GroupKind.DIRECT && node.name in it.members }
                    }
                    NodeMemberships(node, parents, config, liveMembers) { group ->
                        if (model.selectGroup(config, group, node.name)) detailsID = null
                    }
                }
            })
    }
    config.activeFeed?.takeIf { editingFilter }?.let { feed ->
        NodeExclusionEditor(config, feed, { editingFilter = false }) { original, keywords ->
            model.saveNodeExclusions(feed.id, original, keywords)
        }
    }
    editor?.let { draft ->
        NodeEditor(draft, config, { model.nodeDraft.value = it }, { model.nodeDraft.value = null }, model::saveNode)
    }
    if (linkSheet) LocalImportDialog(model, config, offline = false) { model.shareDraft.value = ""; linkSheet = false }
    delete?.let { node ->
        AlertDialog(onDismissRequest = { delete = null }, title = { Text("删除节点？") }, text = {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text(config.nodeLabels.title(node))
                NodeEndpoint(node)
                if (node.feed.isNotBlank()) Muted("下次同步订阅时可能会重新添加此节点。要长期隐藏，请在订阅中设置排除关键词。")
            }
        },
            confirmButton = { TextButton({
                model.update { current ->
                    require(node in current.activeProfiles) { "节点已变更，请重新选择" }
                    current.copy(profiles = current.profiles - node).migrated()
                }
                delete = null
            }) { Text("删除") } }, dismissButton = { TextButton({ delete = null }) { Text("取消") } })
    }
}

@Composable
private fun BatchSummary(summary: LatencyBatch.Summary, running: Boolean, canResume: Boolean,
                         cancel: () -> Unit, resume: () -> Unit, dismiss: () -> Unit) {
    val colors = MaterialTheme.colorScheme
    val title = when {
        running -> "批量测速"
        summary.remaining > 0 -> "已停止"
        else -> "测速完成"
    }
    val action = if (summary.remaining > 0) "继续未测 ${summary.remaining}" else "重测异常 ${summary.retryCount}"
    val retry = !running && summary.retryCount > 0
    Panel {
        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
            FlowRow(Modifier.weight(1f), horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                Text(title, style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold)
                Text("${summary.completed} / ${summary.total}", style = MaterialTheme.typography.bodyMedium,
                    color = colors.onSurfaceVariant, modifier = Modifier.padding(top = 2.dp))
            }
            if (running) TextButton(cancel) { Text("停止测速") }
            else IconButton(dismiss) { Icon(Icons.Default.Close, "关闭本轮结果", Modifier.size(20.dp)) }
        }
        Canvas(Modifier.fillMaxWidth().height(5.dp).clip(Compact).background(colors.outlineVariant)) {
            val unit = size.width / summary.total.coerceAtLeast(1)
            var x = 0f
            for ((amount, tint) in listOf(summary.available to colors.secondary,
                summary.timeout to colors.tertiary, summary.failed to colors.error)) {
                drawRect(tint, Offset(x, 0f), Size(amount * unit, size.height))
                x += amount * unit
            }
        }
        val counts: @Composable (Modifier) -> Unit = { modifier ->
            FlowRow(modifier, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                Muted("可用 ${summary.available}")
                if (summary.timeout > 0) Muted("超时 ${summary.timeout}")
                if (summary.failed > 0) Muted("失败 ${summary.failed}")
            }
        }
        BoxWithConstraints(Modifier.fillMaxWidth()) {
            if (retry && maxWidth >= 292.dp && LocalDensity.current.fontScale <= 1.15f) {
                Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                    counts(Modifier.weight(1f))
                    TextButton(resume, enabled = canResume) { Text(action) }
                }
            } else Column {
                counts(Modifier.fillMaxWidth())
                if (retry) TextButton(resume, enabled = canResume, contentPadding = PaddingValues(0.dp)) { Text(action) }
            }
        }
    }
}

@Composable
private fun LocateNodeIcon() {
    val color = LocalContentColor.current
    Canvas(Modifier.size(22.dp)) {
        val unit = size.width / 24f
        drawCircle(color, 7.5f * unit, style = Stroke(1.8f * unit))
        drawCircle(color, 3f * unit)
        for (direction in listOf(Offset(1f, 0f), Offset(-1f, 0f), Offset(0f, 1f), Offset(0f, -1f))) {
            drawLine(color, center + direction * (8f * unit), center + direction * (10.5f * unit),
                strokeWidth = 1.8f * unit, cap = StrokeCap.Round)
        }
    }
}

private fun groupNodes(group: PolicyGroup, groups: Map<String, PolicyGroup>, lookup: Map<String, ProxyProfile>): List<ProxyProfile> {
    val seen = hashSetOf<String>()
    val pending = ArrayDeque(group.members)
    val nodes = mutableListOf<ProxyProfile>()
    while (pending.isNotEmpty()) {
        val name = pending.removeFirst()
        if (!seen.add(name)) continue
        val nested = groups[name]
        if (nested != null) pending.addAll(nested.members) else lookup[name]?.let(nodes::add)
    }
    return nodes
}

@Composable
private fun GroupHeader(group: PolicyGroup, memberName: String?, expanded: Boolean, count: Int,
                        canTest: Boolean, groupTesting: Boolean, toggle: () -> Unit, test: () -> Unit,
                        latency: @Composable () -> Unit) {
    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
        Row(
            Modifier.weight(1f).clip(Compact).heightIn(min = 48.dp)
                .clickable(role = Role.Button, onClickLabel = if (expanded) "收起" else "展开", onClick = toggle)
                .semantics { stateDescription = if (expanded) "已展开" else "已折叠" }
                .padding(end = 2.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(4.dp)
        ) {
            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(5.dp)) {
                    Text(group.name, Modifier.weight(1f, fill = false), style = MaterialTheme.typography.titleSmall,
                        fontWeight = FontWeight.SemiBold, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    Muted(if (count == group.members.size) "$count 个成员" else "$count / ${group.members.size}", maxLines = 1)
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
            Icon(if (expanded) Icons.Default.KeyboardArrowUp else Icons.Default.KeyboardArrowDown, contentDescription = null)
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
private fun NodeEntry(title: String, selected: Boolean, node: ProxyProfile?, delay: Result<Int>?, testing: Boolean,
                      favorite: Boolean, toggleFavorite: () -> Unit, select: () -> Unit, details: (() -> Unit)?,
                      bandwidth: ProbeResult?, modifier: Modifier, card: Boolean, showEndpoint: Boolean, stacked: Boolean) {
    val colors = MaterialTheme.colorScheme
    val label = if (node != null) node.protocolName.ifBlank { "https" }.uppercase()
        else if (title == "DIRECT" || title == "REJECT") "规则" else "策略组"
    val action = Modifier.fillMaxWidth()
        .combinedClickable(role = Role.Button, onClick = select, onLongClick = details,
            onLongClickLabel = if (details == null) null else "节点详情")
        .semantics { this.selected = selected }
    Surface(modifier, shape = Compact, color = if (selected) colors.primaryContainer else colors.surface,
        border = BorderStroke(if (selected) 1.dp else 0.6.dp, if (selected) colors.primary else colors.outlineVariant)) {
        if (card) {
            Box {
                Column(action.heightIn(min = if (showEndpoint) 127.dp else 105.dp)
                    .padding(horizontal = 11.dp).padding(top = 10.dp, bottom = 12.dp),
                    verticalArrangement = Arrangement.spacedBy(5.dp)) {
                    Row(Modifier.heightIn(min = 26.dp), verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                        NodeFlag(title)
                        if (selected) CurrentNodeIcon()
                    }
                    NodeTitle(title, Modifier)
                    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(3.dp)) {
                        Muted(label, Modifier.weight(1f), maxLines = 1)
                        if (node != null) NodeLatency(delay, testing)
                    }
                    if (showEndpoint && node != null) NodeEndpoint(node)
                    if (bandwidth != null) BandwidthLabel(bandwidth)
                }
                if (node != null) Box(Modifier.align(Alignment.TopEnd)) { FavoriteButton(title, favorite, toggleFavorite) }
            }
        } else {
            val controls: @Composable RowScope.() -> Unit = {
                if (node != null) FavoriteButton(title, favorite, toggleFavorite)
                if (details != null) {
                    IconButton(details, Modifier.size(48.dp)) { Icon(Icons.Default.MoreVert, "节点详情 · $title") }
                }
            }
            if (stacked && node != null) {
                Column(action.padding(start = 13.dp, end = 3.dp, top = 11.dp, bottom = 3.dp)) {
                    Row(Modifier.padding(end = 10.dp), horizontalArrangement = Arrangement.spacedBy(7.dp),
                        verticalAlignment = Alignment.CenterVertically) {
                        NodeFlag(title)
                        NodeTitle(title, Modifier.weight(1f, fill = false))
                        if (selected) CurrentNodeIcon()
                    }
                    if (showEndpoint) {
                        Spacer(Modifier.height(4.dp))
                        Box(Modifier.padding(end = 10.dp)) { NodeEndpoint(node) }
                    }
                    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                        NodeMeta(label, delay, testing, bandwidth, Modifier.weight(1f))
                        controls()
                    }
                }
            } else {
                Row(action.padding(start = 12.dp, end = 2.dp, top = 9.dp, bottom = 9.dp),
                    verticalAlignment = Alignment.CenterVertically) {
                    NodeFlag(title)
                    Column(Modifier.weight(1f).padding(start = 9.dp, end = 5.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(5.dp)) {
                            NodeTitle(title, Modifier.weight(1f))
                            if (selected) CurrentNodeIcon()
                            if (node != null) NodeLatency(delay, testing, badge = true)
                        }
                        if (showEndpoint && node != null) NodeEndpoint(node, includeProtocol = true) else Muted(label, maxLines = 1)
                        if (bandwidth != null) BandwidthLabel(bandwidth)
                    }
                    controls()
                }
            }
        }
    }
}

@Composable
private fun NodeFlag(title: String) {
    Text(CountryFlag.flag(title), style = MaterialTheme.typography.titleMedium, maxLines = 1, softWrap = false)
}

@Composable
private fun CurrentNodeIcon() {
    Icon(Icons.Default.Check, null, Modifier.size(17.dp), tint = MaterialTheme.colorScheme.primary)
}

@Composable
private fun NodeTitle(title: String, modifier: Modifier) {
    Text(CountryFlag.unflaggedName(title), modifier, maxLines = 2, overflow = TextOverflow.Ellipsis,
        style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.SemiBold)
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun NodeMeta(label: String, delay: Result<Int>?, testing: Boolean, bandwidth: ProbeResult?, modifier: Modifier) {
    FlowRow(modifier, horizontalArrangement = Arrangement.spacedBy(9.dp), verticalArrangement = Arrangement.spacedBy(3.dp),
        itemVerticalAlignment = Alignment.CenterVertically) {
        Muted(label, maxLines = 1)
        NodeLatency(delay, testing, badge = true)
        if (bandwidth != null) BandwidthLabel(bandwidth)
    }
}

private fun ProxyProfile.endpointLabel(includeProtocol: Boolean = true): String {
    val server = if (':' in host && !host.startsWith('[')) "[$host]" else host
    val prefix = if (includeProtocol) "${protocolName.ifBlank { "https" }.uppercase()}  ·  " else ""
    return "$prefix$server:$port"
}

@Composable
internal fun NodeEndpoint(node: ProxyProfile, includeProtocol: Boolean = false) {
    Text(node.endpointLabel(includeProtocol), style = MaterialTheme.typography.bodySmall,
        color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 1, overflow = TextOverflow.MiddleEllipsis)
}

@Composable
private fun BandwidthLabel(result: ProbeResult) {
    val mbps = String.format(Locale.ROOT, "%.1f Mbps", result.bytesPerSecond * 8.0 / 1_000_000)
    Text(mbps, color = MaterialTheme.colorScheme.primary, style = MaterialTheme.typography.labelMedium,
        fontWeight = FontWeight.SemiBold)
}

@OptIn(ExperimentalMaterial3Api::class, ExperimentalLayoutApi::class)
@Composable
private fun NodeDetails(node: ProxyProfile, title: String, favorite: Boolean, delay: Result<Int>?, testing: Boolean,
                        bandwidth: ProbeResult?, bandwidthNode: String?, model: FlyxViewModel,
                        dismiss: () -> Unit, edit: () -> Unit, delete: () -> Unit,
                        memberships: @Composable () -> Unit) {
    val busy = bandwidthNode == node.id
    ModalBottomSheet(onDismissRequest = dismiss, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
        containerColor = MaterialTheme.colorScheme.surface) {
        Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(horizontal = 20.dp)
            .padding(bottom = 20.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                Text(CountryFlag.labeledName(title), Modifier.weight(1f), style = MaterialTheme.typography.titleLarge,
                    fontWeight = FontWeight.Bold)
                FavoriteButton(title, favorite) { model.toggleFavorite(node) }
            }
            Muted(node.endpointLabel())
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                    Muted("延迟")
                    NodeLatency(delay, testing)
                }
                Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                    Muted("上次带宽")
                    if (bandwidth == null) Muted("未测试") else BandwidthLabel(bandwidth)
                }
            }
            if (!testing) delay?.exceptionOrNull()?.let { Muted(it.probeHint()) }
            if (busy) LinearProgressIndicator(Modifier.fillMaxWidth())
            FlowRow(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(10.dp),
                verticalArrangement = Arrangement.spacedBy(6.dp)) {
                FilledTonalButton({ model.test(listOf(node)) }, enabled = !testing, shape = Compact) {
                    Text(if (testing) "测速中" else "测试延迟")
                }
                OutlinedButton({ if (busy) model.cancelBandwidth() else model.bandwidth(node) },
                    enabled = busy || bandwidthNode == null, shape = Compact) {
                    Text(if (busy) "停止带宽测试" else "测试带宽")
                }
            }
            Muted(if (bandwidthNode != null && !busy) "正在测试其他节点的带宽" else "每次带宽测试最多下载 2 MiB，计入节点用量。")
            memberships()
            HorizontalDivider()
            Row(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                TextButton(edit) { Text("编辑节点") }
                TextButton(delete) { Text("删除节点", color = MaterialTheme.colorScheme.error) }
            }
        }
    }
}

@Composable
private fun NodeMemberships(node: ProxyProfile, parents: List<PolicyGroup>, config: AppConfig,
                            live: Map<String, String>, onChoose: (PolicyGroup) -> Unit) {
    HorizontalDivider()
    PanelHeader("所属策略组 · ${parents.size}")
    if (parents.isEmpty()) {
        Muted("此节点未加入可选策略组。")
        return
    }
    Muted(if (config.mode == RoutingMode.RULE) "点按需要切换到此节点的策略组。"
        else "在这里预选策略组，回到规则模式后生效。")
    var query by remember(node.id) { mutableStateOf("") }
    var limit by remember(node.id, query) { mutableIntStateOf(8) }
    if (parents.size > 8) SearchField(query, { query = it }, "搜索策略组")
    val matches = remember(query, parents) {
        val term = query.trim()
        if (parents.size <= 8 || term.isEmpty()) parents else parents.filter { it.name.contains(term, ignoreCase = true) }
    }
    if (matches.isEmpty()) Muted("没有匹配的策略组。")
    matches.take(limit).forEach { group ->
        val current = config.selectedMember(group, live)
        val pinned = config.groupSelections[group.name] == node.name
        val automatic = group.type != GroupKind.SELECTOR && config.groupSelections[group.name] == null
        val detail = when {
            pinned -> "已选中此节点"
            automatic -> "${group.type.title} · 点按改为手动选择"
            current != null -> "当前 · $current"
            else -> "尚未选择"
        }
        SettingRow(group.name, detail, if (pinned) null else ({ onChoose(group) })) {
            if (pinned) Icon(Icons.Default.Check, null, tint = MaterialTheme.colorScheme.primary)
        }
    }
    if (limit < matches.size) TextButton({ limit += 8 }) { Text("显示更多 · 还有 ${matches.size - limit} 个组") }
}
