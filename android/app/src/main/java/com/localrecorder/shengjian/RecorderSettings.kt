package com.localrecorder.shengjian

import android.widget.Toast
import androidx.activity.compose.BackHandler
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.tween
import androidx.compose.animation.expandVertically
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.shrinkVertically
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.input.VisualTransformation
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.localrecorder.live.InterfaceLanguage
import com.localrecorder.live.LiveServiceProfile
import com.localrecorder.live.LiveTranslateConfig
import com.localrecorder.live.PlaybackTiming
import com.localrecorder.live.SessionState
import com.localrecorder.sessions.SessionAudioTimeline
import com.localrecorder.shengjian.ui.theme.Design
import com.localrecorder.shengjian.ui.theme.LocalStatusColors

@Composable
internal fun SettingsScreen(controller: SessionController, ui: UiState, onBack: () -> Unit) {
    var profile by rememberSaveable(stateSaver = profileSaver) { mutableStateOf(ui.config.profile) }
    // The replacement key stays out of saved instance state. Editing an address drops its draft key.
    var key by remember { mutableStateOf("") }
    var discard by rememberSaveable { mutableStateOf(false) }
    var invalid by remember { mutableStateOf(false) }
    var testedDraft by rememberSaveable { mutableStateOf(false) }
    var confirmClear by rememberSaveable { mutableStateOf(false) }
    var confirmClearAudio by rememberSaveable { mutableStateOf(false) }
    var showOverlayDialog by rememberSaveable { mutableStateOf(false) }
    var showErrorLog by rememberSaveable { mutableStateOf(false) }

    LaunchedEffect(Unit) {
        controller.pauseAudioPlayback()
        controller.refreshAudioStorage()
    }

    fun commitService(explicit: Boolean = false): Boolean {
        val current = controller.ui.value
        if (profile == current.config.profile && key.isBlank()) return true
        // A pending or rejected probe must never silently replace the working service or its key.
        if (!explicit && testedDraft && current.testSucceeded != true) return false
        val draft = current.config.copy(catalog = current.config.catalog.using(profile))
        val saved = controller.saveSettings(draft, key, current.options)
        invalid = !saved
        if (saved) {
            profile = controller.ui.value.config.profile
            key = ""
            testedDraft = false
        }
        return saved
    }
    fun edited() {
        testedDraft = false
        invalid = false
        controller.clearSettingsFeedback()
    }
    fun leave() { if (commitService()) onBack() else discard = true }
    if (showErrorLog) {
        ErrorLogScreen(controller.errorLog, onBack = { showErrorLog = false })
        return
    }
    BackHandler { leave() }
    val owner = LocalLifecycleOwner.current
    val commitOnStop by rememberUpdatedState { commitService() }
    DisposableEffect(owner) {
        val observer = LifecycleEventObserver { _, event -> if (event == Lifecycle.Event.ON_STOP) commitOnStop() }
        owner.lifecycle.addObserver(observer)
        onDispose { owner.lifecycle.removeObserver(observer) }
    }

    val context = LocalContext.current
    val activity = context.findComponentActivity()
    val interfaceLanguage by AppLocale.language.collectAsStateWithLifecycle()
    val recording = ui.session.state != SessionState.IDLE || ui.recordingId != null
    val errorLogCount by controller.errorLog.count.collectAsStateWithLifecycle()
    SettingsLayout(back = ::leave, recording = recording, service = {
        if (recording) {
            Text(stringResource(R.string.dialogue_service_locked), style = Design.caption, color = LocalStatusColors.current.recording)
        }
        ServiceFields(
            profile = profile,
            config = ui.config,
            key = key,
            keySaved = remember(profile.endpoint, profile.protocolID, ui.hasKey, ui.configuredProfileIDs) { controller.hasKey(profile) },
            configuredProfileIDs = ui.configuredProfileIDs,
            testing = ui.testing,
            testSucceeded = ui.testSucceeded,
            statusMessage = when {
                ui.testing -> stringResource(R.string.test_in_progress)
                ui.testSucceeded == false && ui.settingsMessage.isNotEmpty() -> stringResource(R.string.test_failure, ui.settingsMessage)
                else -> ui.settingsMessage
            },
            isError = invalid || ui.testSucceeded == false,
            onEdit = { updated ->
                if (updated.id == profile.id || commitService()) {
                    if (updated.id != profile.id || updated.endpoint != profile.endpoint || updated.protocolID != profile.protocolID) key = ""
                    profile = updated
                    edited()
                }
            },
            onSelect = { selected ->
                if (commitService()) {
                    val latest = controller.ui.value.config.catalog.profiles.first { it.id == selected.id }
                    if (controller.selectProfile(latest)) {
                        profile = controller.ui.value.config.profile
                        key = ""
                    }
                }
            },
            onKey = { key = it; edited() },
            onSave = { commitService(explicit = true) },
            onResetToDefault = {
                if (controller.resetProfileToDefault()) {
                    profile = controller.ui.value.config.profile
                    key = ""
                    testedDraft = false
                    invalid = false
                }
            },
            recording = recording,
            test = {
                testedDraft = true
                val current = controller.ui.value.config
                controller.testConnection(current.copy(catalog = current.catalog.using(profile)), key)
            },
        )
    }) {
        PreferenceGroups(
            config = ui.config,
            options = ui.options,
            enabled = !ui.testing && ui.session.state != SessionState.FINISHING,
            onConfig = { change -> if (commitService()) controller.saveSettings(change(controller.ui.value.config), "", controller.ui.value.options) },
            onOptions = { change -> if (commitService()) controller.saveSettings(controller.ui.value.config, "", change(controller.ui.value.options)) },
            canClear = (ui.sessions.isNotEmpty() || ui.audioStorageBytes > 0L) && ui.playbackAllowed && !ui.finalizingAudio,
            clear = { confirmClear = true },
            audioStorageBytes = ui.audioStorageBytes,
            canClearAudio = (ui.audioStorageBytes > 0L || ui.sessions.any { it.hasAudio }) && ui.playbackAllowed && !ui.finalizingAudio,
            clearAudioOnly = { confirmClearAudio = true },
            recording = recording,
            overlayPermissionGranted = ui.overlayPermissionGranted,
            onToggleFloatingSubtitle = controller::setFloatingSubtitleEnabled,
            onRequestOverlayPermission = { showOverlayDialog = true },
            onToggleFloatingBilingual = controller::setFloatingBilingual,
            errorLogCount = errorLogCount,
            onOpenErrorLog = { showErrorLog = true },
            interfaceLanguage = interfaceLanguage,
            onSelectInterfaceLanguage = { selected ->
                if (selected != interfaceLanguage && activity != null) {
                    if (commitService()) AppLocale.applyLanguage(activity, selected)
                }
            },
            dialogueTargets = if (ui.dialogueMode) ({
                Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    listOf("A" to ui.dialogueLanguageA, "B" to ui.dialogueLanguageB).forEach { (side, code) ->
                        val name = LiveTranslateConfig.LANGUAGES.first { it.first == code }.second
                        val other = if (side == "A") ui.dialogueLanguageB else ui.dialogueLanguageA
                        LanguageChoice(
                            label = stringResource(R.string.side_label, side, name),
                            selected = code,
                            onSelect = { if (side == "A") controller.setDialogueLanguages(it, other) else controller.setDialogueLanguages(other, it) },
                            enabled = ui.session.state != SessionState.FINISHING,
                            other = other,
                            leadingDot = if (side == "A") MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.tertiary,
                        )
                    }
                }
            }) else null,
        )
    }
    if (discard) {
        ConfirmDialog(
            stringResource(R.string.settings_unsaved),
            stringResource(R.string.discard_hint),
            stringResource(R.string.discard_changes),
            onDismiss = { discard = false },
            onConfirm = onBack,
        )
    }
    if (confirmClear) {
        ConfirmDialog(
            stringResource(R.string.delete_all_question),
            stringResource(R.string.delete_all_detail),
            stringResource(R.string.delete_all),
            onDismiss = { confirmClear = false },
            onConfirm = {
                confirmClear = false
                controller.deleteAll { success ->
                    if (!success) Toast.makeText(context, R.string.session_delete_failed, Toast.LENGTH_LONG).show()
                }
            },
        )
    }
    if (confirmClearAudio) {
        ConfirmDialog(
            stringResource(R.string.clear_audio_only_question),
            stringResource(R.string.clear_audio_only_detail, SessionAudioTimeline.formatStorageSize(ui.audioStorageBytes)),
            stringResource(R.string.clear_audio_only_confirm),
            onDismiss = { confirmClearAudio = false },
            onConfirm = {
                confirmClearAudio = false
                controller.clearAllAudio { success ->
                    Toast.makeText(context, if (success) R.string.clear_audio_only_done else R.string.session_delete_failed, Toast.LENGTH_LONG).show()
                }
            },
        )
    }
    if (showOverlayDialog) {
        OverlayPermissionDialog(
            onDismiss = { showOverlayDialog = false },
            onConfirm = {
                showOverlayDialog = false
                controller.markPendingOverlayPermission()
                openOverlayPermissionSettings(context)
            },
        )
    }
}

