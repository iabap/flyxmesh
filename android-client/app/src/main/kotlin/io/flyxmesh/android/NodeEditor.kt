package io.flyxmesh.android

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.relocation.BringIntoViewRequester
import androidx.compose.foundation.relocation.bringIntoViewRequester
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.input.VisualTransformation
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import io.flyxmesh.android.core.AppConfig
import io.flyxmesh.android.core.NodeDraft
import io.flyxmesh.android.core.NodeDraft.Field
import io.flyxmesh.android.core.ProxyEngine
import kotlinx.coroutines.launch

private enum class EditorPrompt { DISCARD, RELOAD }

private class FieldTarget {
    val focus = FocusRequester()
    val scroll = BringIntoViewRequester()
}

@Composable
internal fun NodeEditor(draft: NodeDraft, config: AppConfig, edit: (NodeDraft) -> Unit, dismiss: () -> Unit,
                        save: (NodeDraft) -> Boolean) {
    val node = draft.node
    val original = draft.original
    val latest = remember(config.profiles, original) {
        original?.let { source -> config.profiles.firstOrNull { it.id == source.id && it.feed == source.feed } }
    }
    val stale = original != latest
    val errors = remember(draft) { draft.issues() }
    val canCopy = remember(original) { draft.canCopy }
    val requesters = remember { Field.entries.associateWith { FieldTarget() } }
    val scroll = rememberScrollState()
    val scope = rememberCoroutineScope()
    val colors = MaterialTheme.colorScheme
    var prompt by remember { mutableStateOf<EditorPrompt?>(null) }
    var attempted by remember(original) { mutableStateOf(false) }
    var failed by remember(draft) { mutableStateOf(false) }
    var visible by remember { mutableStateOf(false) }

    fun close() {
        visible = false
        if (draft.dirty) prompt = EditorPrompt.DISCARD else dismiss()
    }
    fun reload() {
        latest?.let {
            visible = false
            edit(NodeDraft(it))
            scope.launch { scroll.scrollTo(0) }
        }
    }
    fun fieldError(key: Field) = errors[key]?.takeIf { attempted }

    Dialog(onDismissRequest = ::close, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        val focused = LocalWindowInfo.current.isWindowFocused
        LaunchedEffect(focused, stale, node.password.isEmpty()) {
            if (!focused || stale || node.password.isEmpty()) visible = false
        }
        LaunchedEffect(stale) { if (stale) scroll.scrollTo(0) }
        Surface(Modifier.imePadding().padding(horizontal = 14.dp, vertical = 16.dp).widthIn(max = 510.dp).fillMaxWidth(),
            shape = MaterialTheme.shapes.extraLarge, color = colors.surface) {
            Column(Modifier.fillMaxWidth().padding(horizontal = 20.dp)) {
                Text(if (original == null) "新增 HTTPS 节点" else "编辑节点",
                    Modifier.padding(top = 20.dp, bottom = 6.dp), style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.SemiBold)
                Column(Modifier.fillMaxWidth().weight(1f, fill = false).verticalScroll(scroll).padding(top = 4.dp, bottom = 14.dp),
                    verticalArrangement = Arrangement.spacedBy(9.dp)) {
                    if (stale) {
                        Text(if (latest == null) "节点已移除。草稿仍在这里，无法写回原节点。" else "节点已更新。加载最新内容会替换当前草稿。",
                            Modifier.semantics { liveRegion = LiveRegionMode.Polite }, color = colors.error, style = MaterialTheme.typography.bodyMedium)
                        if (latest != null) OutlinedButton({
                            visible = false
                            if (draft.dirty) prompt = EditorPrompt.RELOAD else reload()
                        }) { Text("加载最新内容") }
                    }
                    if (original != null) {
                        val source = config.feeds.firstOrNull { it.id == original.feed }?.name ?: "手动节点"
                        Muted(original.protocolName.uppercase() + " · " + source, maxLines = 2)
                    }
                    Field(node.name, { edit(draft.copy(node = node.copy(name = it))) }, "名称（可选）")
                    BoxWithConstraints(Modifier.fillMaxWidth()) {
                        val server: @Composable (Modifier) -> Unit = { modifier ->
                            EditorField("服务器地址", node.host, fieldError(Field.HOST), requesters.getValue(Field.HOST),
                                keyboard = KeyboardType.Uri, modifier = modifier) {
                                edit(draft.copy(node = node.copy(host = it)))
                            }
                        }
                        val port: @Composable (Modifier) -> Unit = { modifier ->
                            EditorField("端口", draft.port, fieldError(Field.PORT), requesters.getValue(Field.PORT),
                                keyboard = KeyboardType.Number, modifier = modifier) { edit(draft.copy(port = it)) }
                        }
                        if (maxWidth >= 320.dp && LocalDensity.current.fontScale <= 1.1f) {
                            Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                                server(Modifier.weight(1f))
                                port(Modifier.width(106.dp))
                            }
                        } else Column(verticalArrangement = Arrangement.spacedBy(9.dp)) {
                            server(Modifier)
                            port(Modifier)
                        }
                    }
                    if (draft.basic) {
                        EditorSection("代理认证 · 按需填写")
                        EditorField("用户名", node.username, fieldError(Field.USER), requesters.getValue(Field.USER)) {
                            edit(draft.copy(node = node.copy(username = it)))
                        }
                        EditorField("密码", node.password, fieldError(Field.PASSWORD), requesters.getValue(Field.PASSWORD),
                            keyboard = KeyboardType.Password, hidden = !visible, toggle = { visible = !visible }) {
                            edit(draft.copy(node = node.copy(password = it)))
                        }
                    }
                    EditorSection("TLS 与固定地址")
                    EditorField("服务端名称 (SNI)", node.sni, fieldError(Field.SNI), requesters.getValue(Field.SNI), keyboard = KeyboardType.Uri) {
                        edit(draft.copy(node = node.copy(sni = it)))
                    }
                    EditorField("固定 IP（可选）", node.upstreamIP, fieldError(Field.IP), requesters.getValue(Field.IP), keyboard = KeyboardType.Uri) {
                        edit(draft.copy(node = node.copy(upstreamIP = it)))
                    }
                    ToggleSetting("跳过 TLS 证书验证", node.insecure) { edit(draft.copy(node = node.copy(insecure = it))) }
                    if (node.insecure) {
                        Text(if (config.engine == ProxyEngine.XRAY) "Xray 仍会验证证书。其他内核跳过验证时，第三方可能冒充服务器。"
                            else "第三方可能冒充服务器获取代理凭据。建议使用受信任的证书。",
                            color = colors.error, style = MaterialTheme.typography.bodySmall)
                    }
                    if (canCopy) {
                        HorizontalDivider(color = colors.outlineVariant)
                        ToggleSetting("保存为手动副本", draft.saveCopy) { edit(draft.copy(saveCopy = it)) }
                    }
                    when {
                        draft.saveCopy -> Muted("保留 HTTPS 节点设置，原节点和当前线路保持不变。")
                        !canCopy && original?.protocolName == "https" && node.feed.isNotEmpty() ->
                            Muted("该节点无法单独复制。订阅同步仅保留固定 IP，其他修改可能被覆盖。")
                        node.feed.isNotEmpty() -> Muted("订阅同步仅保留固定 IP。其他修改可能被覆盖。")
                        original == null && config.activeFeedID != null -> Muted("添加后将切换到手动节点。")
                    }
                }
                HorizontalDivider(color = colors.outlineVariant)
                if (failed && !stale) Text("保存失败，请检查节点设置和存储空间后重试。", Modifier.padding(top = 6.dp),
                    style = MaterialTheme.typography.bodySmall, color = colors.error)
                Row(Modifier.fillMaxWidth().padding(vertical = 10.dp), verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(10.dp, Alignment.End)) {
                    TextButton(::close) { Text("取消") }
                    Button({
                        attempted = true
                        val first = errors.keys.firstOrNull()
                        if (first != null) {
                            val target = requesters.getValue(first)
                            target.focus.requestFocus()
                            scope.launch {
                                // Include the supporting text laid out on the next frame.
                                withFrameNanos { }
                                target.scroll.bringIntoView()
                            }
                        } else {
                            visible = false
                            failed = !save(draft)
                        }
                    }, enabled = !stale && (original == null || draft.dirty)) {
                        Text(if (draft.saveCopy) "另存" else "保存")
                    }
                }
            }
        }
    }
    prompt?.let { action ->
        val loading = action == EditorPrompt.RELOAD
        AlertDialog(onDismissRequest = { prompt = null },
            title = { Text(if (loading) "重新加载节点？" else "放弃未保存的修改？") },
            text = { Text(if (loading) "将用最新保存的配置替换当前草稿。" else "关闭后将丢失本次填写的内容。") },
            confirmButton = { TextButton({
                prompt = null
                if (loading) reload() else dismiss()
            }) { Text(if (loading) "重新加载" else "放弃修改", color = colors.error) } },
            dismissButton = { TextButton({ prompt = null }) { Text("继续编辑") } })
    }
}

@Composable
private fun EditorSection(title: String) {
    HorizontalDivider(Modifier.padding(top = 4.dp), color = MaterialTheme.colorScheme.outlineVariant)
    Text(title, style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.SemiBold)
}

@Composable
private fun EditorField(label: String, value: String, problem: String?, requester: FieldTarget, modifier: Modifier = Modifier,
                        keyboard: KeyboardType = KeyboardType.Text, hidden: Boolean = false,
                        toggle: (() -> Unit)? = null, change: (String) -> Unit) {
    OutlinedTextField(value, change, modifier.fillMaxWidth().bringIntoViewRequester(requester.scroll)
        .focusRequester(requester.focus), label = { Text(label) },
        singleLine = true, shape = Compact, isError = problem != null,
        keyboardOptions = KeyboardOptions(keyboardType = keyboard, autoCorrectEnabled = false),
        visualTransformation = if (hidden) PasswordVisualTransformation() else VisualTransformation.None,
        supportingText = if (problem == null) null else ({ Text(problem) }),
        trailingIcon = if (toggle == null || value.isEmpty()) null else ({
            TextButton(toggle) { Text(if (hidden) "显示" else "隐藏") }
        }))
}
