package io.flyxmesh.android

import android.content.pm.ApplicationInfo
import android.content.pm.PackageManager
import android.os.Build
import androidx.compose.foundation.Image
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.items
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.MoreVert
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import androidx.core.graphics.drawable.toBitmap
import io.flyxmesh.android.core.*
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.text.DateFormat
import java.util.Date

@Composable
internal fun MoreScreen(config: AppConfig, model: FlyxViewModel, detail: (Detail) -> Unit, modifier: Modifier) {
    var editNetwork by rememberSaveable { mutableStateOf(false) }
    val versions by model.versions.collectAsState()
    val updateState by model.updateState.collectAsState()
    val context = LocalContext.current
    Page(modifier) {
        item { PageTitle("更多") }
        item {
            Panel {
                PanelHeader("外观")
                Segments(ThemePreference.entries, config.theme, ThemePreference::title) { theme ->
                    model.update(reload = false) { it.copy(theme = theme) }
                }
            }
        }
        item {
            Panel {
                PanelHeader("代理设置")
                SettingRow("本地代理端口和绕过列表", "HTTP ${config.settings.httpPort}  ·  SOCKS ${config.settings.socksPort}", { editNetwork = true })
                HorizontalDivider(color = MaterialTheme.colorScheme.outlineVariant)
                SettingRow("自动故障转移", "测试备用节点并在当前节点不可用时切换") {
                    Switch(config.autoFailover, { checked -> model.update(reload = false) { it.copy(autoFailover = checked) } })
                }
                HorizontalDivider(color = MaterialTheme.colorScheme.outlineVariant)
                SettingRow("切换节点自动打断旧长连接") {
                    Switch(config.interruptOnSwitch, model::setInterruptOnSwitch)
                }
                HorizontalDivider(color = MaterialTheme.colorScheme.outlineVariant)
                SettingRow("分应用代理", config.perAppMode.title, { detail(Detail.PER_APP) })
                HorizontalDivider(color = MaterialTheme.colorScheme.outlineVariant)
                SettingRow("自定义规则", "${config.customRules.count { it.enabled }} 条已启用", { detail(Detail.RULES) })
                HorizontalDivider(color = MaterialTheme.colorScheme.outlineVariant)
                SettingRow("实时日志", onClick = { detail(Detail.LOGS) })
            }
        }
        item {
            Panel {
                PanelHeader("版本与内核") {
                    TextButton({ model.checkUpdates(silent = false) },
                        enabled = updateState.phase != UpdatePhase.CHECKING && updateState.phase != UpdatePhase.DOWNLOADING && updateState.phase != UpdatePhase.VERIFYING) {
                        Text(if (updateState.phase == UpdatePhase.CHECKING) "检查中…" else "检查更新")
                    }
                }
                SettingRow("FlyxMesh v${BuildConfig.VERSION_NAME}", if (BuildConfig.HAS_FLYX_CORE) "Android · 全内核" else "Android · HTTPS 版")
                val info = updateState.info
                when (updateState.phase) {
                    UpdatePhase.UP_TO_DATE -> Muted("已是最新版本")
                    UpdatePhase.ERROR -> updateState.error?.let { Text(it, color = MaterialTheme.colorScheme.error, style = MaterialTheme.typography.bodySmall) }
                    UpdatePhase.AVAILABLE, UpdatePhase.DOWNLOADING, UpdatePhase.VERIFYING, UpdatePhase.READY -> if (info != null) {
                        HorizontalDivider(color = MaterialTheme.colorScheme.outlineVariant)
                        Text("最新版本 ${info.version}" + if (info.size > 0) " · ${byteCount(info.size)}" else "", fontWeight = FontWeight.SemiBold)
                        if (info.notes.isNotBlank()) Muted(info.notes.take(280), maxLines = 6)
                        if (updateState.phase == UpdatePhase.DOWNLOADING || updateState.phase == UpdatePhase.VERIFYING) {
                            if (updateState.phase == UpdatePhase.DOWNLOADING && updateState.totalBytes > 0) {
                                LinearProgressIndicator(
                                    progress = { (updateState.downloadedBytes.toFloat() / updateState.totalBytes.toFloat()).coerceIn(0f, 1f) },
                                    modifier = Modifier.fillMaxWidth()
                                )
                                Muted("正在下载 ${byteCount(updateState.downloadedBytes)} / ${byteCount(updateState.totalBytes)}")
                            } else {
                                LinearProgressIndicator(Modifier.fillMaxWidth())
                                Muted(if (updateState.phase == UpdatePhase.VERIFYING) "正在校验 SHA-256…" else "正在准备下载…")
                            }
                        }
                        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            if (updateState.phase == UpdatePhase.READY) {
                                Button(model::installDownloadedApk) { Text("立即安装") }
                            } else if (updateState.phase == UpdatePhase.AVAILABLE && info.downloadUrl != null) {
                                Button(model::downloadAndInstallUpdate) { Text("下载并安装") }
                            }
                            TextButton({ AppUpdater.openReleasePage(context, info.releaseUrl) }) { Text("打开发布页") }
                        }
                    }
                    else -> Unit
                }
                HorizontalDivider(color = MaterialTheme.colorScheme.outlineVariant)
                versions.forEach { (engine, version) -> SettingRow(engine.title, version) }
            }
        }
    }
    if (editNetwork) {
        var http by rememberSaveable { mutableStateOf(config.settings.httpPort.toString()) }
        var socks by rememberSaveable { mutableStateOf(config.settings.socksPort.toString()) }
        var bypass by rememberSaveable { mutableStateOf(config.settings.proxyBypass) }
        var error by rememberSaveable { mutableStateOf<String?>(null) }
        AlertDialog(onDismissRequest = { editNetwork = false }, title = { Text("本地代理") },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Field(http, { http = it }, "HTTP / Mixed 端口", keyboard = KeyboardType.Number)
                    Field(socks, { socks = it }, "SOCKS 端口", keyboard = KeyboardType.Number)
                    Field(bypass, { bypass = it }, "绕过列表（每行一个）", lines = 3)
                    Muted("例如 *.example.com、192.168.1.0/24")
                    error?.let { Text(it, color = MaterialTheme.colorScheme.error) }
                }
            },
            confirmButton = { Button({
                val ports = http.toIntOrNull() to socks.toIntOrNull()
                if (ports.first !in 1..65535 || ports.second !in 1..65535 || ports.first == ports.second) {
                    error = "端口必须介于 1–65535 且不能相同"
                } else if (bypass.length > 4096 || RuleEngine.bypassEntries(bypass).any {
                    it != "<local>" && !it.matches(Regex("[A-Za-z0-9.*?_:/\\[\\]-]+"))
                }) error = "绕过列表包含无效的地址"
                else {
                    model.update { it.copy(settings = it.settings.copy(httpPort = requireNotNull(ports.first),
                        socksPort = requireNotNull(ports.second), proxyBypass = RuleEngine.bypassEntries(bypass).joinToString(";"))) }
                    editNetwork = false
                }
            }) { Text("保存") } }, dismissButton = { TextButton({ editNetwork = false }) { Text("取消") } })
    }
}

