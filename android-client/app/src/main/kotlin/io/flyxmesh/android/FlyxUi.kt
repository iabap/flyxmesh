package io.flyxmesh.android

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.tween
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.focusable
import androidx.compose.foundation.gestures.detectHorizontalDragGestures
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.automirrored.filled.KeyboardArrowRight
import androidx.compose.material.icons.filled.Check
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material.icons.filled.Warning
import androidx.compose.material.icons.filled.Search
import androidx.compose.material.icons.filled.Star
import androidx.compose.material.icons.filled.KeyboardArrowDown
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.key
import androidx.compose.ui.input.key.onKeyEvent
import androidx.compose.ui.input.key.type
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.ProgressBarRangeInfo
import androidx.compose.ui.semantics.progressBarRangeInfo
import androidx.compose.ui.semantics.setProgress
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.rememberTextMeasurer
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.input.VisualTransformation
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import io.flyxmesh.android.core.*
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.collectLatest
import kotlin.math.roundToInt
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

private val Light = lightColorScheme(
    primary = Color(0xFF2556C6), onPrimary = Color.White, primaryContainer = Color(0xFFDFE8FF), onPrimaryContainer = Color(0xFF17376F),
    background = Color(0xFFF4F6FA), surface = Color(0xFFFFFFFF), surfaceVariant = Color(0xFFF1F3F6),
    surfaceContainerLow = Color(0xFFEBEFF6), surfaceContainer = Color(0xFFEDF0F5),
    surfaceContainerHigh = Color(0xFFE7ECF3), onBackground = Color(0xFF182438),
    onSurface = Color(0xFF182438), onSurfaceVariant = Color(0xFF526179), outlineVariant = Color(0xFFDCE2EC),
    secondary = Color(0xFF18704A), secondaryContainer = Color(0xFFDDF3E8), onSecondaryContainer = Color(0xFF145C3E),
    tertiary = Color(0xFF805908), error = Color(0xFFA12C3D)
)
private val Dark = darkColorScheme(
    primary = Color(0xFFA6BDFF), onPrimary = Color(0xFF18264C), primaryContainer = Color(0xFF2B3D64), onPrimaryContainer = Color(0xFFD9E2FF),
    background = Color(0xFF121820), surface = Color(0xFF1D2531), surfaceVariant = Color(0xFF141B25),
    surfaceContainerLow = Color(0xFF141B25), surfaceContainer = Color(0xFF242E3B),
    surfaceContainerHigh = Color(0xFF2D3440), onBackground = Color(0xFFE9EDF5),
    onSurface = Color(0xFFE9EDF5), onSurfaceVariant = Color(0xFFAFBACC), outlineVariant = Color(0xFF333F4E),
    secondary = Color(0xFF84D7AC), secondaryContainer = Color(0xFF254638), onSecondaryContainer = Color(0xFFB3E6C9),
    tertiary = Color(0xFFE7C579), error = Color(0xFFF6A1AE)
)

private val Plate = RoundedCornerShape(18.dp)
internal val Compact = RoundedCornerShape(12.dp)

@Composable
fun FlyxTheme(dark: Boolean, content: @Composable () -> Unit) =
    MaterialTheme(colorScheme = if (dark) Dark else Light, content = content)

internal val LocalPageReselect = staticCompositionLocalOf<SharedFlow<Unit>?> { null }

@Composable
internal fun Page(modifier: Modifier = Modifier, state: LazyListState = rememberLazyListState(), content: LazyListScope.() -> Unit) {
    val reselect = LocalPageReselect.current
    LaunchedEffect(reselect, state) {
        reselect?.collectLatest { state.animateScrollToItem(0) }
    }
    LazyColumn(modifier, state = state, contentPadding = PaddingValues(start = 16.dp, end = 16.dp, top = 12.dp, bottom = 22.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp), content = content)
}

@Composable
internal fun PageTitle(title: String, back: (() -> Unit)? = null, trailing: @Composable RowScope.() -> Unit = {}) {
    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
        if (back != null) IconButton(back) { Icon(Icons.AutoMirrored.Filled.ArrowBack, "返回") }
        val style = if (back == null) MaterialTheme.typography.headlineMedium else MaterialTheme.typography.titleLarge
        Text(title, style = style, fontWeight = FontWeight.Bold, modifier = Modifier.weight(1f).semantics { heading() })
        trailing()
    }
}

