package com.localrecorder.shengjian

import android.content.ActivityNotFoundException
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Intent
import android.net.Uri
import androidx.annotation.StringRes
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.animateColorAsState
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.tween
import androidx.compose.animation.expandVertically
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.shrinkVertically
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.Saver
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.delay
import com.localrecorder.live.LiveServiceGuide
import com.localrecorder.live.LiveServiceProfile
import com.localrecorder.live.LiveTranslateConfig
import com.localrecorder.shengjian.ui.theme.Design
import com.localrecorder.shengjian.ui.theme.LocalStatusColors
import org.json.JSONObject

internal val profileSaver = Saver<LiveServiceProfile, String>(
    save = { it.json().toString() },
    restore = { LiveServiceProfile.parse(JSONObject(it)) },
)

@Composable
internal fun LiveServiceCardSelector(
    profile: LiveServiceProfile,
    saved: LiveTranslateConfig,
    configuredProfileIDs: Set<String>,
    currentKeySaved: Boolean,
    enabled: Boolean,
    onSelect: (LiveServiceProfile) -> Unit,
) {
    val colors = MaterialTheme.colorScheme
    val statusColors = LocalStatusColors.current

    Column(
        Modifier.fillMaxWidth(),
        verticalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        saved.catalog.profiles.forEach { item ->
            val selected = item.id == profile.id
            val configured = if (selected) currentKeySaved else item.id in configuredProfileIDs
            val containerColor by animateColorAsState(
                targetValue = if (selected) colors.primaryContainer.copy(alpha = 0.55f) else colors.surfaceContainerLowest,
                animationSpec = tween(180),
                label = "serviceCardContainer",
            )
            val borderColor by animateColorAsState(
                targetValue = if (selected) colors.primary else colors.outlineVariant,
                animationSpec = tween(180),
                label = "serviceCardBorder",
            )
            val subtitleRes = when {
                item.isGeminiLive -> R.string.service_subtitle_gemini
                item.isVolcAst -> R.string.service_subtitle_volc
                item.isSoniox -> R.string.service_subtitle_soniox
                else -> R.string.service_subtitle_qwen
            }

            Surface(
                onClick = { if (!selected) onSelect(item) },
                enabled = enabled,
                shape = RoundedCornerShape(Design.radiusButton),
                color = containerColor,
                border = BorderStroke(if (selected) 1.5.dp else 1.dp, borderColor),
                modifier = Modifier
                    .fillMaxWidth()
                    .heightIn(min = 56.dp),
            ) {
                Row(
                    Modifier
                        .fillMaxWidth()
                        .padding(horizontal = 14.dp, vertical = 10.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(12.dp),
                ) {
                    Box(
                        Modifier
                            .size(18.dp)
                            .clip(CircleShape)
                            .border(
                                width = if (selected) 5.dp else 1.5.dp,
                                color = if (selected) colors.primary else colors.outline,
                                shape = CircleShape,
                            ),
                        contentAlignment = Alignment.Center,
                    ) {}

                    Column(
                        Modifier.weight(1f),
                        verticalArrangement = Arrangement.Center,
                    ) {
                        Text(
                            item.name,
                            style = MaterialTheme.typography.bodyMedium.copy(
                                fontWeight = if (selected) FontWeight.SemiBold else FontWeight.Medium,
                            ),
                            color = if (selected) colors.onPrimaryContainer else colors.onSurface,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                        Text(
                            stringResource(subtitleRes),
                            style = Design.caption,
                            color = if (selected) colors.onPrimaryContainer.copy(alpha = 0.8f) else colors.onSurfaceVariant,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }

                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(5.dp),
                    ) {
                        Box(
                            Modifier
                                .size(8.dp)
                                .clip(CircleShape)
                                .background(
                                    if (configured) statusColors.complete
                                    else colors.outlineVariant.copy(alpha = 0.7f),
                                ),
                        )
                        if (configured) {
                            Text(
                                stringResource(R.string.key_configured_short),
                                style = Design.caption.copy(fontWeight = FontWeight.Medium),
                                color = statusColors.complete,
                                maxLines = 1,
                            )
                        }
                    }
                }
            }
        }
    }
}

/** Localized texts of a built-in service card; the URL and protocol facts come from [LiveServiceGuide]. */
private class ServiceGuideTexts(
    val tags: List<Int>,
    @StringRes val summary: Int,
    @StringRes val fields: Int,
)

private fun serviceGuideTexts(profile: LiveServiceProfile): ServiceGuideTexts = when {
    profile.isSoniox -> ServiceGuideTexts(
        listOf(R.string.tag_fast_soniox, R.string.tag_network_overseas, R.string.tag_subtitles_only),
        R.string.service_summary_soniox, R.string.service_prompt_fields_soniox,
    )
    profile.isVolcAst -> ServiceGuideTexts(
        listOf(R.string.tag_precision_volc, R.string.tag_network_cn_direct, R.string.tag_speech_voice_clone),
        R.string.service_summary_volc, R.string.service_prompt_fields_volc,
    )
    profile.isGeminiLive -> ServiceGuideTexts(
        listOf(R.string.tag_precision_gemini, R.string.tag_network_google, R.string.tag_speech_supported),
        R.string.service_summary_gemini, R.string.service_prompt_fields_gemini,
    )
    else -> ServiceGuideTexts(
        listOf(R.string.tag_precision_qwen, R.string.tag_network_multi_region, R.string.tag_speech_supported),
        R.string.service_summary_qwen, R.string.service_prompt_fields_qwen,
    )
}

/**
 * Capability tags, a one-line summary, the official guide link and the "copy prompt for AI" button of the
 * selected service. The prompt is a static template in the interface language; it never contains a key.
 */
@Composable
internal fun LiveServiceGuidePanel(profile: LiveServiceProfile) {
    val context = LocalContext.current
    val colors = MaterialTheme.colorScheme
    val texts = serviceGuideTexts(profile)
    var copied by remember(profile.id) { mutableStateOf(false) }
    LaunchedEffect(copied) {
        if (copied) {
            delay(2_000)
            copied = false
        }
    }
    Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(6.dp)) {
        Row(
            Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()),
            horizontalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            texts.tags.forEach { tag ->
                Surface(
                    shape = CircleShape,
                    color = colors.surfaceContainerLow,
                    border = BorderStroke(1.dp, colors.outlineVariant),
                ) {
                    Text(
                        stringResource(tag),
                        style = Design.caption.copy(fontWeight = FontWeight.Medium),
                        color = colors.onSurfaceVariant,
                        maxLines = 1,
                        modifier = Modifier.padding(horizontal = 10.dp, vertical = 3.dp),
                    )
                }
            }
        }
        Text(stringResource(texts.summary), style = Design.caption, color = colors.onSurfaceVariant)
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(4.dp)) {
            TextButton(
                onClick = {
                    try {
                        context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(LiveServiceGuide.guideUrl(profile))))
                    } catch (_: ActivityNotFoundException) {
                        // No browser installed; the link is also part of the copied prompt.
                    }
                },
                modifier = Modifier.heightIn(min = 40.dp),
            ) {
                Text(stringResource(R.string.service_guide_link), style = Design.caption.copy(fontWeight = FontWeight.Medium))
            }
            TextButton(
                onClick = {
                    val prompt = LiveServiceGuide.prompt(
                        profile,
                        context.getString(R.string.service_ai_prompt_template),
                        context.getString(texts.fields),
                    )
                    context.getSystemService(ClipboardManager::class.java)
                        ?.setPrimaryClip(ClipData.newPlainText(context.getString(R.string.service_ai_prompt_clipboard), prompt))
                    copied = true
                },
                modifier = Modifier.heightIn(min = 40.dp),
            ) {
                Glyph(if (copied) R.drawable.ic_check_circle else R.drawable.ic_content_copy, Modifier.size(16.dp))
                Spacer(Modifier.width(6.dp))
                Text(
                    stringResource(if (copied) R.string.copied else R.string.service_copy_ai_prompt),
                    style = Design.caption.copy(fontWeight = FontWeight.Medium),
                )
            }
        }
    }
}

