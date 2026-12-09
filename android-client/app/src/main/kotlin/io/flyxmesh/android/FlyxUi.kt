package io.flyxmesh.android

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.tween
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.input.VisualTransformation
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import io.flyxmesh.android.core.*
import java.net.SocketTimeoutException
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

private val Light = lightColorScheme(
    primary = Color(0xFF2855B3), onPrimary = Color.White, primaryContainer = Color(0xFFDFE8FF), onPrimaryContainer = Color(0xFF17376F),
    background = Color(0xFFF5F6F8), surface = Color(0xFFFCFCFD), surfaceVariant = Color(0xFFF1F3F6),
    surfaceContainer = Color(0xFFEDF0F5), surfaceContainerHigh = Color(0xFFE7ECF3), onBackground = Color(0xFF1D2634),
    onSurface = Color(0xFF1D2634), onSurfaceVariant = Color(0xFF515E70), outlineVariant = Color(0xFFD9DFE7),
    secondary = Color(0xFF18704A), secondaryContainer = Color(0xFFDDF3E8), onSecondaryContainer = Color(0xFF145C3E),
    error = Color(0xFFA12C3D)
)
private val Dark = darkColorScheme(
    primary = Color(0xFFA6BDFF), onPrimary = Color(0xFF18264C), primaryContainer = Color(0xFF2B3D64), onPrimaryContainer = Color(0xFFD9E2FF),
    background = Color(0xFF181B21), surface = Color(0xFF232831), surfaceVariant = Color(0xFF1B2028),
    surfaceContainer = Color(0xFF272D36), surfaceContainerHigh = Color(0xFF2D3440), onBackground = Color(0xFFE9EDF5),
    onSurface = Color(0xFFE9EDF5), onSurfaceVariant = Color(0xFFAFBACC), outlineVariant = Color(0xFF3A4350),
    secondary = Color(0xFF84D7AC), secondaryContainer = Color(0xFF254638), onSecondaryContainer = Color(0xFFB3E6C9),
    error = Color(0xFFF6A1AE)
)

private val Plate = RoundedCornerShape(18.dp)
internal val Compact = RoundedCornerShape(12.dp)

@Composable
fun FlyxTheme(dark: Boolean, content: @Composable () -> Unit) =
    MaterialTheme(colorScheme = if (dark) Dark else Light, content = content)

@Composable
internal fun Page(modifier: Modifier = Modifier, state: LazyListState = rememberLazyListState(), content: LazyListScope.() -> Unit) {
    LazyColumn(modifier, state = state, contentPadding = PaddingValues(start = 16.dp, end = 16.dp, top = 12.dp, bottom = 22.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp), content = content)
}

@Composable
internal fun PageTitle(title: String, back: (() -> Unit)? = null, trailing: @Composable RowScope.() -> Unit = {}) {
    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
        if (back != null) IconButton(back, modifier = Modifier.size(44.dp)) { Icon(Icons.AutoMirrored.Filled.ArrowBack, "返回") }
        Text(title, style = MaterialTheme.typography.headlineMedium, fontWeight = FontWeight.Bold, modifier = Modifier.weight(1f))
        trailing()
    }
}

