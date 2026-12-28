package io.flyxmesh.android

import android.content.pm.ApplicationInfo
import android.content.pm.PackageManager
import android.os.Build
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.selection.toggleable
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.listSaver
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.core.graphics.drawable.toBitmap
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.findViewTreeLifecycleOwner
import io.flyxmesh.android.core.*
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

@Suppress("DEPRECATION")
private fun PackageManager.directory(ownPackage: String): AppDirectory {
    val applications = if (Build.VERSION.SDK_INT >= 33) {
        getInstalledApplications(PackageManager.ApplicationInfoFlags.of(0))
    } else getInstalledApplications(0)
    return AppDirectory(applications.map { app ->
        val label = runCatching { app.loadLabel(this).toString().lineSequence().first().trim().take(120) }
            .getOrNull().orEmpty().ifBlank { app.packageName }
        DeviceApp(app.packageName, label, app.flags and ApplicationInfo.FLAG_SYSTEM != 0)
    }, ownPackage)
}

// Only keep edits in the activity's saved state. A restored backup can contain thousands of package names.
private fun selectionSaver(initial: PerAppSelection) = listSaver<PerAppSelection, String>(
    save = { selection ->
        if (selection == initial) emptyList()
        else listOf(initial.mode.name, selection.mode.name) + (selection.packages - initial.packages).map { "+$it" } +
            (initial.packages - selection.packages).map { "-$it" }
    },
    restore = { saved ->
        val packages = initial.packages.toMutableSet()
        for (item in saved.drop(2)) {
            if (item.startsWith('+')) packages.add(item.drop(1)) else packages.remove(item.drop(1))
        }
        if (initial.mode.name == saved.first()) PerAppSelection(PerAppMode.valueOf(saved[1]), packages) else null
    }
)

@Composable
internal fun PerAppScreen(config: AppConfig, model: FlyxViewModel, back: () -> Unit, modifier: Modifier) {
    val context = LocalContext.current
    val owner = LocalView.current.findViewTreeLifecycleOwner()
    var generation by remember { mutableIntStateOf(0) }
    DisposableEffect(owner) {
        val observer = LifecycleEventObserver { _, event -> if (event == Lifecycle.Event.ON_RESUME) generation++ }
        owner?.lifecycle?.addObserver(observer)
        onDispose { owner?.lifecycle?.removeObserver(observer) }
    }
    var directory by remember { mutableStateOf<AppDirectory?>(null) }
    var failed by remember { mutableStateOf(false) }
    LaunchedEffect(generation) {
        failed = false
        directory = null
        val result = withContext(Dispatchers.IO) { runCatching { context.packageManager.directory(context.packageName) } }
        directory = result.getOrNull()
        failed = result.isFailure
    }
    val status by FlyxState.status.collectAsState()
    val current = remember(config.perAppMode, config.perAppPackages) { PerAppSelection(config) }
    PerAppEditor(current, directory, failed, { generation++ }, status.state != TunnelState.STOPPED, back, modifier) { draft, original, apps ->
        if (model.update(reload = draft.changesRouting(original)) { draft.applyTo(it, original, apps) }) {
            model.notify("分应用代理已保存")
            back()
        }
    }
}

