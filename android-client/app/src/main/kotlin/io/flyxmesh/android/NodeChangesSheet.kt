package io.flyxmesh.android

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import io.flyxmesh.android.core.AppConfig
import io.flyxmesh.android.core.CountryFlag
import io.flyxmesh.android.core.NodeChangeDirectory
import io.flyxmesh.android.core.NodeChangeDirectory.Filter
import io.flyxmesh.android.core.SubscriptionFeed
import io.flyxmesh.android.core.SubscriptionNodeChanges
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun NodeChangesSheet(feed: SubscriptionFeed, config: AppConfig, close: () -> Unit, showAdded: () -> Unit) {
    val colors = MaterialTheme.colorScheme
    val keyboard = LocalFocusManager.current
    var query by rememberSaveable(feed.id) { mutableStateOf("") }
    var filter by rememberSaveable(feed.id) { mutableStateOf(Filter.ALL) }
    val changes = feed.syncNodeChanges ?: SubscriptionNodeChanges()
    val directory = remember(changes) { NodeChangeDirectory(changes) }
    val matches = remember(directory, query, filter) { directory.select(query, filter) }
    val active = feed.id == config.activeFeedID
    val count = remember(config, changes) {
        val added = changes.added.toSet()
        if (active) config.activeProfiles.count { it.name in added } else 0
    }
    val time = remember(feed.syncedAt) {
        feed.syncedAt?.let {
            SimpleDateFormat("M月d日 HH:mm", Locale.SIMPLIFIED_CHINESE).format(Date(((it + 978307200) * 1000).toLong()))
        }
    }
    ModalBottomSheet(onDismissRequest = close, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
        containerColor = colors.surface) {
        LazyColumn(Modifier.fillMaxWidth().imePadding(), contentPadding = PaddingValues(start = 20.dp, end = 20.dp, bottom = 20.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp)) {
            item {
                PanelHeader("节点变化") { TextButton(close) { Text("关闭") } }
                Text(feed.name, style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold)
                if (time != null) Muted("上次同步 · $time")
            }
            if (count > 0) item {
                OutlinedButton({ keyboard.clearFocus(); showAdded() }, Modifier.fillMaxWidth()) {
                    Text("查看当前内核的新增节点 · $count")
                }
            } else if (changes.added.isNotEmpty()) item {
                Muted(if (active) "当前内核或节点过滤条件下没有新增节点。" else "启用此订阅后，可在节点页筛选新增线路。")
            }
            item { Muted("对比上次成功同步前后所有内核的节点名称。同名节点的配置更新不计入变化。") }
            if (directory.rows.isNotEmpty()) {
                item { SearchField(query, { query = it }, "搜索节点名称，空格组合", compact = "搜索节点") }
                item {
                    CountFilters(Filter.entries, filter, { "${it.title} ${matches.counts[it] ?: 0}" }) {
                        filter = if (it == filter) Filter.ALL else it
                    }
                }
            }
            if (directory.rows.isEmpty()) item { Muted("上次同步节点名单无变化") }
            else if (matches.rows.isEmpty()) item {
                Muted("没有匹配的节点变化")
                TextButton({ keyboard.clearFocus(); query = ""; filter = Filter.ALL }) { Text("清除筛选") }
            }
            items(matches.rows, key = { it.id }) { row ->
                val tone = if (row.kind == Filter.ADDED) colors.secondary else colors.error
                val name = remember(row.name) { CountryFlag.labeledName(row.name) }
                val label: @Composable () -> Unit = {
                    SelectionContainer {
                        Text(name, style = MaterialTheme.typography.bodyMedium, fontWeight = FontWeight.Medium)
                    }
                }
                HorizontalDivider(color = colors.outlineVariant)
                if (LocalDensity.current.fontScale > 1.25f) {
                    Column(Modifier.padding(vertical = 8.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                        Badge(row.kind.title, tone)
                        label()
                    }
                } else {
                    Row(Modifier.fillMaxWidth().heightIn(min = 44.dp).padding(top = 6.dp), verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                        Badge(row.kind.title, tone)
                        label()
                    }
                }
            }
        }
    }
}
