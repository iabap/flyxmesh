package io.flyxmesh.android

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.unit.dp
import io.flyxmesh.android.core.*

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun QuickRuleSheet(title: String, host: String, config: AppConfig, model: FlyxViewModel, close: () -> Unit,
                            details: @Composable ColumnScope.() -> Unit) {
    ModalBottomSheet(onDismissRequest = close, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
        containerColor = MaterialTheme.colorScheme.surface) {
        Column(Modifier.fillMaxWidth().padding(horizontal = 20.dp).padding(bottom = 16.dp)) {
            PanelHeader(title) { TextButton(close) { Text("关闭") } }
            Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                details()
                HorizontalDivider(color = MaterialTheme.colorScheme.outlineVariant)
                QuickRuleEditor(host, config, model, close)
            }
        }
    }
}

@Composable
internal fun QuickRuleEditor(host: String, config: AppConfig, model: FlyxViewModel, close: () -> Unit) {
    var subdomains by rememberSaveable(host) { mutableStateOf(false) }
    var choice by rememberSaveable(host) { mutableStateOf<RuleAction?>(null) }
    val plan = remember(host, subdomains, config.customRules) {
        runCatching { QuickRulePlan(host, subdomains, config.customRules) }.getOrNull()
    }
    if (plan == null) {
        Muted("没有可用于快速分流的域名或 IP。")
        return
    }
    val existing = plan.existing
    val action = choice ?: existing?.action ?: RuleAction.PROXY
    val unchanged = plan.unchanged(action)
    val colors = MaterialTheme.colorScheme
    PanelHeader("快速分流") { Badge(plan.type.label) }
    SelectionContainer {
        Text(plan.value, fontFamily = FontFamily.Monospace, style = MaterialTheme.typography.bodyMedium)
    }
    if (plan.type != RuleType.IP_CIDR) {
        Segments("匹配范围", listOf(false, true), subdomains, { if (it) "包含子域名" else "仅此域名" }) { subdomains = it }
    }
    Segments("分流动作", RuleAction.entries, action, RuleAction::title) { choice = it }
    if (existing != null) {
        val previous = listOfNotNull(existing.action.title, existing.target, "已停用".takeIf { !existing.enabled })
        Muted("已有规则 · " + previous.joinToString(" · "))
        if (existing.target != null && action != RuleAction.PROXY) {
            Text("更改动作将移除指定出口。", color = colors.tertiary, style = MaterialTheme.typography.bodySmall)
        }
    }
    if (!unchanged && plan.overriddenCount > 0) {
        Text("置顶后将优先于 ${plan.overriddenCount} 条更具体的规则。", color = colors.tertiary,
            style = MaterialTheme.typography.bodySmall)
    }
    Muted(if (config.mode == RoutingMode.RULE) "启用后优先匹配新连接，已有连接可能继续使用原出口。"
          else "保存后切换到「规则」模式生效。")
    Button({
        val saved = model.update { it.copy(customRules = plan.applying(it.customRules, action)) }
        if (saved) {
            close()
            model.notify(if (config.mode == RoutingMode.RULE) "已保存并置顶分流规则" else "规则已保存，切换至规则模式后生效")
        }
    }, Modifier.fillMaxWidth().heightIn(min = 48.dp), enabled = !unchanged) {
        Text(if (unchanged) "已在规则顶部" else if (existing == null) "添加到规则顶部" else "更新并置顶")
    }
}