private data class InstalledApp(val packageName: String, val label: String, val system: Boolean)

@Suppress("DEPRECATION")
@Composable
internal fun PerAppScreen(config: AppConfig, model: FlyxViewModel, back: () -> Unit, modifier: Modifier) {
    var query by rememberSaveable { mutableStateOf("") }
    var systemApps by rememberSaveable { mutableStateOf(false) }
    val context = LocalContext.current
    val packageManager = context.packageManager
    val packages by produceState<List<InstalledApp>?>(null, packageManager) {
        value = withContext(Dispatchers.IO) {
            val applications = if (Build.VERSION.SDK_INT >= 33) {
                packageManager.getInstalledApplications(PackageManager.ApplicationInfoFlags.of(0))
            } else packageManager.getInstalledApplications(0)
            applications.filterNot { it.packageName == context.packageName }.map {
                InstalledApp(it.packageName, it.loadLabel(packageManager).toString(), it.flags and ApplicationInfo.FLAG_SYSTEM != 0)
            }.sortedWith(compareBy({ it.label.lowercase() }, { it.packageName }))
        }
    }
    val selected = config.perAppPackages.toSet()
    val list = packages.orEmpty().filter { (systemApps || !it.system || it.packageName in selected) &&
        (it.label.contains(query, true) || it.packageName.contains(query, true)) }
    Page(modifier) {
        item { PageTitle("分应用代理", back) }
        item {
            Panel {
                PanelHeader("代理模式") { Badge("已选 ${selected.size}") }
                Picker(config.perAppMode.title, PerAppMode.entries, { mode ->
                    model.update { it.copy(perAppMode = mode) }
                }, PerAppMode::title)
                Muted(when (config.perAppMode) {
                    PerAppMode.OFF -> "为所有支持的应用启用 VPN"
                    PerAppMode.EXCLUDE -> "所选应用直接使用系统网络"
                    PerAppMode.INCLUDE -> "仅将所选应用加入 VPN"
                })
                Field(query, { query = it }, "搜索应用名称或包名")
                SettingRow("显示系统应用") { Switch(systemApps, { systemApps = it }) }
                if (config.perAppMode == PerAppMode.INCLUDE && selected.isEmpty()) {
                    Text("请至少选择一个应用后再连接", color = MaterialTheme.colorScheme.error, style = MaterialTheme.typography.labelMedium)
                }
            }
        }
        if (packages == null) item { Panel { Text("正在读取应用…") } }
        else if (list.isEmpty()) item { Panel { Text("没有匹配的应用") } }
        items(list, key = { it.packageName }) { app ->
            val icon by produceState<ImageBitmap?>(null, app.packageName) {
                value = withContext(Dispatchers.IO) {
                    runCatching { packageManager.getApplicationIcon(app.packageName).toBitmap(64, 64).asImageBitmap() }.getOrNull()
                }
            }
            fun toggle(checked: Boolean) {
                model.update { next -> next.copy(perAppPackages = if (checked) (next.perAppPackages + app.packageName).distinct()
                    else next.perAppPackages - app.packageName) }
            }
            Panel {
                Row {
                    val image = icon
                    if (image != null) Image(image, null, Modifier.padding(end = 10.dp, top = 5.dp).size(36.dp))
                    SettingRow(app.label, app.packageName, { toggle(app.packageName !in selected) }) {
                        Checkbox(app.packageName in selected, ::toggle)
                    }
                }
            }
        }
    }
}

