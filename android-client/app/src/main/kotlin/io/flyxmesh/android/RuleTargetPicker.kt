package io.flyxmesh.android

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.selection.selectable
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Check
import androidx.compose.material.icons.automirrored.filled.List
import androidx.compose.material.icons.filled.Star
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import io.flyxmesh.android.core.CountryFlag
import io.flyxmesh.android.core.RuleTargetDirectory
import io.flyxmesh.android.core.RuleTargetDirectory.Filter

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun RuleTargetPicker(directory: RuleTargetDirectory, selected: String?, dismiss: () -> Unit, choose: (String?) -> Unit) {
    var query by rememberSaveable { mutableStateOf("") }
    var filter by rememberSaveable { mutableStateOf(Filter.ALL) }
    val active = filter.takeIf { it in directory.filters } ?: Filter.ALL
    val matches = remember(directory, active, query, selected) { directory.select(query, active, selected) }
    val colors = MaterialTheme.colorScheme
    val list = rememberLazyListState()
    LaunchedEffect(active, query) { list.scrollToItem(0) }
    ModalBottomSheet(onDismissRequest = dismiss, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
        containerColor = colors.surface) {
        Column(Modifier.fillMaxWidth().fillMaxHeight(0.89f).padding(horizontal = 18.dp).imePadding(),
            verticalArrangement = Arrangement.spacedBy(6.dp)) {
            PanelHeader("选择代理出口") { TextButton(dismiss) { Text("返回") } }
            SearchField(query, { query = it }, "节点、组名或协议", compact = "搜索出口")
            if (directory.filters.size > 1) CountFilters(directory.filters, active, {
                "${it.title} ${matches.counts[it] ?: 0}"
            }) { filter = it }
            Row(Modifier.fillMaxWidth().selectable(selected == null, role = Role.Button) { choose(null) }
                .heightIn(min = 48.dp), verticalAlignment = Alignment.CenterVertically) {
                Text("默认主代理", Modifier.weight(1f), style = MaterialTheme.typography.bodyLarge, fontWeight = FontWeight.Medium)
                if (selected == null) Icon(Icons.Default.Check, null, tint = colors.primary, modifier = Modifier.size(20.dp))
            }
            HorizontalDivider(color = colors.outlineVariant)
            LazyColumn(Modifier.fillMaxWidth().weight(1f, fill = false), state = list, contentPadding = PaddingValues(bottom = 22.dp)) {
                if (selected != null && selected !in directory) item {
                    Text("原目标「$selected」当前不可用。返回可保留名称，也可改用其他出口。",
                        Modifier.padding(vertical = 8.dp), style = MaterialTheme.typography.bodyMedium, color = colors.tertiary)
                }
                if (matches.entries.isEmpty()) item {
                    val filtered = active != Filter.ALL || query.isNotBlank()
                    Muted(if (filtered) "没有匹配的出口，试试减少关键词。" else "当前来源没有可指定的出口，可先使用默认主代理。",
                        Modifier.padding(vertical = 8.dp))
                    if (filtered) TextButton({ query = ""; filter = Filter.ALL }) { Text("清除筛选") }
                } else item {
                    Muted(if (directory.filters.size > 1) directory.source else "${directory.source} · ${matches.entries.size}",
                        Modifier.padding(vertical = 8.dp), maxLines = 2)
                }
                items(matches.entries, key = { it.name }) { entry ->
                    TargetItem(entry, selected == entry.name) { choose(entry.name) }
                    HorizontalDivider(color = colors.outlineVariant)
                }
            }
        }
    }
}

@Composable
private fun TargetItem(entry: RuleTargetDirectory.Entry, selected: Boolean, choose: () -> Unit) {
    val colors = MaterialTheme.colorScheme
    Row(Modifier.fillMaxWidth().selectable(selected, role = Role.Button, onClick = choose)
        .heightIn(min = 58.dp).padding(vertical = 10.dp), verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                if (entry.group) Icon(Icons.AutoMirrored.Filled.List, "策略组", Modifier.size(19.dp), tint = colors.primary)
                Text(if (entry.group) entry.name else CountryFlag.labeledName(entry.name), Modifier.weight(1f, fill = false),
                    style = MaterialTheme.typography.bodyMedium, fontWeight = if (selected) FontWeight.SemiBold else FontWeight.Medium)
                if (entry.favorite) Icon(Icons.Default.Star, "已收藏", Modifier.size(16.dp), tint = colors.tertiary)
            }
            Muted(entry.detail)
        }
        if (selected) Icon(Icons.Default.Check, null, Modifier.size(20.dp), tint = colors.primary)
    }
}
