package io.flyxmesh.android

import android.net.Uri
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.KeyboardArrowDown
import androidx.compose.material.icons.filled.Lock
import androidx.compose.material.icons.filled.Warning
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.window.SecureFlagPolicy
import io.flyxmesh.android.core.AppConfig
import io.flyxmesh.android.core.LocalImportPlan
import io.flyxmesh.android.core.SubscriptionFormat
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch

@OptIn(ExperimentalLayoutApi::class)
@Composable
internal fun LocalImportDialog(model: FlyxViewModel, config: AppConfig, offline: Boolean, dismiss: () -> Unit) {
    val draft = if (offline) model.offlineDraft else model.shareDraft
    val text by draft.collectAsState()
    var name by remember { mutableStateOf("") }
    var format by rememberSaveable { mutableStateOf<SubscriptionFormat?>(null) }
    var editing by remember { mutableStateOf(false) }
    var plan by remember { mutableStateOf<LocalImportPlan?>(null) }
    var activate by remember { mutableStateOf(false) }
    var checking by remember { mutableStateOf(false) }
    var saving by remember { mutableStateOf(false) }
    var message by remember { mutableStateOf<String?>(null) }
    val scroll = rememberScrollState()
    val scope = rememberCoroutineScope()
    val paste = rememberPaste()
    val colors = MaterialTheme.colorScheme
    val current = plan
    val stale = current?.isCurrent(config) == false
    val hasText = text.isNotEmpty()
    val title = if (current != null) "导入预览" else if (offline) "离线导入" else "粘贴分享链接"

    fun inspect(content: String, file: Uri? = null) {
        if (checking || saving) return
        checking = true
        editing = false
        message = null
        plan = null
        scope.launch {
            try {
                val document = if (file == null) content else model.readLocalFile(file)
                draft.value = document
                val review = model.previewLocalImport(document, offline, format, name)
                activate = review.activateInitially
                plan = review
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (_: Exception) {
                message = if (file != null) "无法读取配置，请检查文件格式、UTF-8 编码和大小。"
                    else if (offline) "未识别到完整配置，请核对订阅格式和内容。"
                    else "未识别到节点。请粘贴分享链接或 Base64，每条链接单独一行。"
            } finally {
                checking = false
            }
        }
    }

    fun save(review: LocalImportPlan) {
        if (saving) return
        message = null
        saving = true
        scope.launch {
            try {
                model.saveLocalImport(review, activate)
                dismiss()
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (_: Exception) {
                message = "未能保存，请检查配置、当前内核和存储空间。原内容已保留。"
            } finally {
                saving = false
            }
        }
    }

    val picker = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) {
        if (it != null) inspect("", it)
    }
    LaunchedEffect(Unit) { if (hasText) inspect(text) }
    LaunchedEffect(current, stale) { scroll.scrollTo(0) }

    Dialog(onDismissRequest = { if (!saving) dismiss() },
        properties = DialogProperties(usePlatformDefaultWidth = false, securePolicy = SecureFlagPolicy.SecureOn)) {
        val focused = LocalWindowInfo.current.isWindowFocused
        val focus = LocalFocusManager.current
        LaunchedEffect(focused) { if (!focused) editing = false }
        Surface(Modifier.imePadding().padding(horizontal = 14.dp, vertical = 16.dp)
            .widthIn(max = 500.dp).fillMaxWidth(), shape = MaterialTheme.shapes.extraLarge) {
            ImportBody { compact ->
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text(title, Modifier.weight(1f).semantics { heading() }, style = MaterialTheme.typography.titleLarge,
                        fontWeight = FontWeight.SemiBold)
                    if (current != null && scroll.canScrollForward) {
                        IconButton({ scope.launch { scroll.animateScrollTo(scroll.maxValue) } }) {
                            Icon(Icons.Default.KeyboardArrowDown, "查看下方导入选项")
                        }
                    }
                    IconButton({ dismiss() }, enabled = !saving) { Icon(Icons.Default.Close, "取消导入") }
                }
                val actions: @Composable () -> Unit = {
                    if (current == null) {
                        Button({
                            focus.clearFocus()
                            val content = if (hasText) text else paste().orEmpty()
                            if (content.isEmpty()) message = "剪贴板没有可读取的文字。" else inspect(content)
                        }, Modifier.fillMaxWidth(), enabled = !checking) {
                            Text(if (hasText) "预览导入" else "从剪贴板粘贴")
                        }
                    } else {
                        FlowRow(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp, Alignment.End)) {
                            TextButton({ plan = null; message = null }, enabled = !saving) { Text("返回编辑") }
                            Button({
                                when {
                                    stale -> inspect(text)
                                    current.canSave -> save(current)
                                    else -> dismiss()
                                }
                            }, enabled = !saving) {
                                Text(when {
                                    saving -> "正在保存…"
                                    stale -> "重新预览"
                                    !current.canSave -> "完成"
                                    offline -> "导入订阅"
                                    else -> "导入 ${current.count} 个节点"
                                })
                            }
                        }
                    }
                }
                Column(Modifier.weight(1f, fill = false).verticalScroll(scroll).fillMaxWidth(),
                    verticalArrangement = Arrangement.spacedBy(12.dp)) {
                    if (stale) ImportWarning("配置已变化，请重新预览后确认。")
                    if (current != null) {
                        ImportSummary(current)
                        if (!stale && current.canSave) {
                            HorizontalDivider(color = colors.outlineVariant)
                            Text(if (offline) "保存到订阅" else "保存到手动节点",
                                style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.SemiBold)
                            if (current.count > current.compatible) {
                                ImportWarning("${current.count - current.compatible} 个节点暂不支持 ${current.engine.title}，仍会一并保存。")
                            }
                            if (current.canActivate) {
                                Row(Modifier.fillMaxWidth().toggleable(activate, enabled = !saving, role = Role.Switch) {
                                    activate = it
                                }, verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                    Text("设为当前来源", Modifier.weight(1f))
                                    Switch(activate, null, enabled = !saving)
                                }
                                Muted(if (activate) "保存后切换来源，运行中的代理将更新。" else "仅保存，保留当前来源和线路。")
                            } else if (current.compatible == 0) Muted("仅保存配置，不切换当前来源。")
                        }
                    } else if (!checking) {
                        if (offline) {
                            Picker(format?.label ?: "自动识别", listOf(null) + SubscriptionFormat.entries,
                                { format = it; message = null }) { it?.label ?: "自动识别" }
                            Field(name, { name = it; message = null }, "名称（选填）")
                        }
                        if (editing) {
                            Field(text, { draft.value = it; message = null },
                                if (offline) "订阅内容" else "分享链接或 Base64", keyboard = KeyboardType.Uri, lines = 4)
                        } else {
                            Surface(Modifier.fillMaxWidth(), shape = Compact, color = colors.surfaceVariant) {
                                Column(Modifier.padding(15.dp), horizontalAlignment = Alignment.CenterHorizontally,
                                    verticalArrangement = Arrangement.spacedBy(7.dp)) {
                                    Icon(Icons.Default.Lock, null, tint = colors.primary, modifier = Modifier.size(24.dp))
                                    Text(if (hasText) "内容已隐藏" else if (offline) "粘贴内容或选择文件" else "从剪贴板导入",
                                        fontWeight = FontWeight.SemiBold, textAlign = TextAlign.Center)
                                    Text(when {
                                        hasText -> "已读取 ${byteCount(text.toByteArray().size.toLong())} · 仅在本机解析"
                                        offline -> "支持 FLYX、Clash、sing-box 和分享链接"
                                        else -> "可粘贴 Base64 或多条链接，每行一条"
                                    }, color = colors.onSurfaceVariant, textAlign = TextAlign.Center, style = MaterialTheme.typography.bodySmall)
                                }
                            }
                        }
                        FlowRow(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                            if (offline) TextButton({ focus.clearFocus(); picker.launch(arrayOf("*/*")) }) { Text("选择文件") }
                            if (editing || text.length <= 96 * 1024) TextButton({ editing = !editing }) {
                                Text(if (editing) "隐藏" else if (hasText) "查看原文" else "手动输入")
                            }
                            if (hasText) TextButton({ draft.value = ""; message = null; editing = false }) { Text("清空") }
                        }
                        Muted("仅在本机解析，确认前不会写入配置。")
                    } else {
                        LinearProgressIndicator(Modifier.fillMaxWidth())
                        Muted("正在读取配置…")
                    }
                    if (!stale) message?.let { ImportWarning(it) }
                    if (compact) actions()
                }
                if (!compact) actions()
            }
        }
    }
}

