package io.flyxmesh.android

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.Edit
import androidx.compose.material.icons.filled.MoreVert
import androidx.compose.material.icons.filled.Search
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import io.flyxmesh.android.core.*
import io.flyxmesh.android.core.RuleDirectory.Filter
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

private enum class RuleSection(val title: String) { CUSTOM("自定义规则"), FEED("订阅规则") }

@Composable
internal fun RulesScreen(config: AppConfig, model: FlyxViewModel, back: () -> Unit, modifier: Modifier,
                         focus: ConnectionRule? = null) {
    var editing by remember(focus) {
        mutableStateOf(focus?.let { reference ->
            config.customRules.firstOrNull { it.id == reference.customID && reference.matches(it.type, it.value) }
        })
    }
    var deleting by remember { mutableStateOf<CustomRule?>(null) }
    var checking by remember { mutableStateOf(false) }
    var section by rememberSaveable(focus) {
        mutableStateOf(if (focus?.feedID != null) RuleSection.FEED else RuleSection.CUSTOM)
    }
    var selectedID by rememberSaveable(focus) { mutableStateOf(focus?.feedID) }
    val source = config.feeds.firstOrNull { it.id == selectedID } ?: config.activeFeed ?: config.feeds.firstOrNull()
    val feed = source.takeIf { section == RuleSection.FEED }
    val preview = feed != null && feed.id != config.activeFeedID
    val keyboard = LocalFocusManager.current
    val rules = config.customRules
    val largeText = LocalDensity.current.fontScale > 1.2f
    val startChecking = { keyboard.clearFocus(); checking = true }
    val index = remember(rules, feed, config.disabledFeedRules, section) {
        if (section == RuleSection.CUSTOM) RuleDirectory(rules)
        else RuleDirectory(rules, feed?.rules.orEmpty(), config.disabledSignaturesFor(feed))
    }
    var exact by rememberSaveable(section, feed?.id) { mutableStateOf(focus?.feedID != null && feed?.id == focus.feedID) }
    var query by rememberSaveable(section, feed?.id) { mutableStateOf(if (exact) focus?.value.orEmpty() else "") }
    var filter by rememberSaveable(section, feed?.id) { mutableStateOf(Filter.ALL) }
    val result = remember(index, query, filter, exact) { index.select(query, filter, focus.takeIf { exact }) }
    fun resetSearch() {
        keyboard.clearFocus()
        filter = Filter.ALL
        query = ""
        exact = false
    }
    fun addRule() {
        editing = CustomRule(type = RuleType.DOMAIN_SUFFIX, value = "", action = RuleAction.PROXY, enabled = true)
    }
    Page(modifier) {
        item {
            PageTitle("分流规则", back) {
                if (section == RuleSection.CUSTOM) {
                    if (rules.isNotEmpty() && !largeText) TextButton(startChecking) { Text("试匹配") }
                    FilledTonalIconButton(::addRule) { Icon(Icons.Default.Add, "添加规则") }
                }
            }
        }
        item {
            Panel {
                Segments("规则来源", RuleSection.entries, section, RuleSection::title) { keyboard.clearFocus(); section = it }
                if (section == RuleSection.CUSTOM) {
                    PanelHeader("兜底策略") {
                        Picker(config.ruleFallback.title, RuleFallback.entries, { value ->
                            model.update { it.copy(ruleFallback = value) }
                        }, RuleFallback::title)
                    }
                    Muted("规则模式下按编号匹配，自定义规则优先。")
                    if (largeText && rules.isNotEmpty()) {
                        OutlinedButton(startChecking, Modifier.fillMaxWidth()) { Text("试匹配") }
                    }
                } else if (feed != null) {
                    if (config.feeds.size > 1) {
                        fun label(value: SubscriptionFeed) = value.name + if (value.id == config.activeFeedID) " · 当前" else ""
                        Picker(label(feed), config.feeds, { keyboard.clearFocus(); selectedID = it.id }, ::label)
                    } else Muted(feed.name)
                    if (preview) Muted("当前为预览。启用该订阅后可调整规则。")
                }
            }
        }
        if (index.rows.isEmpty()) {
            item {
                Panel {
                    if (section == RuleSection.CUSTOM) {
                        PanelHeader("暂无自定义规则")
                        Muted("添加域名或网段，设置代理、直连或拒绝。")
                        OutlinedButton(::addRule) { Text("新增规则") }
                    } else Muted(if (feed == null) "导入订阅后可在这里查看规则。" else "此订阅没有可用规则。")
                }
            }
        } else {
            item {
                Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    SearchField(query, { query = it; exact = false }, "匹配项、动作或出口，空格组合", compact = "搜索规则")
                    val options = Filter.entries.filter { it == Filter.ALL || it == filter || it in result.counts }
                    CountFilters(options, filter, { "${it.title} ${result.counts[it] ?: 0}" }) {
                        filter = if (filter == it) Filter.ALL else it
                    }
                    if (filter == Filter.OVERRIDDEN) Muted("匹配类型和值相同时，编号靠前且已启用的自定义规则优先。")
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Muted(if (feed == null) "按编号依次匹配" else "订阅规则", Modifier.weight(1f))
                        Muted("${result.rows.size} / ${index.rows.size}")
                    }
                }
            }
            if (result.rows.isEmpty()) item {
                Panel {
                    Muted("没有匹配的规则。可减少关键词或清除筛选。")
                    OutlinedButton(::resetSearch) { Text("清除筛选") }
                }
            }
            items(result.rows, key = { if (feed == null) "custom:" + it.id else "feed:${feed.id}:${it.id}" }) { row ->
                Panel {
                    if (feed == null) {
                        val rule = rules[row.index]
                        RuleEntry(row) {
                            Switch(rule.enabled, { enabled ->
                                model.update { current -> current.copy(customRules = current.customRules.map {
                                    if (it.id == rule.id) it.copy(enabled = enabled) else it
                                }) }
                            }, Modifier.semantics { contentDescription = "启用规则 ${rule.value}" })
                            RuleActions(rule, row.index, rules.size, model, { editing = rule }, { deleting = rule })
                        }
                    } else {
                        RuleEntry(row)
                        if (!preview) {
                            Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                                TextButton({ model.setFeedRuleDisabled(feed.id, row.rule, row.enabled) }) {
                                    Text(if (row.enabled) "停用" else "恢复")
                                }
                                TextButton({
                                    editing = row.editableOverride?.copy(enabled = true) ?: CustomRule(
                                        type = row.rule.type, value = row.rule.value, action = row.rule.action,
                                        enabled = true, target = row.rule.target)
                                }) { Text(if (row.overriddenBy == null) "覆写" else "编辑覆写") }
                            }
                        }
                    }
                }
            }
        }
    }
    if (checking) RuleCheckSheet(config, { checking = false }) { checking = false; editing = it }
    editing?.let { draft ->
        val favoriteKeys by model.favoriteKeys.collectAsState()
        RuleEditor(draft, favoriteKeys, config, { editing = null }) { saved, pin ->
            val success = model.update { current ->
                current.copy(customRules = RulePlacement.apply(current.customRules, saved, pin))
            }
            if (success) {
                editing = null
                if ((pin || draft.id.isBlank()) && section == RuleSection.CUSTOM) resetSearch()
            }
        }
    }
    deleting?.let { rule ->
        AlertDialog(onDismissRequest = { deleting = null }, title = { Text("删除规则？") }, text = { Text(rule.value) },
            confirmButton = { TextButton({
                model.update { it.copy(customRules = it.customRules.filterNot { entry -> entry.id == rule.id }) }
                deleting = null
            }) { Text("删除") } }, dismissButton = { TextButton({ deleting = null }) { Text("取消") } })
    }
}