@Composable
internal fun Panel(modifier: Modifier = Modifier, content: @Composable ColumnScope.() -> Unit) {
    Surface(modifier.fillMaxWidth(), shape = Plate, color = MaterialTheme.colorScheme.surface) {
        Column(Modifier.padding(15.dp), verticalArrangement = Arrangement.spacedBy(9.dp), content = content)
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
internal fun <T> Segments(items: List<T>, selected: T, label: (T) -> String, onSelect: (T) -> Unit) {
    Row(Modifier.fillMaxWidth().clip(Compact).background(MaterialTheme.colorScheme.surfaceContainer).padding(3.dp)) {
        items.forEach { item ->
            val active = selected == item
            Surface(
                modifier = Modifier.weight(1f).heightIn(min = 38.dp).semantics { this.selected = active }, onClick = { onSelect(item) },
                color = if (active) MaterialTheme.colorScheme.primaryContainer else Color.Transparent,
                shape = RoundedCornerShape(9.dp)
            ) {
                Box(contentAlignment = Alignment.Center) {
                    Text(label(item), Modifier.padding(horizontal = 3.dp, vertical = 8.dp),
                        style = MaterialTheme.typography.labelMedium, fontWeight = if (active) FontWeight.SemiBold else FontWeight.Normal,
                        color = if (active) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.onSurfaceVariant,
                        maxLines = 1, overflow = TextOverflow.Ellipsis)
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
            Text(" ▾")
        }
        DropdownMenu(expanded = open, onDismissRequest = { open = false }) {
            for (item in options) DropdownMenuItem(text = { Text(name(item)) }, onClick = { open = false; onSelect(item) })
        }
    }
}

@Composable
internal fun Field(text: String, onChange: (String) -> Unit, label: String, modifier: Modifier = Modifier.fillMaxWidth(),
                   keyboard: KeyboardType = KeyboardType.Text, lines: Int = 1, secret: Boolean = false) {
    OutlinedTextField(text, onChange, modifier, label = { Text(label) }, shape = Compact,
        singleLine = lines == 1, minLines = lines, maxLines = if (lines == 1) 1 else lines + 2,
        keyboardOptions = KeyboardOptions(keyboardType = keyboard),
        visualTransformation = if (secret) PasswordVisualTransformation() else VisualTransformation.None)
}

@Composable
internal fun SettingRow(title: String, detail: String? = null, onClick: (() -> Unit)? = null, trailing: @Composable RowScope.() -> Unit = {}) {
    val click = if (onClick != null) Modifier.clickable(role = Role.Button, onClick = onClick) else Modifier
    Row(Modifier.fillMaxWidth().then(click).heightIn(min = 43.dp).padding(vertical = 4.dp), verticalAlignment = Alignment.CenterVertically) {
        Column(Modifier.weight(1f)) {
            Text(title, style = MaterialTheme.typography.bodyMedium, fontWeight = FontWeight.Medium)
            if (detail != null) Muted(detail)
        }
        trailing()
        if (onClick != null) Text("›", fontSize = 22.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
    }
}

@Composable
internal fun Latency(value: Int?, running: Boolean = false, failure: Throwable? = null) {
    val colors = MaterialTheme.colorScheme
    val label = when {
        running -> "测速中"
        failure is SocketTimeoutException -> "超时"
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
    Text(label, color = color, style = MaterialTheme.typography.labelMedium, maxLines = 1, fontFamily = FontFamily.Monospace)
}

@Composable
internal fun NodeLatency(result: Result<Int>?, running: Boolean) =
    Latency(result?.getOrNull(), running, result?.exceptionOrNull())

@Composable
internal fun Quota(meta: SubscriptionMeta) {
    val total = meta.totalBytes ?: 0
    if (total > 0) {
        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
            Muted("已用 ${byteCount(meta.used)}")
            Muted("总量 ${byteCount(total)}")
        }
        val progress by animateFloatAsState((meta.used.toDouble() / total).toFloat().coerceIn(0f, 1f), label = "quota")
        LinearProgressIndicator(progress = { progress }, modifier = Modifier.fillMaxWidth().height(5.dp).clip(RoundedCornerShape(8.dp)))
    } else if (meta.used > 0) Muted("已用 ${byteCount(meta.used)}")
    meta.expireTime?.takeIf { it in 1..253402300799L }?.let {
        Muted("到期 · ${SimpleDateFormat("yyyy年M月d日", Locale.SIMPLIFIED_CHINESE).format(Date(it * 1000))}")
    }
    meta.notices.orEmpty().take(2).forEach { Muted(it, maxLines = 2) }
}

@Composable
internal fun TrafficChart(samples: List<TrafficSample>, modifier: Modifier = Modifier.fillMaxWidth().height(76.dp)) {
    val scheme = MaterialTheme.colorScheme
    val peak = maxOf(1024L, samples.maxOfOrNull { maxOf(it.upload, it.download) } ?: 0L).toFloat()
    val ceiling by animateFloatAsState(peak, tween(450), label = "traffic-scale")
    Canvas(modifier) {
        val width = size.width
        val height = size.height
        for (index in 0..3) {
            val y = height * index / 3
            drawLine(scheme.outlineVariant.copy(alpha = .64f), Offset(0f, y), Offset(width, y), 1.dp.toPx())
        }
        val values = (List((36 - samples.size).coerceAtLeast(0)) { TrafficSample(0, 0) } + samples.takeLast(36))
        fun line(color: Color, value: (TrafficSample) -> Long) {
            val points = values.mapIndexed { index, sample -> Offset(width * index / (values.size - 1), height -
                height * .95f * (value(sample) / ceiling).coerceIn(0f, 1f) - 1.dp.toPx()) }
            val path = Path().apply {
                moveTo(points.first().x, points.first().y)
                for ((start, end) in points.zipWithNext()) {
                    val mid = (start.x + end.x) / 2
                    cubicTo(mid, start.y, mid, end.y, end.x, end.y)
                }
            }
            drawPath(path, color, style = Stroke(2.dp.toPx(), cap = StrokeCap.Round))
        }
        line(scheme.primary) { it.download }
        line(scheme.secondary) { it.upload }
    }
}

internal fun Context.copyText(label: String, value: String) {
    getSystemService(ClipboardManager::class.java).setPrimaryClip(ClipData.newPlainText(label, value))
}

@Composable
internal fun rememberPaste(): () -> String? {
    val context = LocalContext.current
    return { context.getSystemService(ClipboardManager::class.java).primaryClip?.getItemAt(0)?.coerceToText(context)?.toString() }
}
