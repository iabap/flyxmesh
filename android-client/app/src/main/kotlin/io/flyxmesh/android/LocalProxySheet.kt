package io.flyxmesh.android

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import io.flyxmesh.android.core.AppConfig
import io.flyxmesh.android.core.LocalProxyDraft
import io.flyxmesh.android.core.ProxySettings
import io.flyxmesh.android.core.flyxJson
import kotlinx.serialization.encodeToString

@Composable
internal fun LocalProxySettings(config: AppConfig, model: FlyxViewModel, dismiss: () -> Unit) {
    val status by FlyxState.status.collectAsState()
    LocalProxySheet(config.settings, status.state != TunnelState.STOPPED, dismiss) { before, next ->
        if (model.update { current ->
            require(current.settings == before) { "代理设置已变化，请重新打开" }
            current.copy(settings = next)
        }) {
            dismiss()
            model.notify("本地代理设置已保存")
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun LocalProxySheet(settings: ProxySettings, running: Boolean, dismiss: () -> Unit,
                             save: (ProxySettings, ProxySettings) -> Unit) {
    val baseline = rememberSaveable { flyxJson.encodeToString(settings) }
    val saved = remember(baseline) { flyxJson.decodeFromString<ProxySettings>(baseline) }
    val stale = saved != settings
    val initialList = saved.proxyBypass.replace(';', '\n')
    var http by rememberSaveable { mutableStateOf(saved.httpPort.toString()) }
    var socks by rememberSaveable { mutableStateOf(saved.socksPort.toString()) }
    var bypass by rememberSaveable { mutableStateOf(initialList) }
    val draft = remember(http, socks, bypass) { LocalProxyDraft(http, socks, bypass) }
    val next = remember(draft, saved) { runCatching { draft.applyTo(saved) }.getOrNull() }
    val changed = http != saved.httpPort.toString() || socks != saved.socksPort.toString() || bypass != initialList
    val colors = MaterialTheme.colorScheme
    val large = LocalDensity.current.fontScale > 1.25f
    ModalBottomSheet(onDismissRequest = dismiss, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
        containerColor = colors.surface) {
        Column(Modifier.fillMaxWidth().padding(horizontal = 20.dp)) {
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                Text("本地代理", Modifier.weight(1f), style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.SemiBold)
                TextButton({
                    http = saved.httpPort.toString()
                    socks = saved.socksPort.toString()
                    bypass = initialList
                }, enabled = changed) { Text("还原") }
            }
            Column(Modifier.fillMaxWidth().weight(1f, fill = false).verticalScroll(rememberScrollState())
                .padding(top = 6.dp, bottom = 12.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                if (large) {
                    Field(http, { http = it }, "HTTP 端口", keyboard = KeyboardType.Number)
                    Field(socks, { socks = it }, "SOCKS5 端口", keyboard = KeyboardType.Number)
                } else Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                    Field(http, { http = it }, "HTTP 端口", Modifier.weight(1f), keyboard = KeyboardType.Number)
                    Field(socks, { socks = it }, "SOCKS5 端口", Modifier.weight(1f), keyboard = KeyboardType.Number)
                }
                draft.portError?.let { ProxyInputError(it) }
                Muted("SOCKS5 端口仅供 Xray 使用。端口被占用时，请以运行详情显示的地址为准。")
                TextButton({ http = "7890"; socks = "7891" }, enabled = http != "7890" || socks != "7891",
                    contentPadding = PaddingValues(horizontal = 0.dp)) { Text("恢复默认端口") }
                HorizontalDivider(color = colors.outlineVariant)
                Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                    Text("绕过列表", Modifier.weight(1f), style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold)
                    TextButton({ bypass = "" }, enabled = bypass.isNotEmpty()) { Text("清空") }
                }
                Field(bypass, { bypass = it }, "每行一项", lines = 3, keyboard = KeyboardType.Uri)
                draft.bypassError?.let { ProxyInputError(it) } ?: Muted(
                    if (draft.entryCount == 0) "例如 *.example.com 或 192.0.2.0/24。局域网保护始终开启。"
                    else "去重后 ${draft.entryCount} 项。匹配的地址优先直连。")
                if (stale) ProxyInputError("本地代理设置已变化，请重新打开。")
                else if (running && changed) Text("保存后将重新连接 VPN。", color = colors.tertiary,
                    style = MaterialTheme.typography.bodySmall)
            }
            HorizontalDivider(color = colors.outlineVariant)
            Row(Modifier.fillMaxWidth().padding(vertical = 10.dp), horizontalArrangement = Arrangement.spacedBy(10.dp, Alignment.End)) {
                TextButton(dismiss) { Text("取消") }
                Button({ if (next != null) save(saved, next) }, enabled = !stale && changed && next != null && next != saved) {
                    Text("保存")
                }
            }
        }
    }
}

@Composable
private fun ProxyInputError(message: String) {
    Text(message, Modifier.semantics { liveRegion = LiveRegionMode.Polite }, color = MaterialTheme.colorScheme.error,
        style = MaterialTheme.typography.bodySmall)
}