@Composable
@OptIn(ExperimentalMaterial3Api::class)
private fun RuleCheckSheet(config: AppConfig, close: () -> Unit, edit: (CustomRule) -> Unit) {
    val colors = MaterialTheme.colorScheme
    val keyboard = LocalFocusManager.current
    var input by remember { mutableStateOf("") }
    var result by remember(config.customRules) { mutableStateOf<RuleCheck?>(null) }
    var invalid by remember { mutableStateOf(false) }
    fun check() {
        if (input.isBlank()) return
        val value = runCatching { RuleCheck(input, config.customRules) }.getOrNull()
        invalid = value == null
        result = value
        if (value != null) {
            input = value.host
            keyboard.clearFocus()
        }
    }
    ModalBottomSheet(onDismissRequest = close, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
        containerColor = colors.surface) {
        val current = result
        val first = current?.firstEnabled
        LazyColumn(Modifier.fillMaxWidth().imePadding(), contentPadding = PaddingValues(start = 20.dp, end = 20.dp, bottom = 22.dp),
            verticalArrangement = Arrangement.spacedBy(10.dp)) {
            item {
                PanelHeader("试匹配") { TextButton(close) { Text("关闭") } }
                Muted("只检查本机自定义规则中的域名和网段，不查询 DNS，也不访问目标。")
            }
            item {
                val field: @Composable (Modifier) -> Unit = { modifier ->
                    OutlinedTextField(input, { input = it; invalid = false; result = null }, modifier,
                        shape = Compact, label = { Text("域名、IP 或网址") }, singleLine = true, isError = invalid,
                        keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri,
                            imeAction = ImeAction.Search, autoCorrectEnabled = false),
                        keyboardActions = KeyboardActions(onSearch = { check() }))
                }
                BoxWithConstraints(Modifier.fillMaxWidth()) {
                    if (maxWidth < 310.dp || LocalDensity.current.fontScale > 1.2f) {
                        Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                            field(Modifier.fillMaxWidth())
                            Button(::check, Modifier.fillMaxWidth(), enabled = input.isNotBlank()) { Text("检查") }
                        }
                    } else {
                        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            field(Modifier.weight(1f))
                            Button(::check, enabled = input.isNotBlank()) { Text("检查") }
                        }
                    }
                }
                if (invalid) Text("请输入单个域名、IP 或不含账号密码的 HTTP(S) 网址。",
                    style = MaterialTheme.typography.bodySmall, color = colors.error)
            }
            if (current != null) {
                item {
                    val title = when {
                        first != null -> "首条启用规则 #${first.index + 1} · ${first.rule.action.title}"
                        current.matches.isEmpty() -> "没有匹配的自定义规则"
                        else -> "匹配的规则均已停用"
                    }
                    Text(title, style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold)
                    if (current.host.length > 20) Text(current.host, style = MaterialTheme.typography.bodySmall,
                        fontFamily = FontFamily.Monospace, color = colors.primary)
                    Muted(when {
                        current.local -> "本地地址受局域网保护，实际连接优先直连。"
                        config.mode != RoutingMode.RULE -> "当前为${config.mode.title}模式，切换为规则模式后才按列表分流。"
                        first == null -> "后续由订阅规则或兜底策略决定。"
                        else -> "实际连接还受绕过列表和内核策略影响。"
                    })
                }
                if (current.matches.isNotEmpty()) item { Muted("匹配项 · ${current.matches.size}　点按编辑") }
                items(current.matches, key = { it.index }) { hit ->
                    val rule = hit.rule
                    Surface(onClick = { edit(rule) }, shape = Compact,
                        color = if (hit == first) colors.primaryContainer else colors.surfaceContainer) {
                        Column(Modifier.fillMaxWidth().padding(12.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                                Muted("#${hit.index + 1}  ·  ${rule.type.displayName}", Modifier.weight(1f))
                                Badge(if (rule.enabled) rule.action.title else "已停用", when {
                                    !rule.enabled -> colors.onSurfaceVariant
                                    rule.action == RuleAction.REJECT -> colors.error
                                    rule.action == RuleAction.DIRECT -> colors.secondary
                                    else -> colors.primary
                                })
                                Icon(Icons.Default.Edit, null, Modifier.padding(start = 8.dp).size(16.dp),
                                    tint = colors.onSurfaceVariant)
                            }
                            Text(rule.value, style = MaterialTheme.typography.bodyMedium, fontFamily = FontFamily.Monospace)
                            rule.target?.let { Muted("目标 · $it") }
                        }
                    }
                }
            }
        }
    }
}

