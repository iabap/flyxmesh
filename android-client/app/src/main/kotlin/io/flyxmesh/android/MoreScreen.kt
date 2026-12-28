package io.flyxmesh.android

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Search
import androidx.compose.foundation.layout.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import io.flyxmesh.android.core.*

@Composable
private fun ThemeSample(theme: ThemePreference) {
    Canvas(Modifier.size(36.dp, 26.dp)) {
        val dark = Color(0xFF1D2531)
        val light = Color(0xFFF7F9FF)
        val left = if (theme == ThemePreference.DARK) dark else light
        val right = if (theme == ThemePreference.LIGHT) light else dark
        val radius = CornerRadius(5.dp.toPx())
        val split = Brush.linearGradient(
            0f to left, 0.499f to left, 0.501f to right, 1f to right,
            start = Offset.Zero, end = Offset(size.width, size.height * .55f)
        )
        drawRoundRect(split, cornerRadius = radius)
        drawRoundRect(Color(0xFF899BB7), cornerRadius = radius, style = Stroke(1.dp.toPx()))
        fun bar(color: Color, x: Int, y: Int, w: Int, h: Int) {
            drawRoundRect(color, Offset(x.dp.toPx(), y.dp.toPx()), Size(w.dp.toPx(), h.dp.toPx()),
                cornerRadius = CornerRadius(2.dp.toPx()))
        }
        bar(Color(0xFF4C75CE), 5, 5, 6, 16)
        bar(Color(0xFF7D92AF), 15, 8, 16, 3)
        bar(Color(0xFF92A6C0), 15, 15, 12, 3)
    }
}

private fun normalizeSettings(text: String) = java.text.Normalizer.normalize(text, java.text.Normalizer.Form.NFKC)
    .lowercase().replace("-", "")

private enum class SettingTopic(terms: String) {
    RULES("分流规则 路由 自定义规则 订阅规则 拦截 rule fenliuguize luyou"),
    LOGS("运行日志 日志级别 脱敏记录 排查摘要 诊断 报告 debug log yunxingrizhi"),
    ENGINE("连接与内核 切换代理内核 引擎 HTTPS Mihomo Clash sing-box Xray engine core dailineihe qiehuanneihe"),
    NETWORK("连接设置 本地代理与绕过列表 本地端口 监听端口 直连 局域网 白名单 排除 例外 HTTP SOCKS5 127.0.0.1 7890 7891 port bypass bendidaili raoguo jiantingduankou duankou"),
    PER_APP("连接设置 分应用代理 应用程序 包名 允许名单 排除名单 分流 应用白名单 VPN per app fenyingyongdaili"),
    FAILOVER("代理设置 自动故障转移 自动切换 可用性 备用节点 测速 延迟 failover fallback zidongguzhangzhuanyi zidongqiehuan"),
    INTERRUPT("代理设置 切换时断开旧连接 节点切换 中断 断开连接 interrupt qiehuan duankailianjie"),
    THEME("外观主题 深色 暗色 浅色 夜间 跟随系统 颜色 皮肤 显示 theme dark light system waiguanzhuti anse shense qianse"),
    BACKUP("配置备份与迁移 导入备份 导出备份 恢复配置 脱敏 凭据 订阅 维护 backup restore json peizhibeifen qianyi daoru daochu"),
    DELAY("延迟测试地址 节点测速 测速网址 测速地址 204 测试链接 URL ping latency test cesudizhi yanchiceshi"),
    ABOUT("关于 FlyxMesh 客户端更新 版本与内核 代理内核版本 下载 升级 安装 应用更新 检查更新 安装包 校验 发布页 APK SHA-256 version update guanyu banben gengxin shengji xiazai anzhuang");

    private val keywords = normalizeSettings(terms)

    companion object {
        fun matching(text: String): Set<SettingTopic> {
            val words = normalizeSettings(text).split(Regex("\\s+")).filter(String::isNotBlank)
            return entries.filterTo(mutableSetOf()) { topic ->
                (BuildConfig.HAS_FLYX_CORE || topic != ENGINE) && words.all { it in topic.keywords }
            }
        }
    }
}

private fun LazyListScope.settingsGroup(topics: Set<SettingTopic>, vararg choices: SettingTopic, title: String? = null,
                                         content: @Composable ColumnScope.(SettingTopic) -> Unit) {
    val visible = choices.filter { it in topics }
    if (visible.isEmpty()) return
    item(key = choices.first().name) {
        Panel {
            if (title != null) PanelHeader(title)
            visible.forEachIndexed { index, topic ->
                key(topic) {
                    if (index > 0) HorizontalDivider(color = MaterialTheme.colorScheme.outlineVariant)
                    content(topic)
                }
            }
        }
    }
}