@Composable
internal fun Panel(modifier: Modifier = Modifier, content: @Composable ColumnScope.() -> Unit) {
    Surface(modifier.fillMaxWidth(), shape = Plate, color = MaterialTheme.colorScheme.surface,
        border = BorderStroke(0.6.dp, MaterialTheme.colorScheme.outlineVariant)) {
        Column(Modifier.padding(15.dp), verticalArrangement = Arrangement.spacedBy(9.dp), content = content)
    }
}

@Composable
internal fun AdaptiveRow(balanced: Boolean = false, leading: @Composable (Modifier) -> Unit, action: @Composable (Modifier) -> Unit) {
    BoxWithConstraints(Modifier.fillMaxWidth()) {
        if (maxWidth < 258.dp * LocalDensity.current.fontScale) {
            Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                leading(Modifier.fillMaxWidth())
                action(Modifier.fillMaxWidth())
            }
        } else {
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                leading(Modifier.weight(1f))
                action(if (balanced) Modifier.weight(1f) else Modifier)
            }
        }
    }
}

@Composable
internal fun PanelHeader(title: String, action: @Composable RowScope.() -> Unit = {}) {
    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
        Text(title, style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold, modifier = Modifier.weight(1f))
        action()
    }
}

@Composable
internal fun Muted(text: String, modifier: Modifier = Modifier, maxLines: Int = Int.MAX_VALUE) {
    Text(text, modifier, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant,
        maxLines = maxLines, overflow = TextOverflow.Ellipsis)
}

@Composable
internal fun Badge(label: String, color: Color = MaterialTheme.colorScheme.primary,
                   background: Color = color.copy(alpha = 0.13f)) {
    Text(label, Modifier.clip(RoundedCornerShape(100.dp)).background(background).padding(horizontal = 9.dp, vertical = 4.dp),
        color = color, style = MaterialTheme.typography.labelSmall, fontWeight = FontWeight.SemiBold, maxLines = 1)
}

@Composable
internal fun FavoriteIcon(favorite: Boolean) {
    val colors = MaterialTheme.colorScheme
    if (favorite) Icon(Icons.Filled.Star, null, Modifier.size(21.dp), tint = colors.tertiary)
    else Icon(painterResource(R.drawable.star_outline), null, Modifier.size(21.dp), tint = colors.onSurfaceVariant)
}

@Composable
internal fun FavoriteButton(name: String, favorite: Boolean, toggle: () -> Unit) {
    IconToggleButton(checked = favorite, onCheckedChange = { toggle() },
        modifier = Modifier.size(48.dp).semantics { contentDescription = "收藏 $name" }) {
        FavoriteIcon(favorite)
    }
}