@Composable
@OptIn(ExperimentalLayoutApi::class)
private fun RuleEntry(row: RuleDirectory.Row, controls: @Composable RowScope.() -> Unit = {}) {
    val colors = MaterialTheme.colorScheme
    val rule = row.rule
    val tone = when (rule.action) {
        RuleAction.DIRECT -> colors.secondary
        RuleAction.PROXY -> colors.primary
        RuleAction.REJECT -> colors.error
    }
    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            Muted("#${row.index + 1}  ·  ${rule.type.displayName}")
            FlowRow(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                Badge(rule.action.title, tone)
                if (!row.enabled) Badge("已停用", colors.onSurfaceVariant)
            }
        }
        controls()
    }
    Text(rule.value, style = MaterialTheme.typography.bodyMedium, fontWeight = FontWeight.Medium,
        fontFamily = FontFamily.Monospace, color = if (row.enabled) colors.onSurface else colors.onSurfaceVariant)
    if (!rule.target.isNullOrBlank() && rule.action == RuleAction.PROXY) Muted("出口 · ${rule.target}")
    row.overriddenBy?.let { Text("自定义规则 #${it + 1} 优先", style = MaterialTheme.typography.bodySmall, color = colors.tertiary) }
}

@Composable
private fun RuleActions(rule: CustomRule, index: Int, count: Int, model: FlyxViewModel, edit: () -> Unit, delete: () -> Unit) {
    var menu by remember(rule.id) { mutableStateOf(false) }
    fun move(destination: (Int, Int) -> Int) {
        menu = false
        model.update { current ->
            val rules = current.customRules.toMutableList()
            val from = rules.indexOfFirst { it.id == rule.id }
            if (from < 0) return@update current
            val to = destination(from, rules.lastIndex).coerceIn(rules.indices)
            rules.add(to, rules.removeAt(from))
            current.copy(customRules = rules)
        }
    }
    Box {
        IconButton({ menu = true }) { Icon(Icons.Default.MoreVert, "规则操作 ${rule.value}") }
        DropdownMenu(menu, { menu = false }) {
            DropdownMenuItem(text = { Text("编辑") }, onClick = { menu = false; edit() })
            DropdownMenuItem(text = { Text("置顶") }, enabled = index > 0, onClick = { move { _, _ -> 0 } })
            DropdownMenuItem(text = { Text("上移一位") }, enabled = index > 0, onClick = { move { i, _ -> i - 1 } })
            DropdownMenuItem(text = { Text("下移一位") }, enabled = index + 1 < count, onClick = { move { i, _ -> i + 1 } })
            DropdownMenuItem(text = { Text("移至末尾") }, enabled = index + 1 < count, onClick = { move { _, last -> last } })
            DropdownMenuItem(text = { Text("删除", color = MaterialTheme.colorScheme.error) }, onClick = { menu = false; delete() })
        }
    }
}