@Composable
internal fun RulesScreen(config: AppConfig, model: FlyxViewModel, back: () -> Unit, modifier: Modifier,
                         focus: ConnectionRule? = null) {
    var editing by remember(focus) {
        mutableStateOf(focus?.let { reference ->
            config.customRules.firstOrNull { it.id == reference.customID && reference.matches(it.type, it.value) }
        })
    }
    var deleting by remember { mutableStateOf<CustomRule?>(null) }
    val rules = config.customRules
    val feedRules = config.activeFeed?.rules.orEmpty()
    val disabled = config.disabledFeedRuleSignatures
    val overrides = rules.filter { it.enabled }.groupBy { ruleSignature(it.type, it.value) }
    val targets = config.activeGroups.map { it.name } + config.activeProfiles.map { it.name }.takeIf { config.activeFeed != null }.orEmpty()
    fun fallbackTitle(item: RuleFallback) = when (item) {
        RuleFallback.FEED -> "跟随订阅"; RuleFallback.DIRECT -> "直连"; RuleFallback.PROXY -> "代理"
    }
    Page(modifier) {
        item {
            PageTitle("自定义规则", back) {
                FilledTonalIconButton({ editing = CustomRule(type = RuleType.DOMAIN_SUFFIX, value = "", action = RuleAction.PROXY, enabled = true) }) {
                    Icon(Icons.Default.Add, "添加规则")
                }
            }
        }
        if (focus?.feedID != null) {
            item {
                Panel {
                    PanelHeader("订阅中的匹配规则")
                    config.feeds.firstOrNull { it.id == focus.feedID }?.rules
                        ?.filter { focus.matches(it.type, it.value) }.orEmpty().forEach { rule ->
                        SettingRow(rule.value, listOfNotNull(rule.type.label, rule.target ?: rule.action.title).joinToString(" · "))
                    }
                }
            }
        }
        item {
            Panel {
                PanelHeader("默认动作") {
                    Picker(fallbackTitle(config.ruleFallback), RuleFallback.entries, { value ->
                        model.update { it.copy(ruleFallback = value) }
                    }, ::fallbackTitle)
                }
                Muted("规则模式按列表顺序匹配。自定义规则优先于订阅规则。")
            }
        }
        if (rules.isEmpty()) item { Panel { Muted("暂无自定义规则") } }
        items(rules, key = { it.id }) { rule ->
            var menu by remember { mutableStateOf(false) }
            Panel {
                SettingRow(rule.value, listOfNotNull(rule.type.label, rule.action.title, rule.target).joinToString(" · ")) {
                    Switch(rule.enabled, { enabled ->
                        model.update { config -> config.copy(customRules = config.customRules.map {
                            if (it.id == rule.id) it.copy(enabled = enabled) else it
                        }) }
                    })
                    Box {
                        IconButton({ menu = true }) { Icon(Icons.Default.MoreVert, "规则操作") }
                        DropdownMenu(menu, { menu = false }) {
                            DropdownMenuItem(text = { Text("编辑") }, onClick = { menu = false; editing = rule })
                            DropdownMenuItem(text = { Text("上移") }, enabled = rules.indexOf(rule) > 0, onClick = {
                                menu = false
                                model.update { config ->
                                    val ordered = config.customRules.toMutableList()
                                    val index = ordered.indexOfFirst { it.id == rule.id }
                                    if (index > 0) ordered.add(index - 1, ordered.removeAt(index))
                                    config.copy(customRules = ordered)
                                }
                            })
                            DropdownMenuItem(text = { Text("删除") }, onClick = { menu = false; deleting = rule })
                        }
                    }
                }
            }
        }
        if (feedRules.isNotEmpty()) item { PanelHeader("订阅规则") }
        items(feedRules) { rule ->
            val signature = rule.signature()
            val isDisabled = signature in disabled
            val override = overrides[signature]?.firstOrNull()
            Panel {
                SettingRow(rule.value, listOf(rule.type.label, rule.target ?: rule.action.title).joinToString(" · "))
                if (isDisabled) Badge("已停用", MaterialTheme.colorScheme.error)
                if (override != null) Badge("已被自定义规则覆写", MaterialTheme.colorScheme.secondary)
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    TextButton({ model.setFeedRuleDisabled(rule, !isDisabled) }) { Text(if (isDisabled) "恢复" else "停用") }
                    TextButton({
                        editing = override ?: rules.firstOrNull { ruleSignature(it.type, it.value) == signature }?.copy(enabled = true)
                            ?: CustomRule(type = rule.type, value = rule.value, action = rule.action, enabled = true, target = rule.target)
                    }) { Text("覆写") }
                }
            }
        }
    }
    editing?.let { rule -> RuleEditor(rule, targets.distinct(), config.engine, { editing = null }) { saved ->
        model.update { config ->
            val updated = if (rule.id.isBlank()) config.customRules + saved.copy(id = ProxyProfile.newID())
                else config.customRules.map { if (it.id == rule.id) saved else it }
            config.copy(customRules = updated)
        }
        editing = null
    } }
    deleting?.let { rule ->
        AlertDialog(onDismissRequest = { deleting = null }, title = { Text("删除规则？") }, text = { Text(rule.value) },
            confirmButton = { TextButton({
                model.update { it.copy(customRules = it.customRules.filterNot { entry -> entry.id == rule.id }) }
                deleting = null
            }) { Text("删除") } }, dismissButton = { TextButton({ deleting = null }) { Text("取消") } })
    }
}