@Composable
internal fun <T> Segments(title: String, items: List<T>, selected: T, label: (T) -> String,
                          preview: (@Composable (T) -> Unit)? = null, onSelect: (T) -> Unit) {
    if (items.isEmpty()) return
    val colors = MaterialTheme.colorScheme
    val density = LocalDensity.current
    val measurer = rememberTextMeasurer()
    val style = MaterialTheme.typography.labelLarge
    val names = items.associateWith(label)
    val width = remember(names, style, density) {
        val bold = style.copy(fontWeight = FontWeight.SemiBold)
        val widest = names.values.maxOf { measurer.measure(it, bold, softWrap = false).size.width }
        with(density) { maxOf(48.dp, widest.toDp() + 12.dp) * items.size + 6.dp }
    }
    BoxWithConstraints(Modifier.fillMaxWidth()) {
        if (width > maxWidth) {
            var open by remember { mutableStateOf(false) }
            Surface(onClick = { open = true }, color = colors.surfaceContainerLow, shape = Compact,
                modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp)) {
                Row(Modifier.padding(horizontal = 12.dp, vertical = 8.dp),
                    verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    preview?.invoke(selected)
                    Column(Modifier.weight(1f)) {
                        if (preview == null) Text(title, style = MaterialTheme.typography.labelMedium, color = colors.onSurfaceVariant)
                        Text(label(selected), style = style, fontWeight = FontWeight.SemiBold, color = colors.primary)
                    }
                    Icon(Icons.Default.KeyboardArrowDown, null, tint = colors.primary)
                }
            }
            DropdownMenu(expanded = open, onDismissRequest = { open = false }) {
                items.forEach { item ->
                    DropdownMenuItem(text = { Text(names.getValue(item)) },
                        leadingIcon = preview?.let { render -> { render(item) } },
                        trailingIcon = { if (item == selected) Icon(Icons.Default.Check, "已选择", tint = colors.primary) },
                        onClick = { open = false; if (item != selected) onSelect(item) })
                }
            }
        } else {
            Row(Modifier.fillMaxWidth().selectableGroup().clip(Compact)
                .background(colors.surfaceContainerLow).padding(3.dp)) {
                items.forEach { item ->
                    val active = selected == item
                    Surface(
                        selected = active, onClick = { if (!active) onSelect(item) },
                        modifier = Modifier.weight(1f).heightIn(min = 48.dp).semantics { role = Role.Tab },
                        color = if (active) colors.surface else Color.Transparent,
                        border = if (active) BorderStroke(1.dp, colors.outlineVariant) else null,
                        shape = RoundedCornerShape(9.dp)
                    ) {
                        Column(Modifier.padding(horizontal = 4.dp, vertical = 7.dp), horizontalAlignment = Alignment.CenterHorizontally,
                            verticalArrangement = Arrangement.spacedBy(5.dp, Alignment.CenterVertically)) {
                            preview?.invoke(item)
                            Text(names.getValue(item),
                                style = style, fontWeight = if (active) FontWeight.SemiBold else FontWeight.Medium,
                                color = if (active) colors.primary else colors.onSurfaceVariant,
                                textAlign = TextAlign.Center)
                        }
                    }
                }
            }
        }
    }
}

@Composable
internal fun <T> Picker(label: String, options: List<T>, onSelect: (T) -> Unit, name: (T) -> String) {
    var open by remember { mutableStateOf(false) }
    Box {
        OutlinedButton(onClick = { open = true }, contentPadding = PaddingValues(horizontal = 12.dp)) {
            Text(label, maxLines = 1, overflow = TextOverflow.Ellipsis)
            Icon(Icons.Default.KeyboardArrowDown, null, Modifier.padding(start = 4.dp).size(18.dp))
        }
        DropdownMenu(expanded = open, onDismissRequest = { open = false }) {
            for (item in options) DropdownMenuItem(text = { Text(name(item)) },
                trailingIcon = { if (name(item) == label) Icon(Icons.Default.Check, "已选择", tint = MaterialTheme.colorScheme.primary) },
                onClick = { open = false; onSelect(item) })
        }
    }
}

@Composable
internal fun FlyxFilterChip(selected: Boolean, onClick: () -> Unit, label: @Composable () -> Unit,
                            modifier: Modifier = Modifier, enabled: Boolean = true,
                            leadingIcon: (@Composable () -> Unit)? = null, trailingIcon: (@Composable () -> Unit)? = null) {
    val colors = MaterialTheme.colorScheme
    FilterChip(selected, onClick, label, modifier, enabled = enabled, leadingIcon = leadingIcon, trailingIcon = trailingIcon,
        shape = RoundedCornerShape(16.dp),
        colors = FilterChipDefaults.filterChipColors(
            selectedContainerColor = colors.primaryContainer, selectedLabelColor = colors.onPrimaryContainer,
            selectedLeadingIconColor = colors.primary, selectedTrailingIconColor = colors.primary
        ),
        border = if (selected) BorderStroke(1.dp, colors.primary.copy(alpha = 0.45f))
            else BorderStroke(1.dp, colors.outlineVariant))
}

