package com.localrecorder.shengjian

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Intent
import android.widget.Toast
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.localrecorder.diagnostics.ErrorLogEntry
import com.localrecorder.live.GeminiLiveAdapter
import com.localrecorder.live.LiveServiceProfile
import com.localrecorder.live.SonioxAdapter
import com.localrecorder.shengjian.ui.theme.Design
import java.text.DateFormat
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone

/** Settings → 错误日志: the redacted local error log, newest first (docs/ERROR-LOG.md). */
@OptIn(ExperimentalLayoutApi::class)
@Composable
internal fun ErrorLogScreen(log: AppErrorLog, onBack: () -> Unit) {
    BackHandler(onBack = onBack)
    val context = LocalContext.current
    val count by log.count.collectAsStateWithLifecycle()
    var entries by remember { mutableStateOf<List<ErrorLogEntry>?>(null) }
    var expanded by remember { mutableStateOf(setOf<String>()) }
    var confirmClear by rememberSaveable { mutableStateOf(false) }
    // Opening the viewer prunes expired days, then reads.
    LaunchedEffect(Unit) { log.load { entries = it } }
    val shown = entries.orEmpty()
    var pendingDocument by remember { mutableStateOf<String?>(null) }
    val save = rememberLauncherForActivityResult(ActivityResultContracts.CreateDocument("text/plain")) { uri ->
        val text = pendingDocument
        pendingDocument = null
        if (uri != null && text != null) {
            val ok = try {
                context.contentResolver.openOutputStream(uri, "wt")?.use { it.write(text.toByteArray(Charsets.UTF_8)) } != null
            } catch (_: Exception) {
                false
            }
            Toast.makeText(context, if (ok) R.string.saved else R.string.save_failed, Toast.LENGTH_SHORT).show()
        }
    }
    fun copy(list: List<ErrorLogEntry>) {
        if (list.isEmpty()) return
        context.getSystemService(ClipboardManager::class.java)
            ?.setPrimaryClip(ClipData.newPlainText(context.getString(R.string.error_log_title), ErrorLogEntry.report(list)))
        Toast.makeText(context, R.string.copied, Toast.LENGTH_SHORT).show()
    }
    val fileName = remember(shown) {
        val stamp = SimpleDateFormat("yyyyMMdd-HHmmss", Locale.US).apply { timeZone = TimeZone.getTimeZone("UTC") }.format(Date())
        "声笺-errors-$stamp.txt"
    }

    val colors = MaterialTheme.colorScheme
    Surface(Modifier.fillMaxSize(), color = colors.surface) {
        Column(Modifier.fillMaxSize().safeDrawingPadding()) {
            Row(
                Modifier.fillMaxWidth().padding(horizontal = Design.spaceSm, vertical = Design.spaceXs),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Tool(R.drawable.ic_arrow_back, stringResource(R.string.back), click = onBack)
                Text(stringResource(R.string.error_log_title), style = Design.title, modifier = Modifier.weight(1f))
                Text(stringResource(R.string.error_log_count, count), style = Design.caption, color = colors.onSurfaceVariant,
                    modifier = Modifier.padding(end = Design.spaceSm))
            }
            HorizontalDivider(color = colors.outlineVariant)
            LazyColumn(
                Modifier.weight(1f).fillMaxWidth(),
                contentPadding = PaddingValues(horizontal = Design.spaceMd, vertical = Design.spaceMd),
                verticalArrangement = Arrangement.spacedBy(10.dp),
            ) {
                item {
                    Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                        Text(stringResource(R.string.error_log_note), style = Design.source, color = colors.onSurface)
                        Text(stringResource(R.string.error_log_privacy), style = Design.caption, color = colors.onSurfaceVariant)
                        FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                            OutlinedButton(onClick = { copy(shown) }, enabled = shown.isNotEmpty()) { Text(stringResource(R.string.error_log_copy_all)) }
                            OutlinedButton(onClick = {
                                pendingDocument = ErrorLogEntry.report(shown) + "\n"
                                try { save.launch(fileName) } catch (_: Exception) { pendingDocument = null }
                            }, enabled = shown.isNotEmpty()) { Text(stringResource(R.string.error_log_export)) }
                            OutlinedButton(onClick = {
                                val send = Intent(Intent.ACTION_SEND).setType("text/plain")
                                    .putExtra(Intent.EXTRA_TEXT, ErrorLogEntry.report(shown))
                                    .putExtra(Intent.EXTRA_TITLE, fileName)
                                context.startActivity(Intent.createChooser(send, context.getString(R.string.error_log_title)))
                            }, enabled = shown.isNotEmpty()) { Text(stringResource(R.string.error_log_share)) }
                            TextButton(
                                onClick = { confirmClear = true },
                                enabled = count > 0 || shown.isNotEmpty(),
                                colors = ButtonDefaults.textButtonColors(contentColor = colors.error),
                            ) { Text(stringResource(R.string.error_log_clear)) }
                        }
                    }
                }
                if (shown.isEmpty()) {
                    item {
                        Text(
                            stringResource(if (entries == null) R.string.error_log_loading else R.string.error_log_empty),
                            style = Design.source, color = colors.onSurfaceVariant,
                            modifier = Modifier.fillMaxWidth().padding(vertical = 32.dp),
                        )
                    }
                }
                itemsIndexed(shown, key = { index, entry -> "$index:${entry.timestamp}" }) { index, entry ->
                    val id = "$index:${entry.timestamp}"
                    ErrorLogRow(entry, expanded = id in expanded, toggle = {
                        expanded = if (id in expanded) expanded - id else expanded + id
                    }, copy = { copy(listOf(entry)) })
                }
            }
        }
    }
    if (confirmClear) {
        ConfirmDialog(
            stringResource(R.string.error_log_clear_title),
            stringResource(R.string.error_log_clear_message, count),
            stringResource(R.string.error_log_clear_confirm),
            onDismiss = { confirmClear = false },
            onConfirm = {
                confirmClear = false
                log.clear { entries = emptyList() }
            },
        )
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun ErrorLogRow(entry: ErrorLogEntry, expanded: Boolean, toggle: () -> Unit, copy: () -> Unit) {
    val colors = MaterialTheme.colorScheme
    Surface(color = colors.surfaceContainerLow, shape = RoundedCornerShape(Design.radiusCard), modifier = Modifier.fillMaxWidth()) {
        Column(
            Modifier.fillMaxWidth().clickable(onClick = toggle).padding(Design.spaceMd),
            verticalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
                Text(localTime(entry), style = Design.caption, color = colors.onSurfaceVariant)
                Text(stringResource(categoryTitle(entry.category)), style = Design.caption.copy(fontWeight = FontWeight.SemiBold), color = colors.error)
                Text(serviceName(entry), style = Design.caption, color = colors.onSurfaceVariant, maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
            (entry.userMessage ?: entry.detail)?.let {
                Text(it, style = Design.source, color = colors.onSurface, maxLines = if (expanded) Int.MAX_VALUE else 2, overflow = TextOverflow.Ellipsis)
            }
            if (entry.chips.isNotEmpty()) {
                FlowRow(horizontalArrangement = Arrangement.spacedBy(4.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                    entry.chips.forEach { chip ->
                        Surface(color = colors.errorContainer, shape = RoundedCornerShape(50)) {
                            Text(chip, style = Design.caption.copy(fontFamily = FontFamily.Monospace), color = colors.onErrorContainer,
                                modifier = Modifier.padding(horizontal = 8.dp, vertical = 2.dp))
                        }
                    }
                }
            }
            if (expanded) {
                SelectionContainer {
                    Text(entry.report, style = Design.caption.copy(fontFamily = FontFamily.Monospace), color = colors.onSurfaceVariant,
                        modifier = Modifier.fillMaxWidth())
                }
                TextButton(onClick = copy, contentPadding = PaddingValues(horizontal = 0.dp)) { Text(stringResource(R.string.error_log_copy_one)) }
            }
        }
    }
}

private fun categoryTitle(category: String): Int = when (category) {
    "test_connection" -> R.string.error_log_category_test
    "session_interrupted" -> R.string.error_log_category_interrupted
    "audio_error" -> R.string.error_log_category_audio
    "engine_error" -> R.string.error_log_category_engine
    else -> R.string.error_log_category_session_error
}

private fun serviceName(entry: ErrorLogEntry): String = when (entry.protocolID) {
    LiveServiceProfile.QWEN_PROTOCOL_ID -> "Qwen LiveTranslate"
    GeminiLiveAdapter.PROTOCOL_ID -> "Gemini Live"
    LiveServiceProfile.VOLC_AST_PROTOCOL_ID -> "Seed-LiveInterpret 2.0"
    SonioxAdapter.PROTOCOL_ID -> "Soniox"
    "audio-input" -> entry.sessionParams["audioSource"].orEmpty()
    else -> entry.protocolID.orEmpty()
}

private fun localTime(entry: ErrorLogEntry): String =
    entry.epochMs?.let { DateFormat.getDateTimeInstance(DateFormat.SHORT, DateFormat.MEDIUM).format(Date(it)) } ?: entry.timestamp
