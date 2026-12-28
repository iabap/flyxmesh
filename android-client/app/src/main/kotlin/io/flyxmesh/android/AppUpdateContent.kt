package io.flyxmesh.android

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.relocation.BringIntoViewRequester
import androidx.compose.foundation.relocation.bringIntoViewRequester
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Check
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.layout.boundsInWindow
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import io.flyxmesh.android.core.UpdateManifestParser
import io.flyxmesh.android.core.UpdatePackage
import java.text.DateFormat
import java.util.Date

private fun releaseLabel(version: String) = "v" + version.trim().removePrefix("v").removePrefix("V")

@Composable
internal fun AppUpdateContent(model: FlyxViewModel, state: AppUpdateState, summary: Boolean) {
    val context = LocalContext.current
    val colors = MaterialTheme.colorScheme
    val info = state.info
    val phase = state.phase
    val busy = state.inProgress
    val ready = phase == UpdatePhase.READY
    val retry = phase == UpdatePhase.DOWNLOAD_FAILED
    val installed = releaseLabel(BuildConfig.VERSION_NAME)
    val edition = when {
        !BuildConfig.HAS_FLYX_CORE -> "仅 HTTPS"
        BuildConfig.FLYX_ABI == "arm64-v8a" -> "全内核 · ARM64"
        else -> "全内核 · 通用版"
    }
    val openReleases = {
        if (!AppUpdater.openReleasePage(context, info?.releaseUrl ?: UpdateManifestParser.DEFAULT_RELEASES_PAGE)) {
            model.notify("无法打开发布页，请检查浏览器设置")
        }
    }
    FlowRow(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween,
        itemVerticalAlignment = Alignment.CenterVertically) {
        Text(if (summary) "应用更新" else "版本与内核", Modifier.padding(end = 6.dp),
            style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold)
        when {
            busy -> TextButton(model::cancelUpdate) { Text(if (phase == UpdatePhase.CHECKING) "取消检查" else "取消") }
            summary -> TextButton(model::dismissUpdateBanner) { Text("稍后") }
            else -> TextButton({ model.checkUpdates() }) {
                Text(if (phase == UpdatePhase.ERROR) "重新检查" else "检查更新")
            }
        }
    }

    if (!state.hasUpdate || info == null) {
        Text("FlyxMesh $installed", style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.SemiBold)
        Muted("$edition · 构建 ${BuildConfig.VERSION_CODE}")
        when (phase) {
            UpdatePhase.CHECKING -> {
                LinearProgressIndicator(modifier = Modifier.fillMaxWidth())
                Muted("正在检查 Android 更新…")
            }
            UpdatePhase.UP_TO_DATE -> {
                val time = remember(state.checkedAt) { DateFormat.getTimeInstance(DateFormat.SHORT).format(Date(state.checkedAt)) }
                Row(Modifier.semantics(mergeDescendants = true) { liveRegion = LiveRegionMode.Polite },
                    horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
                    Icon(Icons.Default.Check, null, Modifier.size(17.dp), tint = colors.primary)
                    Muted("暂无可用更新 · $time 检查")
                }
            }
            UpdatePhase.ERROR -> {
                state.error?.let { UpdateMessage(it) }
                TextButton(openReleases) { Text("查看发布页") }
            }
            else -> Unit
        }
        return
    }

    val blocked = remember(info) { UpdatePackage.blockedReason(info, BuildConfig.VERSION_CODE) }
    val latest = releaseLabel(info.version)
    val next = if (installed == latest && info.versionCode != null) "$latest · 构建 ${info.versionCode}" else latest
    val installedBuild = if (installed == latest) " · 构建 ${BuildConfig.VERSION_CODE}" else ""
    val size = if (info.size in 1..UpdatePackage.MAX_BYTES) {
        " · " + byteCount(info.size).replace(' ', '\u00A0')
    } else ""
    Row(Modifier.fillMaxWidth().semantics(mergeDescendants = true) {},
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
        Surface(color = colors.primaryContainer, shape = MaterialTheme.shapes.medium) {
            Box(Modifier.size(44.dp), contentAlignment = Alignment.Center) {
                if (ready) Icon(Icons.Default.Check, null, tint = colors.onPrimaryContainer)
                else Icon(painterResource(R.drawable.app_update), null, tint = colors.onPrimaryContainer)
            }
        }
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
            Text(next, style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.SemiBold)
            Muted("$edition$size")
        }
    }
    var expanded by rememberSaveable(info.version) { mutableStateOf(false) }
    val notes = !summary && !busy && info.notes.isNotBlank()
    FlowRow(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween,
        itemVerticalAlignment = Alignment.CenterVertically) {
        Muted("已安装 $installed$installedBuild")
        if (notes) {
            TextButton({ expanded = !expanded }) { Text(if (expanded) "收起说明" else "查看更新说明") }
        }
    }
    if (notes && expanded) Muted(info.notes)
    if (state.olderManifest) Muted("当前显示上次发布的清单，最新版本暂时无法确认。")
    val actionArea = remember { BringIntoViewRequester() }
    var watching by remember { mutableStateOf(false) }
    var previousPhase by remember { mutableStateOf(phase) }
    LaunchedEffect(phase) {
        val finished = previousPhase == UpdatePhase.DOWNLOADING || previousPhase == UpdatePhase.VERIFYING
        previousPhase = phase
        if (finished && (ready || retry) && watching) {
            withFrameNanos { }
            actionArea.bringIntoView()
        }
    }
    Column(Modifier.fillMaxWidth().bringIntoViewRequester(actionArea).onGloballyPositioned {
        if (busy) watching = it.boundsInWindow().height > 0f
    }, verticalArrangement = Arrangement.spacedBy(9.dp)) {
        when {
            busy -> DownloadProgress(state)
            ready -> Muted("已核对 SHA-256 和应用签名。点「立即安装」后由系统确认。")
            blocked != null -> Muted(blocked)
        }
        state.error?.let { UpdateMessage(it) }
        if (!busy) {
            FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                if (ready) {
                    Button(model::installDownloadedApk) { Text("立即安装") }
                } else if (blocked == null) {
                    Button(model::downloadUpdate) { Text(if (retry) "重试下载" else "下载更新") }
                }
                TextButton(openReleases) { Text("查看发布页") }
            }
        }
    }
}

@Composable
private fun UpdateMessage(message: String) {
    Text(message, Modifier.semantics { liveRegion = LiveRegionMode.Polite }, color = MaterialTheme.colorScheme.error,
        style = MaterialTheme.typography.bodyMedium)
}

@Composable
private fun DownloadProgress(state: AppUpdateState) {
    val done = state.downloadedBytes
    val total = state.totalBytes
    val verifying = state.phase == UpdatePhase.VERIFYING
    if (!verifying && total > 0) {
        LinearProgressIndicator(progress = { (done.toFloat() / total.toFloat()).coerceIn(0f, 1f) },
            modifier = Modifier.fillMaxWidth())
        Muted("已下载 ${byteCount(done)} / ${byteCount(total)} · ${done * 100 / total}%")
    } else {
        LinearProgressIndicator(modifier = Modifier.fillMaxWidth())
        Muted(when {
            verifying -> "正在核对 SHA-256 和应用签名…"
            done > 0 -> "已下载 ${byteCount(done)}"
            else -> "正在连接下载服务…"
        })
    }
}