/** Fit whole chips, keeping the selected filter and its count visible at large font scales. */
@Composable
internal fun <T> CountFilters(options: List<T>, selected: T, label: (T) -> String, select: (T) -> Unit) {
    val focus = LocalFocusManager.current
    val density = LocalDensity.current
    val measurer = rememberTextMeasurer(cacheSize = 16)
    val style = MaterialTheme.typography.labelLarge
    val labels = options.associateWith(label)
    val gap = 6.dp
    val widths = remember(labels, style, density) {
        labels.mapValues { (_, text) ->
            measurer.measure(text, style, softWrap = false).size.width + with(density) { 34.dp.roundToPx() }
        }
    }
    fun choose(value: T) {
        focus.clearFocus()
        select(value)
    }
    BoxWithConstraints(Modifier.fillMaxWidth()) {
        val available = constraints.maxWidth
        val spacing = with(density) { gap.roundToPx() }
        fun fits(items: List<T>, menu: Boolean): Boolean {
            val extra = if (menu) with(density) { 48.dp.roundToPx() } + spacing else 0
            return items.sumOf { widths.getValue(it) } + spacing * (items.size - 1) + extra <= available
        }
        val overflow = !fits(options, false)
        val shown = if (!overflow) options else {
            (options.size - 1 downTo 2).firstNotNullOfOrNull { size ->
                val prefix = options.take(size)
                val items = if (selected in prefix) prefix else prefix.dropLast(1) + selected
                items.takeIf { fits(it, true) }
            }.orEmpty()
        }
        if (shown.isEmpty()) {
            Picker("筛选 · " + label(selected), options, ::choose) { "筛选 · " + label(it) }
        } else {
            Row(horizontalArrangement = Arrangement.spacedBy(gap), verticalAlignment = Alignment.CenterVertically) {
                shown.forEach { option ->
                    FlyxFilterChip(selected == option, { choose(option) }, { Text(labels.getValue(option), style = style, maxLines = 1) })
                }
                if (overflow) {
                    var expanded by remember { mutableStateOf(false) }
                    Box {
                        OutlinedIconButton({ expanded = true }) { Icon(Icons.Default.KeyboardArrowDown, "全部筛选条件") }
                        DropdownMenu(expanded, { expanded = false }) {
                            options.forEach { item ->
                                DropdownMenuItem(text = { Text(labels.getValue(item)) },
                                    trailingIcon = { if (selected == item) Icon(Icons.Default.Check, "已选择") },
                                    onClick = { expanded = false; choose(item) })
                            }
                        }
                    }
                }
            }
        }
    }
}