@Composable
internal fun SeedSourceLanguageField(
    profile: LiveServiceProfile,
    enabled: Boolean,
    onEdit: (LiveServiceProfile) -> Unit,
) {
    AnimatedVisibility(
        visible = profile.isVolcAst,
        enter = expandVertically(tween(180)) + fadeIn(tween(160)),
        exit = shrinkVertically(tween(140)) + fadeOut(tween(120)),
    ) {
        var expandedSource by remember { mutableStateOf(false) }
        val currentSourceLabel = when (profile.sourceLanguage) {
            "" -> stringResource(R.string.source_language_auto)
            "zhen" -> stringResource(R.string.source_language_zhen)
            else -> LiveTranslateConfig.LANGUAGES.firstOrNull { it.first == profile.sourceLanguage }?.second ?: profile.sourceLanguage
        }
        Box(Modifier.fillMaxWidth().padding(top = 12.dp)) {
            OutlinedButton(
                onClick = { expandedSource = true },
                enabled = enabled,
                shape = RoundedCornerShape(Design.radiusButton),
                modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp),
            ) {
                Row(
                    Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.Center,
                ) {
                    Text(stringResource(R.string.source_language_label, currentSourceLabel))
                }
            }
            DropdownMenu(expanded = expandedSource, onDismissRequest = { expandedSource = false }) {
                LiveTranslateConfig.SOURCE_LANGUAGES.forEach { (code, fallbackName) ->
                    val label = when (code) {
                        "" -> stringResource(R.string.source_language_auto)
                        "zhen" -> stringResource(R.string.source_language_zhen)
                        else -> fallbackName
                    }
                    DropdownMenuItem(
                        text = { Text(label) },
                        onClick = {
                            expandedSource = false
                            onEdit(profile.copy(sourceLanguage = code))
                        },
                    )
                }
            }
        }
    }
}