@Composable
private fun RuleEditor(rule: CustomRule, targets: List<String>, engine: ProxyEngine, dismiss: () -> Unit, save: (CustomRule) -> Unit) {
    var type by rememberSaveable { mutableStateOf(rule.type) }
    var value by rememberSaveable { mutableStateOf(rule.value) }
    var action by rememberSaveable { mutableStateOf(rule.action) }
    var target by rememberSaveable { mutableStateOf(rule.target) }
    var error by rememberSaveable { mutableStateOf<String?>(null) }
    val supported = RuleType.entries.filter { it != RuleType.PROCESS_NAME || rule.type == RuleType.PROCESS_NAME }
    AlertDialog(onDismissRequest = dismiss, title = { Text(if (rule.id.isBlank()) "添加规则" else "编辑规则") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Picker(type.label, supported, { type = it }, RuleType::label)
                Field(value, { value = it }, "规则值")
                Segments(RuleAction.entries, action, RuleAction::title) { action = it }
                if (action == RuleAction.PROXY) {
                    Muted("目标策略组/出口")
                    Picker(target ?: "默认主代理", listOf(null) + targets, { target = it }) { it ?: "默认主代理" }
                    if (target != null && target !in targets) Muted("当前来源没有此目标，运行时使用默认主代理。")
                    if (engine == ProxyEngine.HTTPS) Muted("HTTPS 内核支持指定 HTTPS 出口，策略组目标使用默认主代理。")
                }
                if (type == RuleType.PROCESS_NAME) Muted("此规则来自桌面备份，Android 按分应用代理设置处理应用流量。")
                error?.let { Text(it, color = MaterialTheme.colorScheme.error) }
            }
        },
        confirmButton = { Button({
            runCatching { rule.copy(type = type, value = value, action = action, target = target).normalized() }
                .onSuccess(save).onFailure { error = it.localizedMessage }
        }) { Text("保存") } }, dismissButton = { TextButton(dismiss) { Text("取消") } })
}