@Composable
internal fun SearchField(text: String, onChange: (String) -> Unit, prompt: String, modifier: Modifier = Modifier,
                         compact: String = prompt) {
    val focus = LocalFocusManager.current
    val colors = MaterialTheme.colorScheme
    OutlinedTextField(
        text, onChange, modifier.fillMaxWidth().semantics { contentDescription = prompt }, shape = Compact, singleLine = true,
        textStyle = MaterialTheme.typography.bodyMedium,
        placeholder = {
            val style = MaterialTheme.typography.bodyMedium
            val width = rememberTextMeasurer().measure(prompt, style, softWrap = false).size.width
            BoxWithConstraints {
                Text(if (width <= constraints.maxWidth) prompt else compact, style = style, maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
        },
        leadingIcon = { Icon(Icons.Default.Search, null, Modifier.size(21.dp)) },
        trailingIcon = if (text.isEmpty()) null else {
            { IconButton({ onChange("") }) { Icon(Icons.Default.Close, "清除搜索", Modifier.size(19.dp)) } }
        },
        keyboardOptions = KeyboardOptions(imeAction = ImeAction.Search, autoCorrectEnabled = false),
        keyboardActions = KeyboardActions(onSearch = { focus.clearFocus() }),
        colors = OutlinedTextFieldDefaults.colors(
            focusedContainerColor = colors.surface, unfocusedContainerColor = colors.surface,
            unfocusedBorderColor = colors.outlineVariant
        )
    )
}

@Composable
internal fun Field(text: String, onChange: (String) -> Unit, label: String, modifier: Modifier = Modifier,
                   keyboard: KeyboardType = KeyboardType.Text, lines: Int = 1, secret: Boolean = false,
                   wrapPreview: Boolean = false, onSubmit: (() -> Unit)? = null) {
    OutlinedTextField(text, onChange, modifier.fillMaxWidth(), label = { Text(label) }, shape = Compact,
        singleLine = lines == 1 && !wrapPreview, minLines = lines,
        maxLines = if (wrapPreview) maxOf(lines, 4) else if (lines == 1) 1 else lines + 2,
        keyboardOptions = KeyboardOptions(keyboardType = keyboard,
            imeAction = if (onSubmit != null) ImeAction.Go else ImeAction.Default,
            autoCorrectEnabled = if (keyboard == KeyboardType.Uri || secret) false else null),
        keyboardActions = KeyboardActions(onGo = { onSubmit?.invoke() }),
        trailingIcon = if (onSubmit == null || text.isEmpty()) null else {
            { IconButton({ onChange("") }) { Icon(Icons.Default.Close, "清除地址", Modifier.size(19.dp)) } }
        },
        visualTransformation = if (secret) PasswordVisualTransformation() else VisualTransformation.None)
}

@Composable
internal fun SettingRow(title: String, detail: String? = null, onClick: (() -> Unit)? = null,
                        icon: Int? = null, extraDetail: String? = null, trailing: @Composable RowScope.() -> Unit = {}) {
    val click = if (onClick != null) Modifier.clickable(role = Role.Button, onClick = onClick) else Modifier
    Row(Modifier.fillMaxWidth().then(click).heightIn(min = if (onClick != null) 48.dp else 43.dp).padding(vertical = 4.dp),
        horizontalArrangement = Arrangement.spacedBy(9.dp), verticalAlignment = Alignment.CenterVertically) {
        if (icon != null) Icon(painterResource(icon), null, Modifier.size(22.dp), tint = MaterialTheme.colorScheme.primary)
        Column(Modifier.weight(1f)) {
            Text(title, style = MaterialTheme.typography.bodyMedium, fontWeight = FontWeight.Medium)
            if (detail != null && extraDetail != null) {
                val combined = "$detail · $extraDetail"
                val style = MaterialTheme.typography.bodySmall
                val measure = rememberTextMeasurer()
                BoxWithConstraints(Modifier.fillMaxWidth()) {
                    if (measure.measure(combined, style, softWrap = false).size.width <= constraints.maxWidth) {
                        Muted(combined)
                    } else {
                        Column { Muted(detail); Muted(extraDetail) }
                    }
                }
            } else if (detail != null) Muted(detail)
        }
        trailing()
        if (onClick != null) Icon(Icons.AutoMirrored.Filled.KeyboardArrowRight, null, Modifier.size(19.dp),
            tint = MaterialTheme.colorScheme.onSurfaceVariant)
    }
}

@Composable
internal fun CoreVersionList(versions: Map<ProxyEngine, String>, engine: ProxyEngine) {
    if (versions.isEmpty()) {
        Muted("正在读取内核版本")
        return
    }
    Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        for ((item, value) in versions) {
            val current = engine == item
            val label = if (current) "${item.title} · 当前" else item.title
            val color = if (current) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.onSurfaceVariant
            Row(Modifier.fillMaxWidth().semantics(mergeDescendants = true) {}, verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(7.dp)) {
                Text(label, Modifier.weight(1f), style = MaterialTheme.typography.bodySmall, fontWeight = FontWeight.Medium,
                    color = if (current) color else MaterialTheme.colorScheme.onSurface)
                Text(value, Modifier.weight(1f), style = MaterialTheme.typography.bodySmall, color = color,
                    fontFamily = FontFamily.Monospace, textAlign = TextAlign.End)
            }
        }
    }
}

@Composable
internal fun ToggleSetting(title: String, checked: Boolean, detail: String? = null, onChange: (Boolean) -> Unit) {
    val colors = MaterialTheme.colorScheme
    Column(Modifier.fillMaxWidth().toggleable(checked, role = Role.Switch, onValueChange = onChange)) {
        Row(Modifier.fillMaxWidth().heightIn(min = 48.dp), verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(12.dp)) {
            Text(title, Modifier.weight(1f), style = MaterialTheme.typography.bodyMedium, fontWeight = FontWeight.Medium)
            Switch(checked, onCheckedChange = null, colors = SwitchDefaults.colors(uncheckedTrackColor = colors.surfaceContainerHigh,
                uncheckedBorderColor = colors.onSurfaceVariant, uncheckedThumbColor = colors.onSurfaceVariant))
        }
        if (detail != null) Muted(detail, Modifier.padding(bottom = 5.dp))
    }
}

@Composable
internal fun Latency(value: Int?, running: Boolean = false, failure: Throwable? = null, badge: Boolean = false) {
    val colors = MaterialTheme.colorScheme
    val label = when {
        running -> "测速中"
        failure?.isProbeTimeout() == true -> "超时"
        failure != null -> "失败"
        value == null -> "未测速"
        else -> "$value ms"
    }
    val color = when {
        running -> colors.onSurfaceVariant
        failure != null -> colors.error
        value == null -> colors.onSurfaceVariant
        value < 180 -> colors.secondary
        else -> colors.primary
    }
    if (badge) Badge(label, color) else Text(label, color = color, style = MaterialTheme.typography.labelMedium,
        fontWeight = FontWeight.Medium, maxLines = 1, softWrap = false)
}

@Composable
internal fun NodeLatency(result: Result<Int>?, running: Boolean, badge: Boolean = false) =
    Latency(result?.getOrNull(), running, result?.exceptionOrNull(), badge)

@OptIn(ExperimentalLayoutApi::class)
@Composable
internal fun SubscriptionSyncButton(model: FlyxViewModel, feed: SubscriptionFeed, step: SyncStep?, compact: Boolean = false) {
    val url = feed.url ?: return
    val label = when (step) {
        SyncStep.QUEUED -> "取消排队"
        SyncStep.DOWNLOADING -> "取消下载"
        SyncStep.SAVING -> "保存中"
        null -> if (feed.syncError == null) "同步" else "重试"
    }
    val enabled = step != SyncStep.SAVING
    val onClick = { if (step == null) model.pull(url, null, feed) else model.cancelDownload(feed.id) }
    val target = Modifier.semantics { contentDescription = "$label · ${feed.name}" }
    val symbol: @Composable () -> Unit = {
        if (step == null) {
            Icon(Icons.Default.Refresh, null, Modifier.size(if (compact) 21.dp else 18.dp))
        } else {
            Box(Modifier.size(21.dp), contentAlignment = Alignment.Center) {
                CircularProgressIndicator(Modifier.fillMaxSize(), strokeWidth = 2.dp)
                if (enabled) Icon(Icons.Default.Close, null, Modifier.size(13.dp))
            }
        }
    }
    if (compact) IconButton(onClick, target, enabled = enabled) { symbol() }
    else TextButton(onClick, target, enabled = enabled) {
        symbol()
        Spacer(Modifier.width(4.dp))
        Text(if (enabled && step != null) "取消" else label)
    }
}

internal fun subscriptionDate(value: Double): String =
    SimpleDateFormat("M月d日 HH:mm", Locale.SIMPLIFIED_CHINESE).format(Date(((value + 978307200) * 1000).toLong()))

@Composable
internal fun SubscriptionSyncNotice(feed: SubscriptionFeed, expanded: Boolean = false) {
    val error = feed.syncError?.takeIf { it.isNotBlank() } ?: return
    val message = remember(error) { LogPrivacy.redact(error) }
    val attempted = feed.attemptedAt
    val partial = attempted != null && feed.syncedAt?.let { attempted <= it } == true
    val tone = if (partial) MaterialTheme.colorScheme.tertiary else MaterialTheme.colorScheme.error
    val header = if (partial) "部分格式未更新" else "本次同步失败"
    val whenText = remember(attempted) { attempted?.let { " · " + subscriptionDate(it) }.orEmpty() }
    Row(Modifier.fillMaxWidth().background(tone.copy(alpha = .07f), RoundedCornerShape(10.dp))
        .semantics(mergeDescendants = true) { }.padding(10.dp), horizontalArrangement = Arrangement.spacedBy(7.dp)) {
        Icon(Icons.Default.Warning, null, Modifier.size(16.dp), tint = tone)
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(3.dp)) {
            Text(header + whenText, style = MaterialTheme.typography.bodySmall, color = tone, fontWeight = FontWeight.SemiBold)
            Text(message, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurface,
                maxLines = if (expanded) Int.MAX_VALUE else 2, overflow = TextOverflow.Ellipsis)
        }
    }
}