/** The service editor is a slot so profile/protocol changes can supply their own fields. */
@Composable
internal fun SettingsLayout(
    back: () -> Unit,
    recording: Boolean = false,
    service: @Composable ColumnScope.() -> Unit,
    preferences: @Composable ColumnScope.() -> Unit,
) {
    val colors = MaterialTheme.colorScheme
    Surface(Modifier.fillMaxSize(), color = colors.surface) {
        Column(Modifier.fillMaxSize().safeDrawingPadding().imePadding()) {
            Row(
                Modifier.fillMaxWidth().padding(horizontal = Design.spaceSm, vertical = Design.spaceXs),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Tool(R.drawable.ic_arrow_back, stringResource(R.string.back), click = back)
                Text(stringResource(R.string.settings), style = Design.title, modifier = Modifier.weight(1f))
                if (recording) {
                    val rec = LocalStatusColors.current.recording
                    Surface(color = rec.copy(alpha = 0.12f), shape = CircleShape, modifier = Modifier.padding(end = Design.spaceSm)) {
                        Text(
                            stringResource(R.string.recording),
                            style = Design.caption,
                            color = rec,
                            modifier = Modifier.padding(horizontal = 10.dp, vertical = 4.dp),
                        )
                    }
                }
            }
            HorizontalDivider(color = colors.outlineVariant)
            Column(
                Modifier
                    .weight(1f)
                    .verticalScroll(rememberScrollState())
                    .fillMaxWidth()
                    .padding(horizontal = Design.spaceMd, vertical = Design.spaceMd),
                verticalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                GroupTitle(stringResource(R.string.service_section))
                SettingsCard { service() }
                preferences()
            }
        }
    }
}

