package io.flyxmesh.android

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Close
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.password
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.input.VisualTransformation
import androidx.compose.ui.unit.dp
import io.flyxmesh.android.core.DelayPreset
import io.flyxmesh.android.core.DelayTarget

@Composable
internal fun PrivateAddressField(
    name: String, value: String, visible: Boolean, reveal: (Boolean) -> Unit, change: (String) -> Unit,
    editing: (Boolean) -> Unit = {}, submit: (() -> Unit)? = null
) {
    val focus = LocalFocusManager.current
    OutlinedTextField(value, {
        if (it.isEmpty()) reveal(false)
        change(it)
    }, modifier = Modifier.fillMaxWidth().onFocusChanged { editing(it.isFocused) }
        .semantics { if (!visible) password() },
        label = { Text(name) }, placeholder = { Text("https://") },
        shape = Compact, singleLine = true,
        keyboardOptions = KeyboardOptions(keyboardType = if (visible) KeyboardType.Uri else KeyboardType.Password,
            autoCorrectEnabled = false,
            imeAction = if (submit == null) ImeAction.Done else ImeAction.Go),
        keyboardActions = KeyboardActions(onGo = { submit?.invoke() }, onDone = { focus.clearFocus() }),
        visualTransformation = if (visible) VisualTransformation.None else PasswordVisualTransformation(),
        trailingIcon = if (value.isEmpty()) null else {
            { Row(verticalAlignment = Alignment.CenterVertically) {
                IconButton({ change(""); reveal(false) }) {
                    Icon(Icons.Default.Close, "清除$name", Modifier.size(18.dp))
                }
                TextButton({ reveal(!visible) }) { Text(if (visible) "隐藏" else "显示") }
            } }
        })
}

// Signed test URLs belong in memory only while editing. In particular, don't
// let Android persist the original or in-progress address in a saved-state Bundle.
internal class DelayEditDraft(saved: String) {
    val original = mutableStateOf(saved)
    val preset = mutableStateOf(runCatching { DelayTarget.parse(saved).preset }.getOrDefault(DelayPreset.CUSTOM))
    val custom = mutableStateOf(if (preset.value == DelayPreset.CUSTOM) saved else "")
}

@Composable
internal fun DelaySettings(saved: String, model: FlyxViewModel, dismiss: () -> Unit) {
    val status by FlyxState.status.collectAsState()
    val draft = remember(model) { model.delayDraft ?: DelayEditDraft(saved).also { model.delayDraft = it } }
    fun close() {
        if (model.delayDraft === draft) model.delayDraft = null
        dismiss()
    }
    DelayTestSheet(saved, status.state != TunnelState.STOPPED, ::close, draft) { expected, url ->
        if (model.update { current ->
            require(current.delayTestURL == expected) { "测速地址已变化，请重新打开" }
            current.copy(delayTestURL = url)
        }) {
            close()
            model.notify("延迟测试地址已保存")
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun DelayTestSheet(saved: String, running: Boolean, dismiss: () -> Unit,
                            draft: DelayEditDraft = remember { DelayEditDraft(saved) }, save: (String, String) -> Unit) {
    var original by draft.original
    val initial = remember(original) { runCatching { DelayTarget.parse(original) }.getOrNull() }
    val initialPreset = initial?.preset ?: DelayPreset.CUSTOM
    val initialText = if (initialPreset == DelayPreset.CUSTOM) original else ""
    var preset by draft.preset
    var custom by draft.custom
    var visible by remember { mutableStateOf(false) }
    val input = when (preset) {
        DelayPreset.GSTATIC -> ""
        DelayPreset.CLOUDFLARE -> preset.address.orEmpty()
        DelayPreset.CUSTOM -> custom.trim()
    }
    val result = remember(input) { runCatching { DelayTarget.parse(input) } }
    val next = result.getOrNull()
    val stale = original != saved
    val empty = preset == DelayPreset.CUSTOM && input.isEmpty()
    val canSave = !stale && !empty && next != null && next.url != initial?.url
    val colors = MaterialTheme.colorScheme

    ModalBottomSheet(onDismissRequest = dismiss, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
        containerColor = colors.surface) {
        val window = LocalWindowInfo.current
        val focus = LocalFocusManager.current
        LaunchedEffect(window.isWindowFocused) { if (!window.isWindowFocused) visible = false }

        Column(Modifier.fillMaxWidth().padding(horizontal = 20.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text("延迟测试地址", Modifier.weight(1f), style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.SemiBold)
                TextButton({
                    original = saved
                    preset = runCatching { DelayTarget.parse(saved).preset }.getOrDefault(DelayPreset.CUSTOM)
                    custom = if (preset == DelayPreset.CUSTOM) saved else ""
                    visible = false
                    focus.clearFocus()
                }, enabled = stale || preset != initialPreset || custom != initialText) { Text("还原") }
            }
            Column(Modifier.fillMaxWidth().weight(1f, fill = false).verticalScroll(rememberScrollState())
                .padding(top = 6.dp, bottom = 14.dp), verticalArrangement = Arrangement.spacedBy(9.dp)) {
                Column(Modifier.selectableGroup()) {
                    for (item in DelayPreset.entries) {
                        val chosen = preset == item
                        Row(Modifier.fillMaxWidth().selectable(chosen, role = Role.RadioButton) {
                            visible = false
                            focus.clearFocus()
                            preset = item
                        }.heightIn(min = 48.dp).padding(vertical = 9.dp), verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                            RadioButton(chosen, onClick = null)
                            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                                Text(item.title, style = MaterialTheme.typography.bodyLarge, fontWeight = FontWeight.Medium)
                                when (item) {
                                    DelayPreset.GSTATIC -> Muted("www.gstatic.com · 默认")
                                    DelayPreset.CLOUDFLARE -> Muted("cp.cloudflare.com")
                                    DelayPreset.CUSTOM -> Unit
                                }
                            }
                        }
                        if (item != DelayPreset.CUSTOM) HorizontalDivider(color = colors.outlineVariant)
                    }
                }
                if (preset == DelayPreset.CUSTOM) {
                    PrivateAddressField("测速地址", custom, visible, { visible = it }, { custom = it })
                    if (!empty && next != null) {
                        Muted(next.server)
                        if (next.insecure) Text("HTTP 请求会明文传输，请优先使用 HTTPS。", color = colors.tertiary,
                            style = MaterialTheme.typography.bodySmall)
                        if (next.hasQuery) Text("地址含有查询参数。脱敏备份会省略这个地址。", color = colors.tertiary,
                            style = MaterialTheme.typography.bodySmall)
                    } else if (!empty) {
                        Text(result.exceptionOrNull()?.message ?: "测速地址无效", color = colors.error,
                            style = MaterialTheme.typography.bodySmall)
                    }
                }
                Muted("测速和故障转移需要可信的 HTTP 204 地址。更换后会清除旧的延迟结果。")
                if (stale) Text("测速地址已变化，点「还原」载入最新设置。", color = colors.error, style = MaterialTheme.typography.bodySmall)
                else if (running && canSave) Text("保存后将重新加载 VPN 配置。", color = colors.tertiary,
                    style = MaterialTheme.typography.bodySmall)
            }
            HorizontalDivider(color = colors.outlineVariant)
            Row(Modifier.fillMaxWidth().padding(vertical = 10.dp), horizontalArrangement = Arrangement.spacedBy(10.dp, Alignment.End)) {
                TextButton(dismiss) { Text("取消") }
                Button({ if (canSave) save(original, next.value) }, enabled = canSave) { Text("保存") }
            }
        }
    }
}