@Composable
internal fun Quota(meta: SubscriptionMeta, compact: Boolean = false) {
    val colors = MaterialTheme.colorScheme
    val total = meta.totalBytes
    val remaining = meta.remainingBytes
    Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(if (compact) 5.dp else 8.dp)) {
        if (remaining != null && total != null) {
            val fraction = (meta.used.toDouble() / total).coerceIn(0.0, 1.0)
            val tone = when {
                remaining == 0L -> colors.error
                fraction >= .9 -> colors.tertiary
                else -> colors.primary
            }
            FlowRow(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween, verticalArrangement = Arrangement.spacedBy(3.dp)) {
                Text(if (remaining == 0L) "流量已用尽" else "剩余 "+byteCount(remaining),
                    color = if (fraction >= .9) tone else colors.onSurface, fontWeight = FontWeight.SemiBold,
                    style = if (compact) MaterialTheme.typography.bodyMedium else MaterialTheme.typography.titleLarge)
                Muted("总配额 "+byteCount(total))
            }
            val progress by animateFloatAsState(fraction.toFloat(), label = "quota")
            LinearProgressIndicator(progress = { progress }, color = tone, trackColor = colors.surfaceContainerHigh,
                modifier = Modifier.fillMaxWidth().height(5.dp).clip(RoundedCornerShape(8.dp)).semantics { contentDescription = "已用订阅流量" })
            if (!compact) {
                val percent = String.format(Locale.ROOT, "%.1f", 100.0 * meta.used / total).removeSuffix(".0")
                Muted("已用 ${byteCount(meta.used)} · $percent%")
            }
        } else if (total != null && total > 0L) {
            Muted("总配额 "+byteCount(total))
        } else {
            val label = if (total == 0L) "不限流量" else "未提供流量配额"
            Muted(if (meta.hasUsage) "已用 ${byteCount(meta.used)} · $label" else label)
        }
        meta.expiryMillis?.let { expiry ->
            val now by produceState(System.currentTimeMillis(), expiry) {
                while (true) { value = System.currentTimeMillis(); delay(60_000) }
            }
            val days = kotlin.math.ceil((expiry - now) / 86_400_000.0).toLong()
            val label = when {
                days <= 0 -> "已到期"
                days == 1L -> "24 小时内到期"
                else -> "$days 天后到期"
            }
            val date = remember(expiry) { SimpleDateFormat("yyyy年M月d日", Locale.SIMPLIFIED_CHINESE).format(Date(expiry)) }
            val tone = when { days <= 0 -> colors.error; days <= 7 -> colors.tertiary; else -> colors.onSurfaceVariant }
            FlowRow(Modifier.fillMaxWidth().semantics(mergeDescendants = true) {},
                horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                Text(label, style = MaterialTheme.typography.bodySmall, color = tone)
                Text(date, style = MaterialTheme.typography.bodySmall, color = tone)
            }
        }
        if (meta.expireTime == 0L) Muted("无到期限制")
        if (!compact) meta.notices.orEmpty().take(2).forEach { Muted(it, maxLines = 2) }
    }
}