@Composable
private fun RuleEditor(rule: CustomRule, favoriteKeys: Set<String>, config: AppConfig, dismiss: () -> Unit, save: (CustomRule, Boolean) -> Unit) {
    var type by rememberSaveable { mutableStateOf(rule.type) }
    var value by rememberSaveable { mutableStateOf(rule.value) }
    var action by rememberSaveable { mutableStateOf(rule.action) }
    var target by rememberSaveable { mutableStateOf(rule.target) }
    var picking by rememberSaveable { mutableStateOf(false) }
    var enabled by rememberSaveable { mutableStateOf(rule.enabled) }
    var pin by rememberSaveable { mutableStateOf(false) }
    var error by rememberSaveable { mutableStateOf<String?>(null) }
    val placement = remember(config.customRules, rule.id) { RulePlacement(config.customRules, rule.id) }
    val other = remember(placement, type, value) { placement.equivalent(type, value) }
    val supported = RuleType.entries.filter { it != RuleType.PROCESS_NAME || rule.type == RuleType.PROCESS_NAME }
    var directory by remember(config, favoriteKeys) { mutableStateOf<RuleTargetDirectory?>(null) }
    LaunchedEffect(config, favoriteKeys) {
        directory = withContext(Dispatchers.Default) { RuleTargetDirectory(config, favoriteKeys) }
    }
    val targets = directory
    if (picking && targets != null) {
        RuleTargetPicker(targets, target, dismiss = { picking = false }) {
            target = it
            error = null
            picking = false
        }
        return
    }
    AlertDialog(onDismissRequest = dismiss, title = { Text(if (rule.id.isBlank()) "添加规则" else "编辑规则") },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Picker(type.displayName, supported, { type = it; error = null }, RuleType::displayName)
                Field(value, { value = it; error = null }, "规则值", keyboard = KeyboardType.Uri)
                if (other != null) Text(when {
                    !enabled -> "当前规则已停用，已有相同条件的规则 #${other + 1}。"
                    !pin && other < placement.index -> "相同条件的规则 #${other + 1} 会优先匹配。"
                    else -> "保存后，这条规则会优先于现有的 #${other + 1}。"
                }, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.tertiary)
                if (placement.index > 0) ToggleSetting("置于首位", pin, "保存位置 · #${if (pin) 1 else placement.index + 1}") {
                    pin = it
                }
                Segments("分流动作", RuleAction.entries, action, RuleAction::title) { action = it }
                if (action == RuleAction.PROXY) {
                    Muted("代理出口")
                    OutlinedButton({ picking = true }, modifier = Modifier.fillMaxWidth(), enabled = targets != null,
                        contentPadding = PaddingValues(horizontal = 14.dp, vertical = 9.dp)) {
                        Text(target?.let(CountryFlag::labeledName) ?: "默认主代理", Modifier.weight(1f),
                            maxLines = 2, overflow = TextOverflow.Ellipsis)
                        Icon(Icons.Default.Search, "选择代理出口", Modifier.size(19.dp))
                    }
                    if (targets != null && target?.let { it !in targets } == true) {
                        Text("原目标当前不可用，保留名称时会使用默认主代理。", style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.tertiary)
                    } else if (config.engine == ProxyEngine.HTTPS) Muted("仅显示当前来源兼容的 HTTPS 出口。")
                }
                if (type == RuleType.PROCESS_NAME) Muted("此规则来自桌面备份，Android 按分应用代理设置处理应用流量。")
                ToggleSetting("启用规则", enabled) { enabled = it }
                error?.let { Text(it, color = MaterialTheme.colorScheme.error) }
            }
        },
        confirmButton = { Button({
            runCatching { rule.copy(type = type, value = value, action = action, target = target, enabled = enabled).normalized() }
                .onSuccess { save(it, pin) }.onFailure { error = it.localizedMessage }
        }, enabled = value.isNotBlank() && placement.index >= 0) { Text("保存") } },
        dismissButton = { TextButton(dismiss) { Text("取消") } })
}