@Composable
internal fun ServiceFields(
    profile: LiveServiceProfile,
    config: LiveTranslateConfig,
    key: String,
    keySaved: Boolean,
    testing: Boolean,
    onEdit: (LiveServiceProfile) -> Unit,
    onSelect: (LiveServiceProfile) -> Unit,
    onKey: (String) -> Unit,
    test: () -> Unit,
    recording: Boolean = false,
    testSucceeded: Boolean? = null,
    statusMessage: String = "",
    isError: Boolean = false,
    configuredProfileIDs: Set<String> = emptySet(),
    onSave: () -> Unit = {},
    onResetToDefault: () -> Unit = {},
) {
    var visible by remember(profile.id) { mutableStateOf(false) }
    val keyboard = LocalSoftwareKeyboardController.current
    val colors = MaterialTheme.colorScheme
    val statusColors = LocalStatusColors.current

    LiveServiceCardSelector(
        profile = profile,
        saved = config,
        configuredProfileIDs = configuredProfileIDs,
        currentKeySaved = keySaved,
        enabled = !testing && !recording,
        onSelect = onSelect,
    )
    LiveServiceGuidePanel(profile)
    Column(Modifier.fillMaxWidth()) {
        OutlinedTextField(
            value = key,
            onValueChange = onKey,
            label = { Text(stringResource(R.string.api_key)) },
            placeholder = { Text(if (keySaved) stringResource(R.string.use_saved_key) else stringResource(R.string.enter_service_key)) },
            singleLine = true,
            enabled = !testing && !recording,
            shape = RoundedCornerShape(Design.radiusButton),
            colors = OutlinedTextFieldDefaults.colors(
                unfocusedContainerColor = colors.surfaceContainerLowest,
                focusedContainerColor = colors.surfaceContainerLowest,
                unfocusedBorderColor = colors.outlineVariant,
            ),
            visualTransformation = if (visible) VisualTransformation.None else PasswordVisualTransformation(),
            trailingIcon = {
                TextButton({ visible = !visible }, enabled = !recording) {
                    Text(if (visible) stringResource(R.string.hide) else stringResource(R.string.show))
                }
            },
            keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password, imeAction = ImeAction.Done),
            keyboardActions = KeyboardActions(onDone = { keyboard?.hide() }),
            modifier = Modifier.fillMaxWidth(),
        )
        SeedSourceLanguageField(profile = profile, enabled = !testing && !recording, onEdit = onEdit)
    }

    Row(
        Modifier.fillMaxWidth(),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        Button(
            onClick = {
                keyboard?.hide()
                onSave()
            },
            enabled = !testing && !recording,
            shape = RoundedCornerShape(Design.radiusButton),
            modifier = Modifier.heightIn(min = 44.dp),
        ) {
            Text(stringResource(R.string.save))
        }
        FilledTonalButton(
            onClick = {
                keyboard?.hide()
                test()
            },
            enabled = !testing && !recording,
            shape = RoundedCornerShape(Design.radiusButton),
            modifier = Modifier.heightIn(min = 44.dp),
        ) {
            if (testing) {
                CircularProgressIndicator(Modifier.size(16.dp), strokeWidth = 2.dp)
                Spacer(Modifier.width(Design.spaceSm))
            }
            Text(if (testing) stringResource(R.string.testing) else stringResource(R.string.test_connection))
        }
    }

    val helper = statusMessage.ifBlank { stringResource(R.string.service_auto_save) }
    val helperColor = when {
        isError -> colors.error
        testSucceeded == true -> statusColors.complete
        else -> colors.onSurfaceVariant
    }
    Row(
        Modifier.fillMaxWidth(),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(4.dp),
    ) {
        if (testSucceeded == true) {
            Glyph(R.drawable.ic_check_circle, Modifier.size(15.dp), tint = statusColors.complete)
        } else if (isError) {
            Glyph(R.drawable.ic_warning, Modifier.size(15.dp), tint = colors.error)
        }
        Text(helper, style = Design.caption, color = helperColor)
    }

    LiveServiceAdvancedSettings(
        profile = profile,
        saved = config,
        testing = testing,
        recording = recording,
        onEdit = onEdit,
        onResetToDefault = onResetToDefault,
    )
}

