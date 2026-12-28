package io.flyxmesh.android

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Delete
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import io.flyxmesh.android.core.*
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

private class LogPreview(val summary: String, snapshot: LogSnapshot) {
    val details by lazy { summary + "\n\n" + snapshot.redactedLines() }
}
private val levels = listOf(null, "ERROR", "WARN", "INFO", "DEBUG")

@OptIn(ExperimentalLayoutApi::class)
@Composable
internal fun LogsScreen(back: () -> Unit, modifier: Modifier, notify: (String) -> Unit) {
    val logs by FlyxState.logs.collectAsState()
    var paused by remember { mutableStateOf<List<LogEntry>?>(null) }
    var level by rememberSaveable { mutableStateOf<String?>(null) }
    var search by rememberSaveable { mutableStateOf("") }
    var since by rememberSaveable { mutableStateOf<Long?>(null) }
    var preview by remember { mutableStateOf<LogPreview?>(null) }
    var clearing by remember { mutableStateOf(false) }
    val entries = paused ?: logs
    val result = remember(entries, search, level, since) { LogSnapshot(entries, search, level, since) }
    val time = remember { SimpleDateFormat("HH:mm:ss", Locale.getDefault()) }
    val filtering = search.isNotBlank() || level != null || since != null
    fun reset() {
        level = null
        search = ""
        since = null
    }

    Page(modifier) {
        item {
            PageTitle("运行日志", back) {
                IconButton({ paused = if (paused == null) logs else null }) {
                    if (paused == null) Icon(painterResource(R.drawable.pause_refresh), "暂停刷新")
                    else Icon(Icons.Default.PlayArrow, "继续刷新", tint = MaterialTheme.colorScheme.primary)
                }
                IconButton({ clearing = true }, enabled = logs.isNotEmpty()) { Icon(Icons.Default.Delete, "清空日志") }
            }
        }
        item {
            Panel {
                SearchField(search, { search = it }, "搜索日志，空格组合关键词", compact = "搜索日志")
                CountFilters(levels, level, { key ->
                    val count = if (key == null) result.matched else result.counts[key] ?: 0
                    "${logLevelTitle(key)} $count"
                }) { level = it }
                FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    TextButton({
                        if (since == null) {
                            since = System.currentTimeMillis()
                            paused = null
                        } else since = null
                    }) { Text(since?.let { "${time.format(Date(it))} 起 · 重置" } ?: "从现在看") }
                    TextButton({
                        val config = FlyxState.config.value
                        val state = FlyxState.status.value.fresh()
                        val header = "FlyxMesh Android ${BuildConfig.VERSION_NAME}\n" +
                            "${config.engine.title} · ${config.mode.title} · ${state.state.label}\n"
                        val summary = header + result.summary()
                        preview = LogPreview(summary, result)
                    }) { Text("预览诊断报告") }
                }
                result.latestIssue?.let { (entry, issue) ->
                    HorizontalDivider(color = MaterialTheme.colorScheme.outlineVariant)
                    Text("最近异常 · ${issue.label} · ${time.format(Date(entry.whenMillis))}",
                        style = MaterialTheme.typography.labelMedium, color = MaterialTheme.colorScheme.tertiary)
                    Muted(issue.advice)
                }
            }
        }
        item {
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                Text("日志记录", style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold)
                Spacer(Modifier.weight(1f))
                if (paused != null) Badge("已暂停", MaterialTheme.colorScheme.tertiary)
                Spacer(Modifier.width(8.dp))
                Muted("${result.visible.size} 条")
            }
        }
        if (result.visible.isEmpty()) item {
            Panel {
                Muted(when {
                    since != null -> "所选时间内还没有匹配的记录。"
                    filtering -> "没有匹配的日志。可更换关键词或清除筛选。"
                    paused != null -> "列表已暂停，继续刷新以查看新日志。"
                    else -> "暂无日志。连接代理或同步订阅后，运行信息会显示在这里。"
                })
                if (filtering) OutlinedButton(::reset) { Text("清除筛选") }
            }
        }
        items(result.visible) { entry ->
            Panel {
                val key = entry.level.uppercase()
                val color = when (key) {
                    "ERROR" -> MaterialTheme.colorScheme.error
                    "WARN" -> MaterialTheme.colorScheme.tertiary
                    "INFO" -> MaterialTheme.colorScheme.primary
                    else -> MaterialTheme.colorScheme.onSurfaceVariant
                }
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text(time.format(Date(entry.whenMillis)), style = MaterialTheme.typography.labelMedium,
                        fontFamily = FontFamily.Monospace, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    Badge(logLevelTitle(key), color)
                }
                SelectionContainer {
                    Text(entry.message, fontFamily = FontFamily.Monospace, style = MaterialTheme.typography.bodySmall)
                }
            }
        }
    }
    if (clearing) AlertDialog(onDismissRequest = { clearing = false }, title = { Text("清空全部日志？") },
        text = { Text("这会清除本机所有运行日志，包括筛选范围外的记录。") },
        confirmButton = {
            TextButton({
                FlyxState.clearLogs()
                paused = null
                reset()
                clearing = false
            }) { Text("清空", color = MaterialTheme.colorScheme.error) }
        }, dismissButton = { TextButton({ clearing = false }) { Text("取消") } })
    preview?.let { report -> LogPreviewDialog(report, notify) { preview = null } }
}

@Composable
private fun LogPreviewDialog(report: LogPreview, notify: (String) -> Unit, close: () -> Unit) {
    val context = LocalContext.current
    var details by remember { mutableStateOf(false) }
    val text = if (details) report.details else report.summary
    AlertDialog(onDismissRequest = close, title = { Text("诊断报告") }, text = {
        Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
            Segments("报告范围", listOf(false, true), details, { if (it) "脱敏记录" else "排查摘要" }) { details = it }
            Muted(if (details) "包含当前筛选出的日志，可能仍有域名和节点名称。分享前请检查。"
                else "只包含运行状态、当前筛选统计和异常分类。")
            SelectionContainer {
                key(details) {
                    Text(text, modifier = Modifier.verticalScroll(rememberScrollState()),
                        fontFamily = FontFamily.Monospace, style = MaterialTheme.typography.bodySmall)
                }
            }
        }
    }, confirmButton = {
        TextButton({
            context.copyText("FlyxMesh 诊断报告", text, sensitive = true)
            notify(if (details) "已复制脱敏记录" else "已复制排查摘要")
            close()
        }) { Text(if (details) "复制记录" else "复制摘要") }
    }, dismissButton = { TextButton(close) { Text("关闭") } })
}