@Composable
private fun ImportBody(content: @Composable ColumnScope.(Boolean) -> Unit) {
    // Measure after IME and system insets, including split-screen windows.
    BoxWithConstraints(Modifier.fillMaxWidth().padding(horizontal = 20.dp, vertical = 14.dp)) {
        val compact = LocalDensity.current.fontScale > 1.25f || maxHeight < 560.dp
        Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            content(compact)
        }
    }
}

@Composable
private fun ImportSummary(plan: LocalImportPlan) {
    val colors = MaterialTheme.colorScheme
    val feed = plan.subscription?.feed
    val skipped = plan.existing + plan.repeated + plan.invalid + plan.subscriptionLinks
    val headline = when {
        plan.alreadyImported -> "这份配置已导入"
        !plan.canSave -> "没有新节点"
        else -> "可导入"
    }
    Text(listOfNotNull(headline, plan.format?.label).joinToString(" · "),
        color = colors.onSurfaceVariant, style = MaterialTheme.typography.labelLarge)
    if (feed != null) Text(feed.name, style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold)
    if (plan.alreadyImported) {
        Muted("已保留原订阅和当前选择，无需重复保存。")
        return
    }
    val metrics = if (feed == null) listOf("新增" to plan.count, "当前支持" to plan.compatible, "已跳过" to skipped)
        else listOf("节点" to plan.count, "策略组" to feed.groups.size, "规则" to feed.rules.size)
    Surface(Modifier.fillMaxWidth(), shape = Compact, color = colors.surfaceVariant) {
        if (LocalDensity.current.fontScale > 1.25f) {
            Column(Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(5.dp)) {
                for ((label, value) in metrics) ImportCount(label, value)
            }
        } else {
            Row(Modifier.padding(horizontal = 12.dp, vertical = 13.dp), horizontalArrangement = Arrangement.spacedBy(5.dp)) {
                for ((label, value) in metrics) {
                    Column(Modifier.weight(1f).semantics(mergeDescendants = true) {}) {
                        Text(value.toString(), fontWeight = FontWeight.SemiBold,
                            color = if (label == metrics.first().first) colors.primary else colors.onSurface,
                            style = MaterialTheme.typography.headlineSmall)
                        Muted(label)
                    }
                }
            }
        }
    }
    if (plan.protocols.isNotEmpty()) Muted(plan.protocols)
    if (plan.existing + plan.repeated + plan.invalid > 0) {
        HorizontalDivider(color = colors.outlineVariant)
        if (plan.existing > 0) ImportCount("已有节点", plan.existing)
        if (plan.repeated > 0) ImportCount("内容中重复", plan.repeated)
        if (plan.invalid > 0) ImportCount("无法识别", plan.invalid)
    }
    if (plan.renamed) Muted("同名订阅已存在，已为这份配置添加序号。")
    if (plan.subscriptionLinks > 0) ImportWarning("${plan.subscriptionLinks} 条链接像是订阅地址，请到「订阅」页添加。")
    if (plan.insecure > 0) ImportWarning("${plan.insecure} 个节点跳过证书校验。请确认配置来源可信。")
    if (plan.existing > 0) Muted("已跳过已有节点，保留本机编辑。")
}

@Composable
private fun ImportCount(label: String, value: Int) {
    Row(Modifier.fillMaxWidth().semantics(mergeDescendants = true) {}, verticalAlignment = Alignment.CenterVertically) {
        Muted(label, Modifier.weight(1f))
        Text(value.toString(), fontWeight = FontWeight.Medium)
    }
}

@Composable
private fun ImportWarning(text: String) {
    Row(Modifier.fillMaxWidth().semantics(mergeDescendants = true) { liveRegion = LiveRegionMode.Polite },
        horizontalArrangement = Arrangement.spacedBy(9.dp)) {
        val tone = MaterialTheme.colorScheme.tertiary
        Icon(Icons.Default.Warning, null, Modifier.size(17.dp), tint = tone)
        Text(text, color = tone, style = MaterialTheme.typography.bodySmall)
    }
}