@Composable
internal fun PreferenceGroups(
    config: LiveTranslateConfig,
    options: AppOptions,
    enabled: Boolean,
    onConfig: ((LiveTranslateConfig) -> LiveTranslateConfig) -> Unit,
    onOptions: ((AppOptions) -> AppOptions) -> Unit,
    canClear: Boolean,
    clear: () -> Unit,
    recording: Boolean = false,
    overlayPermissionGranted: Boolean = false,
    onToggleFloatingSubtitle: (Boolean) -> Unit = {},
    onRequestOverlayPermission: () -> Unit = {},
    onToggleFloatingBilingual: (Boolean) -> Unit = {},
    errorLogCount: Int = 0,
    onOpenErrorLog: () -> Unit = {},
    interfaceLanguage: InterfaceLanguage = InterfaceLanguage.SYSTEM,
    onSelectInterfaceLanguage: (InterfaceLanguage) -> Unit = {},
    dialogueTargets: (@Composable () -> Unit)? = null,
    audioStorageBytes: Long = 0L,
    canClearAudio: Boolean = false,
    clearAudioOnly: () -> Unit = {},
) {
    val colors = MaterialTheme.colorScheme
    var showLanguageSheet by rememberSaveable { mutableStateOf(false) }
    var showInterfaceLanguageSheet by rememberSaveable { mutableStateOf(false) }

    // Group 2: Translation & Audio
    GroupTitle(stringResource(R.string.translation_and_audio))
    SettingsCard {
        if (dialogueTargets != null) {
            dialogueTargets()
        } else {
            Row(
                Modifier
                    .fillMaxWidth()
                    .clip(RoundedCornerShape(Design.radiusInput))
                    .clickable(enabled = enabled) { showLanguageSheet = true }
                    .heightIn(min = 48.dp)
                    .padding(vertical = 4.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Text(
                    stringResource(R.string.default_target_language),
                    style = Design.source,
                    color = colors.onSurface,
                    modifier = Modifier.weight(1f),
                )
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                    Text(
                        config.languageName,
                        style = Design.caption.copy(fontWeight = FontWeight.SemiBold),
                        color = colors.primary,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                    Glyph(R.drawable.ic_expand_more, Modifier.size(18.dp), tint = colors.primary)
                }
            }
        }

        HorizontalDivider(color = colors.outlineVariant.copy(alpha = 0.7f))

        // A text-only service (Soniox) keeps the saved preference for the others but cannot play speech.
        val speechSupported = config.profile.supportsSpeechOutput
        SettingSwitch(
            label = stringResource(R.string.play_translation),
            subtitle = stringResource(if (speechSupported) R.string.headphones_brief else R.string.speech_unsupported_soniox),
            value = config.audioOutput && speechSupported,
            enabled = enabled && speechSupported,
        ) { value -> onConfig { it.copy(audioOutput = value) } }

        AnimatedVisibility(
            visible = config.audioOutput && speechSupported,
            enter = expandVertically(tween(220)) + fadeIn(tween(180)),
            exit = shrinkVertically(tween(180)) + fadeOut(tween(140)),
        ) {
            Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
                if (dialogueTargets != null) {
                    Text(stringResource(R.string.dialogue_playback_timing), style = Design.caption, color = colors.onSurfaceVariant)
                } else {
                    Segments(
                        stringResource(R.string.playback_timing),
                        listOf(stringResource(R.string.streaming_playback), stringResource(R.string.final_playback)),
                        config.playbackTiming.ordinal,
                    ) { i -> if (enabled) onConfig { it.copy(playbackTiming = PlaybackTiming.entries[i]) } }
                }
                var volume by remember(config.volume) { mutableFloatStateOf(config.volume) }
                Column {
                    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                        Text(stringResource(R.string.volume), style = Design.caption, color = colors.onSurfaceVariant)
                        Text("${(volume * 100).toInt()}%", style = Design.caption.copy(fontWeight = FontWeight.SemiBold), color = colors.onSurface)
                    }
                    Slider(
                        value = volume,
                        onValueChange = { volume = it },
                        enabled = enabled,
                        onValueChangeFinished = { onConfig { it.copy(volume = volume) } },
                    )
                }
            }
        }

        HorizontalDivider(color = colors.outlineVariant.copy(alpha = 0.7f))

        SettingSwitch(
            label = stringResource(R.string.floating_subtitle),
            subtitle = stringResource(
                if (overlayPermissionGranted) R.string.floating_subtitle_settings_hint
                else R.string.floating_subtitle_permission_needed,
            ),
            value = options.floatingSubtitle && overlayPermissionGranted,
            enabled = enabled,
        ) { value ->
            if (value && !overlayPermissionGranted) onRequestOverlayPermission()
            else onToggleFloatingSubtitle(value)
        }

        AnimatedVisibility(
            visible = options.floatingSubtitle && overlayPermissionGranted,
            enter = expandVertically(tween(220)) + fadeIn(tween(180)),
            exit = shrinkVertically(tween(180)) + fadeOut(tween(140)),
        ) {
            SettingSwitch(
                label = stringResource(R.string.floating_subtitle_bilingual),
                subtitle = stringResource(R.string.floating_subtitle_bilingual_hint),
                value = options.floatingBilingual,
                enabled = enabled,
            ) { value -> onToggleFloatingBilingual(value) }
        }
    }

    // Group 3: Network & Local History
    GroupTitle(stringResource(R.string.network_and_history))
    SettingsCard {
        Row(
            Modifier
                .fillMaxWidth()
                .clip(RoundedCornerShape(Design.radiusInput))
                .clickable(enabled = enabled) { showInterfaceLanguageSheet = true }
                .heightIn(min = 48.dp)
                .padding(vertical = 4.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                Text(stringResource(R.string.interface_language), style = Design.source, color = colors.onSurface)
                Text(stringResource(R.string.interface_language_hint), style = Design.caption, color = colors.onSurfaceVariant)
            }
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                Text(
                    interfaceLanguage.nativeName ?: stringResource(R.string.follow_system),
                    style = Design.caption.copy(fontWeight = FontWeight.SemiBold),
                    color = colors.primary,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
                Glyph(R.drawable.ic_expand_more, Modifier.size(18.dp), tint = colors.primary)
            }
        }

        HorizontalDivider(color = colors.outlineVariant.copy(alpha = 0.7f))

        SettingSwitch(
            label = stringResource(R.string.auto_reconnect),
            subtitle = stringResource(R.string.auto_reconnect_short),
            value = options.autoReconnect,
            enabled = enabled,
        ) { value -> onOptions { it.copy(autoReconnect = value) } }

        HorizontalDivider(color = colors.outlineVariant.copy(alpha = 0.7f))

        SettingSwitch(
            label = stringResource(R.string.bluetooth_microphone),
            subtitle = if (recording) stringResource(R.string.bluetooth_next_start) else stringResource(R.string.bluetooth_short),
            value = options.bluetoothMicrophone,
            enabled = enabled,
        ) { value -> onOptions { it.copy(bluetoothMicrophone = value) } }

        HorizontalDivider(color = colors.outlineVariant.copy(alpha = 0.7f))

        SettingSwitch(
            label = stringResource(R.string.save_history),
            subtitle = stringResource(R.string.history_brief),
            value = options.saveSessions,
            enabled = enabled && !recording,
        ) { value -> onOptions { it.copy(saveSessions = value) } }

        HorizontalDivider(color = colors.outlineVariant.copy(alpha = 0.7f))

        val saveAudioEnabled = enabled && options.saveSessions && !recording
        SettingSwitch(
            label = stringResource(R.string.save_audio),
            subtitle = stringResource(
                when {
                    !options.saveSessions -> R.string.save_audio_requires_history
                    recording -> R.string.save_audio_recording_locked
                    else -> R.string.save_audio_hint
                },
            ),
            value = options.saveSessions && options.saveAudio,
            enabled = saveAudioEnabled,
        ) { value -> onOptions { it.copy(saveAudio = value) } }

        HorizontalDivider(color = colors.outlineVariant.copy(alpha = 0.7f))

        Row(
            Modifier
                .fillMaxWidth()
                .padding(vertical = 4.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                Text(
                    stringResource(R.string.audio_storage_usage, SessionAudioTimeline.formatStorageSize(audioStorageBytes)),
                    style = Design.source,
                    color = colors.onSurface,
                )
                Text(
                    stringResource(R.string.clear_audio_only_hint),
                    style = Design.caption,
                    color = colors.onSurfaceVariant,
                )
            }
            OutlinedButton(
                onClick = clearAudioOnly,
                enabled = canClearAudio && enabled,
                shape = RoundedCornerShape(Design.radiusButton),
                contentPadding = PaddingValues(horizontal = 12.dp, vertical = 8.dp),
                modifier = Modifier.heightIn(min = 40.dp),
            ) {
                Text(
                    stringResource(R.string.clear_audio_only),
                    style = Design.caption.copy(fontWeight = FontWeight.SemiBold),
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }
    }

    // Diagnostics: the local error log.
    SettingsCard {
        Row(
            Modifier
                .fillMaxWidth()
                .clip(RoundedCornerShape(Design.radiusInput))
                .clickable(onClick = onOpenErrorLog)
                .heightIn(min = 48.dp)
                .padding(vertical = 4.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                Text(stringResource(R.string.error_log_title), style = Design.source, color = colors.onSurface)
                Text(stringResource(R.string.error_log_note), style = Design.caption, color = colors.onSurfaceVariant)
            }
            Text(stringResource(R.string.error_log_count, errorLogCount), style = Design.caption, color = colors.onSurfaceVariant)
        }
    }

    // Group 4: Danger zone card (visually separated)
    Surface(
        color = colors.errorContainer,
        shape = RoundedCornerShape(Design.radiusCard),
        border = BorderStroke(1.dp, colors.error.copy(alpha = 0.2f)),
        modifier = Modifier.fillMaxWidth().padding(top = Design.spaceXs),
    ) {
        Row(
            Modifier.fillMaxWidth().padding(horizontal = Design.spaceMd, vertical = 12.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.SpaceBetween,
        ) {
            Text(
                stringResource(R.string.delete_sessions),
                style = MaterialTheme.typography.bodyMedium.copy(fontWeight = FontWeight.Medium),
                color = colors.onErrorContainer,
                modifier = Modifier.weight(1f).padding(end = Design.spaceSm),
            )
            Surface(
                onClick = clear,
                enabled = canClear && enabled,
                shape = RoundedCornerShape(Design.radiusButton),
                color = colors.surfaceContainerLowest,
                modifier = Modifier.heightIn(min = 40.dp),
            ) {
                Box(Modifier.padding(horizontal = 14.dp, vertical = 8.dp), contentAlignment = Alignment.Center) {
                    Text(
                        stringResource(R.string.clear_all_action),
                        style = Design.caption.copy(fontWeight = FontWeight.SemiBold),
                        color = if (canClear && enabled) colors.error else colors.error.copy(alpha = 0.38f),
                    )
                }
            }
        }
    }

    // Footer: About & Privacy
    Column(
        Modifier.fillMaxWidth().padding(vertical = Design.spaceSm, horizontal = Design.spaceSm),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(4.dp),
    ) {
        Text(stringResource(R.string.version_footer), style = Design.caption, color = colors.onSurfaceVariant, textAlign = TextAlign.Center)
        Text(stringResource(R.string.privacy_brief), style = Design.caption, color = colors.onSurfaceVariant.copy(alpha = 0.85f), textAlign = TextAlign.Center)
    }

    if (showLanguageSheet) {
        LanguagePickerSheet(
            title = stringResource(R.string.choose_language),
            subtitle = stringResource(R.string.language_live_hint),
            selected = config.language,
            onSelect = { code -> onConfig { it.copy(language = code) } },
            onDismiss = { showLanguageSheet = false },
        )
    }
    if (showInterfaceLanguageSheet) {
        InterfaceLanguagePickerSheet(
            selected = interfaceLanguage,
            onSelect = onSelectInterfaceLanguage,
            onDismiss = { showInterfaceLanguageSheet = false },
        )
    }
}

@Composable
private fun SettingSwitch(
    label: String,
    subtitle: String? = null,
    value: Boolean,
    enabled: Boolean,
    change: (Boolean) -> Unit,
) {
    Row(
        Modifier
            .fillMaxWidth()
            .heightIn(min = 48.dp)
            .toggleable(value, enabled, Role.Switch, change),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Column(Modifier.weight(1f).padding(end = Design.spaceSm), verticalArrangement = Arrangement.spacedBy(2.dp)) {
            Text(label, style = Design.source, color = MaterialTheme.colorScheme.onSurface)
            if (!subtitle.isNullOrBlank()) {
                Text(subtitle, style = Design.caption, color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
        }
        Switch(value, onCheckedChange = null, enabled = enabled)
    }
}