internal enum class TrafficDirection(val label: String) {
    DOWN("下载"), UP("上传");

    fun rate(sample: TrafficSample): Long = if (this == DOWN) sample.download else sample.upload
}

@Composable
internal fun TrafficChart(samples: List<TrafficSample>, direction: TrafficDirection?, selection: Int?,
                          onSelect: (Int?) -> Unit) {
    val scheme = MaterialTheme.colorScheme
    val peak = maxOf(1024L, samples.maxOfOrNull { direction?.rate(it) ?: maxOf(it.upload, it.download) } ?: 0L).toFloat()
    val ceiling by animateFloatAsState(peak, tween(220), label = "traffic-scale")
    val choose by rememberUpdatedState(onSelect)
    val selectedIndex by rememberUpdatedState(selection)
    val last = samples.lastIndex
    if (last < 1) { Muted("等待流量数据"); return }
    val timeline = remember(samples) { TrafficTimeline(samples) }
    val latestScale by rememberUpdatedState(timeline)
    val position = selection ?: last
    val current = samples[position]
    val clock = remember(current.measuredAt) {
        current.measuredAt?.let { SimpleDateFormat("HH:mm:ss", Locale.ROOT).format(Date(it)) }.orEmpty()
    }
    Canvas(Modifier.fillMaxWidth().height(88.dp)
        .semantics {
            contentDescription = "最近${direction?.label ?: "上传和下载"}速率"
            val mode = if (selection == null) "实时" else "回看"
            stateDescription = "$mode $clock，下载 ${byteCount(current.download)}/s，上传 ${byteCount(current.upload)}/s"
            progressBarRangeInfo = ProgressBarRangeInfo(position.toFloat(), 0f..last.toFloat(), last - 1)
            setProgress { target ->
                if (!target.isFinite()) return@setProgress false
                onSelect(target.roundToInt().coerceIn(0, last))
                true
            }
            onClick(if (selection == null) "查看上一个采样" else "返回实时速率") {
                onSelect(if (selection == null) last - 1 else null)
                true
            }
        }
        .onKeyEvent { event ->
            if (event.type != KeyEventType.KeyDown) return@onKeyEvent false
            when (event.key) {
                Key.DirectionLeft -> onSelect((position - 1).coerceAtLeast(0))
                Key.DirectionRight -> onSelect((position + 1).coerceAtMost(last))
                Key.MoveHome -> onSelect(0)
                Key.MoveEnd -> onSelect(last)
                Key.Escape -> if (selection != null) onSelect(null) else return@onKeyEvent false
                else -> return@onKeyEvent false
            }
            true
        }
        .focusable()
        .pointerInput(Unit) {
            detectTapGestures { point ->
                val index = latestScale.nearest(point.x / size.width.coerceAtLeast(1))
                choose(index.takeUnless { it == selectedIndex })
            }
        }
        .pointerInput(Unit) {
            fun inspect(x: Float) {
                val index = latestScale.nearest(x / size.width.coerceAtLeast(1))
                if (index != selectedIndex) choose(index)
            }
            detectHorizontalDragGestures(onDragStart = { inspect(it.x) }) { change, _ ->
                inspect(change.position.x)
            }
        }) {
        val width = size.width
        val height = size.height
        fun x(index: Int) = width * timeline[index]
        for (index in 0..2) {
            val y = height * index / 2
            drawLine(scheme.outlineVariant, Offset(0f, y), Offset(width, y), .65.dp.toPx())
        }
        if (selection != null) {
            val x = x(selection)
            drawLine(scheme.onSurfaceVariant, Offset(x, 0f), Offset(x, height), 1.dp.toPx())
        }
        fun line(color: Color, channel: TrafficDirection) {
            fun y(index: Int) = height - height * .94f * (channel.rate(samples[index]) / ceiling).coerceIn(0f, 1f) - 1.dp.toPx()
            val path = Path().apply {
                moveTo(0f, y(0))
                for (i in 1..last) {
                    val mid = (x(i - 1) + x(i)) / 2f
                    cubicTo(mid, y(i - 1), mid, y(i), x(i), y(i))
                }
            }
            drawPath(path, color, style = Stroke(1.85.dp.toPx(), cap = StrokeCap.Round))
            path.lineTo(width, height)
            path.lineTo(0f, height)
            path.close()
            drawPath(path, Brush.verticalGradient(listOf(color.copy(alpha = .20f), color.copy(alpha = .01f))))
            if (selection != null) {
                val center = Offset(x(selection), y(selection))
                drawCircle(scheme.surface, 5.dp.toPx(), center)
                drawCircle(color, 3.5.dp.toPx(), center)
            }
        }
        if (direction != TrafficDirection.UP) line(scheme.primary, TrafficDirection.DOWN)
        if (direction != TrafficDirection.DOWN) line(scheme.secondary, TrafficDirection.UP)
    }
}

internal fun Context.copyText(label: String, value: String, sensitive: Boolean = false) {
    val clip = ClipData.newPlainText(label, value)
    if (sensitive) {
        clip.description.extras = android.os.PersistableBundle().apply {
            putBoolean("android.content.extra.IS_SENSITIVE", true)
        }
    }
    getSystemService(ClipboardManager::class.java).setPrimaryClip(clip)
}

@Composable
internal fun rememberPaste(): () -> String? {
    val context = LocalContext.current
    return { context.getSystemService(ClipboardManager::class.java).primaryClip?.getItemAt(0)?.coerceToText(context)?.toString() }
}