@Composable
internal fun LiveServiceAdvancedSettings(
    profile: LiveServiceProfile,
    saved: LiveTranslateConfig,
    testing: Boolean,
    recording: Boolean,
    onEdit: (LiveServiceProfile) -> Unit,
    onResetToDefault: () -> Unit,
) {
    val colors = MaterialTheme.colorScheme
    val isVolcAst = profile.isVolcAst
    val canEdit = !testing && !recording

    var advanced by remember { mutableStateOf(false) }
    val chevronRotation by animateFloatAsState(
        targetValue = if (advanced) 180f else 0f,
        animationSpec = tween(200),
        label = "advancedChevron",
    )
    HorizontalDivider(color = colors.outlineVariant.copy(alpha = 0.7f))
    Row(
        Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(Design.radiusInput))
            .clickable { advanced = !advanced }
            .heightIn(min = 44.dp)
            .padding(vertical = 4.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        Text(
            stringResource(R.string.service_advanced),
            style = Design.caption.copy(fontWeight = FontWeight.Medium),
            color = colors.onSurfaceVariant,
            modifier = Modifier.weight(1f),
        )
        Glyph(
            R.drawable.ic_expand_more,
            Modifier.size(18.dp).graphicsLayer { rotationZ = chevronRotation },
            tint = colors.onSurfaceVariant,
        )
    }

    AnimatedVisibility(
        visible = advanced,
        enter = expandVertically(tween(220)) + fadeIn(tween(180)),
        exit = shrinkVertically(tween(180)) + fadeOut(tween(140)),
    ) {
        Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
            ProfileField(stringResource(R.string.endpoint), profile.endpoint, canEdit) {
                onEdit(profile.copy(endpoint = it))
            }
            Text(
                stringResource(R.string.endpoint_custom_hint),
                style = Design.caption,
                color = colors.onSurfaceVariant,
            )
            ProfileField(
                stringResource(if (isVolcAst) R.string.resource_id else R.string.model_id),
                profile.modelID,
                canEdit,
            ) { onEdit(profile.copy(modelID = it)) }

            if (isVolcAst) {
                ProfileField(stringResource(R.string.app_key_optional), profile.appKey, canEdit) {
                    onEdit(profile.copy(appKey = it))
                }
                Text(stringResource(R.string.app_key_hint), style = Design.caption, color = colors.onSurfaceVariant)
            } else if (!profile.isGeminiLive && !profile.isSoniox) {
                val vad = profile.turnDetection == "server_vad"
                OutlinedButton(
                    onClick = { onEdit(profile.copy(turnDetection = if (vad) "speaker_detection" else "server_vad")) },
                    enabled = canEdit,
                    shape = RoundedCornerShape(Design.radiusButton),
                    modifier = Modifier.fillMaxWidth().heightIn(min = 44.dp),
                ) {
                    Text(stringResource(R.string.detection_mode, stringResource(if (vad) R.string.quiet_detection else R.string.speaker_detection)))
                }
                if (vad) {
                    Column {
                        Text(stringResource(R.string.quiet_threshold, profile.threshold), style = Design.caption, color = colors.onSurfaceVariant)
                        Slider(
                            value = profile.threshold.toFloat(),
                            enabled = canEdit,
                            onValueChange = { onEdit(profile.copy(threshold = it.toDouble())) },
                        )
                    }
                    Column {
                        Text(stringResource(R.string.quiet_duration, profile.silenceMS), style = Design.caption, color = colors.onSurfaceVariant)
                        Slider(
                            value = profile.silenceMS.toFloat(),
                            enabled = canEdit,
                            valueRange = 100f..3000f,
                            steps = 28,
                            onValueChange = { onEdit(profile.copy(silenceMS = kotlin.math.round(it / 100).toInt() * 100)) },
                        )
                    }
                }
            }
            Text(stringResource(R.string.pcm_input), style = Design.caption, color = colors.onSurfaceVariant)
            val context = LocalContext.current
            Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                OutlinedButton(
                    onClick = onResetToDefault,
                    enabled = canEdit,
                    shape = RoundedCornerShape(Design.radiusButton),
                    modifier = Modifier.fillMaxWidth().heightIn(min = 42.dp),
                ) {
                    Text(stringResource(R.string.reset_to_default), style = Design.caption.copy(fontWeight = FontWeight.Medium))
                }
                TextButton(
                    onClick = {
                        context.getSystemService(ClipboardManager::class.java)
                            ?.setPrimaryClip(ClipData.newPlainText(context.getString(R.string.profile_clipboard), saved.toJson()))
                    },
                    modifier = Modifier.heightIn(min = 40.dp),
                ) {
                    Glyph(R.drawable.ic_content_copy, Modifier.size(16.dp))
                    Spacer(Modifier.width(6.dp))
                    Text(stringResource(R.string.copy_probe_profile), style = Design.caption)
                }
            }
        }
    }
}

