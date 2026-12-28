package io.flyxmesh.android

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Check
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import io.flyxmesh.android.core.*

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun QuickNodeSheet(selection: QuickNodeSelection, model: FlyxViewModel, dismiss: () -> Unit, all: () -> Unit,
                            current: String? = selection.currentID, busy: Boolean = false) {
    val colors = MaterialTheme.colorScheme
    val large = LocalDensity.current.fontScale > 1.25f
    var query by remember { mutableStateOf("") }
    val list = rememberLazyListState()
    val visible = remember(selection, query) { selection.matching(query) }
    val starred by model.favoriteKeys.collectAsState()
    val testing by model.testing.collectAsState()
    val delays by model.delays.collectAsState()
    LaunchedEffect(query) { list.scrollToItem(0) }
    ModalBottomSheet(onDismissRequest = dismiss, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
        containerColor = colors.surface) {
        Column(Modifier.fillMaxWidth().padding(horizontal = 20.dp).padding(bottom = 12.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text("快捷切换", Modifier.weight(1f), style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.Bold)
                TextButton({ dismiss(); all() }) { Text("全部节点") }
            }
            val source = selection.source
            val scope = selection.group?.name ?: source.activeFeed?.name ?: "手动节点"
            Muted("$scope · ${visible.size} / ${selection.nodes.size}", maxLines = 2)
            if (busy) Muted("正在连接，请稍后再切换节点")
            if (selection.nodes.size > 8) SearchField(query, { query = it }, "搜索节点、协议或地址", compact = "搜索节点")
            val panel = if (selection.nodes.size > 8) Modifier.fillMaxHeight(.65f) else Modifier.weight(1f, fill = false)
            LazyColumn(panel.fillMaxWidth(),
                state = list, verticalArrangement = Arrangement.spacedBy(6.dp)) {
                if (visible.isEmpty()) item {
                    Muted("没有匹配的节点，试试更短的关键词。", Modifier.padding(vertical = 16.dp))
                }
                items(visible, key = { it.id }) { node ->
                    val active = node.id == current
                    val title = source.nodeLabels.title(node)
                    val favorite = node.favoriteKey(source.engine) in starred
                    Surface(shape = Compact, color = if (active) colors.primaryContainer else colors.surfaceContainer) {
                        Row(Modifier.fillMaxWidth().semantics { selected = active },
                            verticalAlignment = Alignment.CenterVertically) {
                            Row(Modifier.weight(1f)
                                .clickable(!active && !busy, role = Role.Button, onClickLabel = "切换到此节点") {
                                    if (model.chooseQuickNode(selection, node)) dismiss()
                                }
                                .heightIn(min = 64.dp).padding(horizontal = 12.dp, vertical = 10.dp),
                                horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
                                Text(CountryFlag.flag(node.name), style = MaterialTheme.typography.titleLarge)
                                Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                                    Text(CountryFlag.unflaggedName(title), style = MaterialTheme.typography.titleSmall,
                                        fontWeight = FontWeight.SemiBold, maxLines = 2, overflow = TextOverflow.Ellipsis)
                                    if (source.nodeLabels[node.id] != null) NodeEndpoint(node)
                                    Muted(listOfNotNull(node.protocolName.ifBlank { "https" }.uppercase(), node.lineType.takeIf { it.isNotBlank() },
                                        "当前".takeIf { active }).joinToString(" · "), maxLines = 2)
                                    if (large) NodeLatency(delays[node.id], node.id in testing)
                                }
                                if (!large) NodeLatency(delays[node.id], node.id in testing)
                                if (active) Icon(Icons.Default.Check, null, Modifier.size(16.dp), tint = colors.primary)
                            }
                            FavoriteButton(title, favorite) { model.toggleFavorite(node) }
                        }
                    }
                }
            }
        }
    }
}