@Composable
internal fun PerAppEditor(
    current: PerAppSelection, directory: AppDirectory?, failed: Boolean, retry: () -> Unit, running: Boolean,
    back: () -> Unit, modifier: Modifier, save: (PerAppSelection, PerAppSelection, AppDirectory) -> Unit
) {
    var original by remember { mutableStateOf(current) }
    var draft by rememberSaveable(stateSaver = selectionSaver(original)) { mutableStateOf(original) }
    var query by rememberSaveable { mutableStateOf("") }
    var section by rememberSaveable { mutableStateOf(AppSection.USER) }
    var confirmClose by rememberSaveable { mutableStateOf(false) }
    val focus = LocalFocusManager.current
    val colors = MaterialTheme.colorScheme
    val results = remember(directory, draft.packages, query) { directory?.filter(draft.packages, query) }
    val listState = rememberLazyListState()
    val minHeight = with(LocalDensity.current) { 380.dp.roundToPx() }
    val pinFilters by remember(listState, minHeight) {
        derivedStateOf { listState.layoutInfo.viewportSize.height >= minHeight }
    }
    val scrolled by remember { derivedStateOf { listState.firstVisibleItemIndex > 0 } }
    fun resetResults() {
        if (scrolled) listState.requestScrollToItem(1)
    }
    val changed = original != draft
    val stale = current != original
    val needsApp = draft.mode == PerAppMode.INCLUDE && results?.installedCount == 0
    val canSave = changed && !stale && !needsApp && results != null
    val message = when {
        stale -> "设置已变化，请先载入最新设置。"
        needsApp -> "请至少选择一个已安装应用。"
        running && draft.changesRouting(original) -> "保存后将重新连接 VPN。"
        else -> null
    }
    val tone = if (stale || needsApp) colors.error else colors.tertiary
    fun close() {
        focus.clearFocus()
        if (changed) confirmClose = true else back()
    }
    BackHandler(changed, ::close)
    if (confirmClose) {
        AlertDialog(onDismissRequest = { confirmClose = false }, title = { Text("放弃本次修改？") },
            text = { Text("已保存的模式和应用名单不会改变。") },
            confirmButton = { TextButton(back) { Text("放弃修改", color = colors.error) } },
            dismissButton = { TextButton({ confirmClose = false }) { Text("继续编辑") } })
    }

    Column(modifier.imePadding()) {
        Box(Modifier.padding(start = 4.dp, end = 16.dp, top = 6.dp, bottom = 4.dp)) {
            PageTitle("分应用代理", ::close) {
                Button({ if (canSave && directory != null) save(draft, original, directory) }, enabled = canSave) { Text("保存") }
            }
        }
        if (scrolled && message != null) {
            Text(message, Modifier.padding(horizontal = 16.dp), color = tone, style = MaterialTheme.typography.bodySmall)
        }
        LazyColumn(Modifier.fillMaxWidth().weight(1f), state = listState,
            contentPadding = PaddingValues(start = 16.dp, end = 16.dp, top = 6.dp, bottom = 22.dp)) {
            item("mode") {
                Panel {
                    PanelHeader("代理模式") {
                        if (stale || changed) TextButton({
                            original = current
                            draft = current
                        }) { Text(if (stale) "载入最新设置" else "还原") }
                    }
                    Segments("代理模式", PerAppMode.entries, draft.mode, { mode ->
                        when (mode) {
                            PerAppMode.OFF -> "关闭"
                            PerAppMode.EXCLUDE -> "绕过所选"
                            PerAppMode.INCLUDE -> "仅限所选"
                        }
                    }) { draft = draft.copy(mode = it) }
                    val note = when (draft.mode) {
                        PerAppMode.OFF -> "VPN 适用于所有支持的应用，保留已选名单。"
                        PerAppMode.EXCLUDE -> "所选应用使用系统网络，其他应用走 VPN。"
                        PerAppMode.INCLUDE -> "只有所选应用走 VPN，其他应用使用系统网络。"
                    }
                    Muted(note)
                    if (message != null) Text(message, color = tone, style = MaterialTheme.typography.bodySmall)
                }
            }
            if (results == null) {
                item {
                    Spacer(Modifier.height(12.dp))
                    Panel {
                        if (failed) {
                            Text("无法读取已安装应用。")
                            OutlinedButton(retry) { Text("重新读取") }
                        } else Muted("正在读取应用…")
                    }
                }
            } else {
                val filters: @Composable () -> Unit = {
                    Column(Modifier.background(colors.background).padding(top = 12.dp, bottom = 8.dp),
                        verticalArrangement = Arrangement.spacedBy(9.dp)) {
                        SearchField(query, { query = it; resetResults() }, "搜索应用名称或包名", compact = "搜索应用")
                        Segments("应用类型", AppSection.entries, section, { option ->
                            val label = when (option) {
                                AppSection.USER -> "应用"
                                AppSection.SYSTEM -> "系统"
                                AppSection.SELECTED -> "已选"
                            }
                            "$label ${results[option].size}"
                        }) { focus.clearFocus(); section = it; resetResults() }
                    }
                }
                if (pinFilters) stickyHeader("filter") { filters() }
                else item("filter") { filters() }
                if (results.unavailable.isNotEmpty()) {
                    item("unavailable") {
                        Column(Modifier.padding(bottom = 6.dp)) {
                            if (section != AppSection.SELECTED) {
                                TextButton({ section = AppSection.SELECTED; query = ""; focus.clearFocus() }) {
                                    Text("查看 ${results.unavailable.size} 个不可用的应用")
                                }
                            } else if (query.isBlank()) {
                                Muted("未安装或无法读取的应用会保留在名单中，重新安装后可生效。")
                                OutlinedButton({ draft = draft.copy(packages = draft.packages - results.unavailable) }) {
                                    Text("移除不可用项 · ${results.unavailable.size}")
                                }
                            }
                        }
                    }
                }
                val apps = results[section]
                if (apps.isEmpty()) item {
                    Panel {
                        when {
                            query.isNotBlank() -> {
                                Text("当前分类没有匹配的应用")
                                TextButton({ query = "" }) { Text("清除搜索") }
                            }
                            section == AppSection.SELECTED -> {
                                Text("还没有选择应用")
                                TextButton({ section = AppSection.USER }) { Text("选择应用") }
                            }
                            else -> Muted("此分类暂无应用")
                        }
                    }
                }
                items(apps, key = { "app:" + it.packageName }) { app ->
                    AppChoice(app, app.packageName in draft.packages, app.packageName !in results.unavailable) {
                        draft = draft.toggle(app.packageName)
                    }
                }
            }
        }
    }
}

@Composable
private fun AppChoice(app: DeviceApp, selected: Boolean, available: Boolean, toggle: () -> Unit) {
    val manager = LocalContext.current.packageManager
    val icon by produceState<ImageBitmap?>(null, app.packageName, available) {
        if (available) value = withContext(Dispatchers.IO) {
            runCatching { manager.getApplicationIcon(app.packageName).toBitmap(80, 80).asImageBitmap() }.getOrNull()
        }
    }
    val colors = MaterialTheme.colorScheme
    Surface(Modifier.fillMaxWidth().padding(vertical = 3.dp), shape = Compact,
        color = if (selected) colors.primaryContainer else colors.surface) {
        Row(Modifier.toggleable(selected, role = Role.Checkbox, onValueChange = { toggle() })
            .padding(horizontal = 13.dp, vertical = 12.dp), verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(11.dp)) {
            val image = icon
            if (available && image != null) Image(image, null, Modifier.size(36.dp))
            else Box(Modifier.size(36.dp).background(colors.surfaceContainer, Compact), contentAlignment = Alignment.Center) {
                Text(if (available) app.label.take(1) else "–", color = colors.primary, fontWeight = FontWeight.Bold)
            }
            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(3.dp)) {
                Text(app.label, style = MaterialTheme.typography.bodyMedium, fontWeight = FontWeight.SemiBold,
                    maxLines = 2, overflow = TextOverflow.Ellipsis, color = if (available) colors.onSurface else colors.tertiary)
                Muted(app.packageName, maxLines = if (available) 2 else Int.MAX_VALUE)
            }
            Checkbox(selected, onCheckedChange = null)
        }
    }
}