@Composable
private fun ProfileField(label: String, value: String, enabled: Boolean, update: (String) -> Unit) {
    val keyboard = LocalSoftwareKeyboardController.current
    val colors = MaterialTheme.colorScheme
    OutlinedTextField(
        value = value,
        onValueChange = update,
        enabled = enabled,
        modifier = Modifier.fillMaxWidth(),
        label = { Text(label) },
        singleLine = true,
        shape = RoundedCornerShape(Design.radiusButton),
        colors = OutlinedTextFieldDefaults.colors(
            unfocusedContainerColor = colors.surfaceContainerLowest,
            focusedContainerColor = colors.surfaceContainerLowest,
            unfocusedBorderColor = colors.outlineVariant,
        ),
        keyboardOptions = KeyboardOptions(imeAction = ImeAction.Done),
        keyboardActions = KeyboardActions(onDone = { keyboard?.hide() }),
    )
}

@Composable
internal fun ProfileSwitchButtons(
    config: LiveTranslateConfig,
    configuredProfileIDs: Set<String>,
    onSwitch: (LiveServiceProfile) -> Unit,
) {
    val others = config.catalog.profiles.filter { it.id != config.profile.id && it.id in configuredProfileIDs }
    if (others.isEmpty()) return
    Row(
        Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()),
        horizontalArrangement = Arrangement.spacedBy(8.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        others.forEach { other ->
            Surface(
                onClick = { onSwitch(other) },
                shape = CircleShape,
                color = MaterialTheme.colorScheme.surfaceContainerLowest,
                border = BorderStroke(1.dp, MaterialTheme.colorScheme.outlineVariant),
                modifier = Modifier.heightIn(min = 38.dp),
            ) {
                Box(
                    Modifier.padding(horizontal = 14.dp, vertical = 8.dp),
                    contentAlignment = Alignment.Center,
                ) {
                    Text(
                        stringResource(R.string.profile_switch, other.name),
                        style = Design.caption.copy(fontWeight = FontWeight.SemiBold),
                        color = MaterialTheme.colorScheme.primary,
                    )
                }
            }
        }
    }
}
