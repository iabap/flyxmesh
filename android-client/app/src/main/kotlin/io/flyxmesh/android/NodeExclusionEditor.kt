package io.flyxmesh.android

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import io.flyxmesh.android.core.AppConfig
import io.flyxmesh.android.core.CountryFlag
import io.flyxmesh.android.core.NodeExclusions
import io.flyxmesh.android.core.NodeFilterPreview
import io.flyxmesh.android.core.SubscriptionFeed
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext

@OptIn(ExperimentalMaterial3Api::class, ExperimentalLayoutApi::class)
@Composable
internal fun NodeExclusionEditor(
    config: AppConfig, feed: SubscriptionFeed, dismiss: () -> Unit,
    save: (original: List<String>, keywords: List<String>) -> Boolean
) {
    val colors = MaterialTheme.colorScheme
    val keyboard = LocalFocusManager.current
    var typing by remember { mutableStateOf(false) }
    val original = rememberSaveable(feed.id) { feed.excludeKeywords.toList() }
    val originalText = remember(original) { original.joinToString("\n") }
    var text by rememberSaveable(feed.id) { mutableStateOf(originalText) }
    var saveError by remember(text) { mutableStateOf(false) }
    val keywords = remember(text) { text.lines().map(String::trim).filter(String::isNotEmpty) }
    var preview by remember(config, text, feed.id) { mutableStateOf<Result<NodeFilterPreview>?>(null) }
    LaunchedEffect(config, text, feed.id) {
        delay(240)
        preview = withContext(Dispatchers.Default) { runCatching { NodeFilterPreview(config, feed.id, keywords) } }
    }
    val result = preview?.getOrNull()
    val issue = preview?.exceptionOrNull()?.localizedMessage
    ModalBottomSheet(onDismissRequest = dismiss, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
        containerColor = colors.surface) {
        Column(Modifier.fillMaxWidth().padding(horizontal = 20.dp).imePadding()) {
            PanelHeader("节点过滤") {
                TextButton(dismiss) { Text("取消") }
                Button({
                    if (result != null && result.blocked == null) {
                        if (save(original, result.keywords)) dismiss() else saveError = true
                    }
                }, enabled = result != null && result.blocked == null) { Text("保存") }
            }
            LazyColumn(Modifier.fillMaxWidth(), contentPadding = PaddingValues(top = 8.dp, bottom = 24.dp),
                verticalArrangement = Arrangement.spacedBy(10.dp)) {
                item {
                    Text(feed.name, style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold)
                    if (saveError) Text("保存失败，已保留输入。请检查此订阅是否已变更。", color = colors.error)
                }
                item {
                    Field(text, { text = it }, "排除关键词", Modifier.onFocusChanged { typing = it.hasFocus }, lines = 3)
                    Spacer(Modifier.height(5.dp))
                    Muted("每行一个关键词，匹配节点名称并忽略大小写。支持 /正则表达式/。")
                }
                item {
                    FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp), itemVerticalAlignment = Alignment.CenterVertically) {
                        for (key in NodeExclusions.preset) {
                            val selected = key in keywords
                            FlyxFilterChip(selected, {
                                keyboard.clearFocus()
                                text = (if (selected) keywords.filterNot { it == key } else keywords + key).joinToString("\n")
                            }, { Text(key) })
                        }
                    }
                    Row {
                        TextButton({ keyboard.clearFocus(); text = originalText }, enabled = text != originalText) { Text("还原") }
                        TextButton({ keyboard.clearFocus(); text = "" }, enabled = text.isNotEmpty()) { Text("清空") }
                        if (typing) TextButton({ keyboard.clearFocus() }) { Text("收起键盘") }
                    }
                }
                item {
                    HorizontalDivider(color = colors.outlineVariant)
                    Text("过滤预览", Modifier.padding(vertical = 10.dp), style = MaterialTheme.typography.titleSmall,
                        fontWeight = FontWeight.SemiBold)
                    Column(Modifier.semantics { liveRegion = LiveRegionMode.Polite }, verticalArrangement = Arrangement.spacedBy(8.dp)) {
                        when {
                            result != null -> FilterOutcome(result)
                            issue != null -> Text(issue, style = MaterialTheme.typography.bodyMedium, color = colors.error)
                            else -> Muted("正在预览…")
                        }
                    }
                }
                item { Muted("按此订阅已保存在本机的节点名称统计。过滤会隐藏节点，清空并保存即可恢复。") }
            }
        }
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun FilterOutcome(preview: NodeFilterPreview) {
    val colors = MaterialTheme.colorScheme
    FlowRow(horizontalArrangement = Arrangement.spacedBy(12.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
        Badge("隐藏 ${preview.hidden}", if (preview.hidden > 0) colors.tertiary else colors.onSurfaceVariant)
        Badge("保留 ${preview.total - preview.hidden}", colors.primary)
        Badge("恢复 ${preview.restored}", if (preview.restored > 0) colors.secondary else colors.onSurfaceVariant)
    }
    val message = when {
        preview.blocked != null -> preview.blocked
        preview.total > 0 && preview.hidden == preview.total -> "保存后，这个订阅将没有可用节点。"
        preview.selected != null -> "当前选择「${preview.selected}」将被隐藏。"
        else -> null
    }
    if (message != null) Text(message, style = MaterialTheme.typography.bodyMedium,
        color = if (preview.blocked != null) colors.error else colors.tertiary)
    FilterExamples("将隐藏", preview.hidden, preview.hiddenExamples, colors.tertiary)
    FilterExamples("将恢复", preview.restored, preview.restoredExamples, colors.secondary)
}

@Composable
private fun FilterExamples(title: String, count: Int, names: List<String>, color: Color) {
    if (names.isEmpty()) return
    Text(if (count > names.size) "$title · 前 ${names.size} 个" else title, style = MaterialTheme.typography.labelLarge, color = color)
    names.forEach { name -> Text(CountryFlag.labeledName(name), style = MaterialTheme.typography.bodyMedium) }
}