@Composable
internal fun LogsScreen(back: () -> Unit, modifier: Modifier) {
    val logs by FlyxState.logs.collectAsState()
    var level by rememberSaveable { mutableStateOf("全部") }
    var search by rememberSaveable { mutableStateOf("") }
    val context = LocalContext.current
    val visible = logs.filter { (level == "全部" || it.level.equals(level, true)) && it.message.contains(search, true) }.asReversed()
    fun line(item: LogEntry) = "${DateFormat.getTimeInstance(DateFormat.MEDIUM).format(Date(item.whenMillis))}  ${item.level.uppercase()}  ${item.message}"
    Page(modifier) {
        item {
            PageTitle("实时日志", back) { TextButton(FlyxState::clearLogs, enabled = logs.isNotEmpty()) { Text("清空") } }
        }
        item {
            Panel {
                Field(search, { search = it }, "搜索日志")
                Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                    Picker(level, listOf("全部", "INFO", "WARN", "ERROR", "DEBUG"), { level = it }) { it }
                    TextButton({ context.copyText("FlyxMesh 日志", visible.joinToString("\n", transform = ::line)) },
                        enabled = visible.isNotEmpty()) { Text("复制") }
                }
            }
        }
        if (visible.isEmpty()) item { Panel { Muted("暂无日志") } }
        items(visible) { item ->
            Panel {
                Text(line(item), fontFamily = FontFamily.Monospace, style = MaterialTheme.typography.bodySmall,
                    fontWeight = FontWeight.Medium, color = if (item.level == "error") MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.onSurface)
            }
        }
    }
}