@Composable
internal fun MoreScreen(config: AppConfig, model: FlyxViewModel, detail: (Detail) -> Unit, modifier: Modifier,
                        openBackup: () -> Unit) {
    var editNetwork by rememberSaveable { mutableStateOf(false) }
    var editDelay by rememberSaveable { mutableStateOf(false) }
    var finding by rememberSaveable { mutableStateOf(false) }
    var query by rememberSaveable { mutableStateOf("") }
    val matches = remember(query) { SettingTopic.matching(query) }
    val focus = LocalFocusManager.current
    val request = remember { FocusRequester() }
    var focusSearch by remember { mutableStateOf(false) }
    fun closeSearch() {
        focus.clearFocus()
        query = ""
        finding = false
        focusSearch = false
    }
    BackHandler(finding) { closeSearch() }
    Page(modifier) {
        item(key = "settings-header") {
            PageTitle("更多") {
                if (finding) TextButton(::closeSearch) { Text("取消") }
                else IconButton({ finding = true; focusSearch = true }) { Icon(Icons.Default.Search, "搜索设置") }
            }
        }
        if (finding) item(key = "settings-search") {
            SearchField(query, { query = it.take(128) }, "搜索设置", modifier = Modifier.focusRequester(request))
            LaunchedEffect(focusSearch) {
                if (focusSearch) {
                    request.requestFocus()
                    focusSearch = false
                }
            }
        }
        if (matches.isEmpty()) item(key = "no-settings") {
            Panel {
                PanelHeader("没有匹配的设置")
                Muted("试试“端口”“故障转移”或“主题”。")
                TextButton({ query = ""; focusSearch = true }) { Text("清空搜索") }
            }
        }
        settingsGroup(matches, SettingTopic.RULES, SettingTopic.LOGS) {
            if (it == SettingTopic.RULES) {
                SettingRow("分流规则", "自定义 ${config.customRules.count { it.enabled }} 条已启用", { detail(Detail.RULES) },
                    icon = R.drawable.settings_rules, extraDetail = "订阅 ${config.activeFeed?.rules?.size ?: 0} 条")
            } else {
                SettingRow("运行日志", onClick = { detail(Detail.LOGS) }, icon = R.drawable.settings_logs)
            }
        }
        settingsGroup(matches, SettingTopic.ENGINE, SettingTopic.NETWORK, SettingTopic.PER_APP,
            title = if (BuildConfig.HAS_FLYX_CORE) "连接与内核" else "连接设置") {
            when (it) {
                SettingTopic.ENGINE ->
                    Segments("代理内核", ProxyEngine.entries, config.engine, ProxyEngine::title, onSelect = model::chooseEngine)
                SettingTopic.NETWORK ->
                    SettingRow("本地代理与绕过列表", "HTTP\u00a0${config.settings.httpPort}", { editNetwork = true },
                        extraDetail = "SOCKS5\u00a0${config.settings.socksPort}")
                else -> {
                    val scope = if (config.perAppPackages.isEmpty()) config.perAppMode.title
                        else config.perAppMode.title + " · 已选 " + config.perAppPackages.size
                    SettingRow("分应用代理", scope, { detail(Detail.PER_APP) })
                }
            }
        }
        settingsGroup(matches, SettingTopic.FAILOVER, SettingTopic.INTERRUPT, title = "代理设置") {
            if (it == SettingTopic.FAILOVER) FailoverSetting(config, model)
            else ToggleSetting("切换时断开旧连接", config.interruptOnSwitch, onChange = model::setInterruptOnSwitch)
        }
        settingsGroup(matches, SettingTopic.THEME, title = "外观主题") {
            Segments("外观主题", ThemePreference.entries, config.theme, ThemePreference::title,
                preview = { ThemeSample(it) }) { theme ->
                model.update(reload = false) { it.copy(theme = theme) }
            }
        }
        settingsGroup(matches, SettingTopic.BACKUP, SettingTopic.DELAY) {
            if (it == SettingTopic.BACKUP) {
                SettingRow("配置备份与迁移", onClick = { focus.clearFocus(); openBackup() }, icon = R.drawable.settings_backup)
            } else {
                SettingRow("延迟测试地址", onClick = { focus.clearFocus(); editDelay = true }, icon = R.drawable.settings_delay)
            }
        }
        if (SettingTopic.ABOUT in matches) item(key = "about") { VersionPanel(config, model) }
    }
    if (editNetwork) LocalProxySettings(config, model) { editNetwork = false }
    if (editDelay) DelaySettings(config.delayTestURL, model) { editDelay = false }
}

@Composable
private fun VersionPanel(config: AppConfig, model: FlyxViewModel) {
    val versions by model.versions.collectAsState()
    val updateState by model.updateState.collectAsState()
    Panel {
        AppUpdateContent(model, updateState, summary = false)
        HorizontalDivider(color = MaterialTheme.colorScheme.outlineVariant)
        CoreVersionList(versions, config.engine)
    }
}

@Composable
internal fun FailoverSetting(config: AppConfig, model: FlyxViewModel) {
    val plan = remember(config) { FailoverPlan(config) }
    val state by FlyxState.status.collectAsState()
    val phase by remember(config) {
        derivedStateOf {
            when {
                !config.autoFailover -> ""
                !plan.enabled -> "已暂停"
                state.state != TunnelState.RUNNING -> "待连接"
                state.matchesRunningConfig(config) && state.lastError == null -> "监测中"
                else -> "等待配置生效"
            }
        }
    }
    val detail = if (phase.isEmpty()) plan.description else "$phase · ${plan.description}"
    ToggleSetting("自动故障转移", config.autoFailover, detail) { checked ->
        model.update(reload = false) { it.copy(autoFailover = checked) }
    }
}
