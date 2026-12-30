package com.localrecorder.shengjian

import android.content.Context
import android.content.Intent
import android.content.pm.ApplicationInfo
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.media.AudioRecordingConfiguration
import android.media.projection.MediaProjection
import android.media.projection.MediaProjectionManager
import android.net.ConnectivityManager
import android.net.Network
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.provider.Settings
import com.localrecorder.live.AudioSourceMode
import com.localrecorder.live.Cancellable
import com.localrecorder.live.ConversationSession
import com.localrecorder.live.DialogueTurns
import com.localrecorder.diagnostics.LiveErrorEvents
import com.localrecorder.live.EndCause
import com.localrecorder.live.LiveErrorReport
import com.localrecorder.live.LiveMessage
import com.localrecorder.live.LiveServiceCatalog
import com.localrecorder.live.LiveServiceProfile
import com.localrecorder.live.LiveSessionEvent
import com.localrecorder.live.LiveTranslateConfig
import com.localrecorder.live.LiveTranslateException
import com.localrecorder.live.LiveTransport
import com.localrecorder.live.SessionPlatform
import com.localrecorder.live.SessionSnapshot
import com.localrecorder.live.SessionState
import com.localrecorder.live.SpeechOutput
import com.localrecorder.live.SubtitleRow
import com.localrecorder.sessions.SegmentAudio
import com.localrecorder.sessions.SessionExport
import com.localrecorder.sessions.SessionRecord
import com.localrecorder.sessions.SessionRecorder
import com.localrecorder.sessions.SessionSummary
import com.localrecorder.sessions.SessionText
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import java.io.File
import java.time.ZoneId
import java.util.UUID
import java.util.concurrent.Executor
import java.util.concurrent.Executors

data class UiState(
    val session: SessionSnapshot = SessionSnapshot(),
    val config: LiveTranslateConfig = LiveTranslateConfig(),
    val options: AppOptions = AppOptions(),
    val hasKey: Boolean = false,
    val configuredProfileIDs: Set<String> = emptySet(),
    val testing: Boolean = false,
    val testSucceeded: Boolean? = null,
    val settingsMessage: String = "",
    /** Saved sessions plus the one being recorded, most recently updated first. */
    val sessions: List<SessionSummary> = emptyList(),
    /** The session on screen; null for a new, not yet started one. */
    val selectedId: String? = null,
    /** The selected session when it is not the one being recorded; null while it loads. */
    val viewed: SessionRecord? = null,
    val viewError: String = "",
    val recordingId: String? = null,
    /** Earlier segments of the session being recorded, shown above the live rows. */
    val recordingPrefix: List<SubtitleRow> = emptyList(),
    /** Ephemeral second translation for the selected, just-finished dialogue. */
    val recentDialogue: Map<Int, SubtitleRow> = emptyMap(),
    val dialogueMode: Boolean = false,
    val dialogueLanguageA: String = "zh",
    val dialogueLanguageB: String = "en",
    val systemAudioSupported: Boolean = Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q,
    val overlayPermissionGranted: Boolean = false,
    val startingProjection: Boolean = false,
    val audioPlayback: AudioPlaybackState = AudioPlaybackState(),
    val audioStorageBytes: Long = 0L,
    val finalizingAudio: Boolean = false,
    val exportingAudio: Boolean = false,
    val clearingAudio: Boolean = false,
) {
    val playbackAllowed: Boolean get() = recordingId == null && !startingProjection && !clearingAudio
    val viewingRecording: Boolean get() = recordingId != null && selectedId == recordingId
    val selectedTitle: String? get() = selectedId?.let { id -> sessions.firstOrNull { it.id == id }?.title ?: viewed?.title }

    /** Dialogue mode always captures microphone only; exiting dialogue restores the selected source mode. */
    val effectiveAudioMode: AudioSourceMode
        get() = when {
            dialogueMode -> AudioSourceMode.MICROPHONE
            !systemAudioSupported -> AudioSourceMode.MICROPHONE
            else -> options.audioSourceMode
        }
}

/**
 * The Android side of [ConversationSession] (microphone, system playback capture, audio mixing,
 * speech player, foreground service, floating subtitle overlay, network and audio-routing callbacks)
 * plus settings and saved sessions. Everything runs on the main thread; the session logic itself
 * lives in `:core` and is tested there.
 */
class SessionController(private val context: Context) : SessionPlatform {
    private val settings = SettingsStore(context)
    private val secrets = SecretStore(context)
    private val main = Handler(Looper.getMainLooper())
    private val mainExecutor = Executor { main.post(it) }
    private val audioManager = context.getSystemService(AudioManager::class.java)
    private val connectivity = context.getSystemService(ConnectivityManager::class.java)
    private val projectionManager = context.getSystemService(MediaProjectionManager::class.java)
    private val routing = AudioRouting(audioManager)
    /** The local error log; the settings screen reads it, the session reports into it. */
    val errorLog = AppErrorLog(context)

    /** Debug builds accept ws://127.0.0.1 to run against tests/mock_livetranslate_server.py (adb reverse). */
    private val allowLocalhost = context.applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE != 0

    private val _ui = MutableStateFlow(UiState())
    val ui: StateFlow<UiState> = _ui.asStateFlow()

    private fun localizedContext(): Context = AppLocale.localizedContext(context)

    private var config = settings.load()
    private var options = settings.loadOptions()
    private val languageWorker = Executors.newSingleThreadExecutor { Thread(it, "dialogue-language") }
    private val engine = ConversationSession(
        this,
        identifyLanguage = { text, a, b, done ->
            languageWorker.execute {
                val result = try {
                    dialogueLanguage(context, text, a, b)
                } catch (_: RuntimeException) {
                    emptyMap<String, Double>()
                }
                main.post { done(result) }
            }
        },
        onChange = ::render,
    )
    private val zone: ZoneId get() = ZoneId.systemDefault()
    private val audioExportDir = File(context.cacheDir, "audio_export")
    @Volatile private var activeRecordingSessionId: String? = null
    private val library = SessionLibrary(
        File(context.filesDir, "sessions"),
        main,
        audioExportDir = audioExportDir,
        activeRecordingId = { activeRecordingSessionId },
    ) { message -> engine.notice(message) }
    private val recorder = SessionRecorder({ System.currentTimeMillis() }, ::schedule, ZoneId.systemDefault(), object : SessionRecorder.Sink {
        override fun save(record: SessionRecord) = library.save(record, options.saveSessions)
        override fun ended(id: String, record: SessionRecord?) = recordingEnded(id, record)
    })
    private var recordingSummary: SessionSummary? = null
    private var rawRecorder: RawAudioRecorder? = null
    private var pendingAudioFinishId: String? = null
    private val audioPlayer = SessionAudioPlayer(
        context = context.applicationContext,
        audioManager = audioManager,
        main = main,
        onStateChanged = { playback -> _ui.update { it.copy(audioPlayback = playback) } },
        onError = { engine.notice(LiveMessage.Raw(localizedContext().getString(R.string.audio_playback_failed))) },
    )
    private var microphone: MicrophoneSource? = null
    private var playbackSource: PlaybackAudioSource? = null
    private var mixedSource: MixedAudioSource? = null
    private var activeProjection: MediaProjection? = null
    private var releasingProjection = false
    private var recordingCallbackRegistered = false
    private var activeCaptureMode = AudioSourceMode.MICROPHONE
    @Volatile private var player: SpeechPlayer? = null
    private var tester: LiveTransport? = null
    private var monitoringNetwork = false

    private data class PendingProjection(val resultCode: Int, val data: Intent, val mode: AudioSourceMode)
    private var pendingProjection: PendingProjection? = null
    private var stagedProjection: PendingProjection? = null
    private val pendingProjectionTimeout = Runnable {
        if (pendingProjection != null) onForegroundServiceFailed()
    }

    private var appInForeground = false
    private var pendingEnableOverlayAfterPermission = false

    private val overlay = FloatingSubtitleOverlay(
        appContext = context.applicationContext,
        onToggleBilingual = { setFloatingBilingual(!options.floatingBilingual) },
        onOpenApp = {
            val open = Intent(context, MainActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
            context.startActivity(open)
        },
        onStopSession = { stop() },
        onCloseOverlay = { setFloatingSubtitleEnabled(false) },
        onPositionChanged = { x, y -> saveOverlayPosition(x, y) },
    )

    // Ongoing notification: the latest translation of this session, at most one update per second.
    private var firstRowKey: String? = null
    private var notified = ""
    private var notifiedAt = 0L
    private var notificationPending = false
    private val notificationUpdate = Runnable {
        notificationPending = false
        pushNotification()
    }

    init {
        val (a, b) = settings.loadDialogueLanguages()
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q && options.audioSourceMode.usesSystemAudio) {
            options = options.copy(audioSourceMode = AudioSourceMode.MICROPHONE)
            settings.saveOptions(options)
        }
        val canOverlay = Settings.canDrawOverlays(context)
        if (!options.floatingSubtitleUserSet) {
            val expected = options.audioSourceMode.usesSystemAudio && canOverlay
            if (options.floatingSubtitle != expected) {
                options = options.copy(floatingSubtitle = expected)
                settings.saveOptions(options)
            }
        }
        _ui.update {
            it.copy(
                config = config,
                options = options,
                hasKey = secrets.has(config.keyAccount),
                configuredProfileIDs = configuredProfileIDs(config),
                dialogueLanguageA = a,
                dialogueLanguageB = b,
                systemAudioSupported = Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q,
                overlayPermissionGranted = canOverlay,
            )
        }
        configureMode()
        library.onChange = ::publishSessions
        library.onAudioStorageChanged = { bytes -> _ui.update { it.copy(audioStorageBytes = bytes) } }
        library.background { SessionAudioMerger.pruneStaleExports(audioExportDir) }
    }

    /**
     * Starts microphone recording into the selected session (or a new session). The caller has
     * already obtained RECORD_AUDIO.
     */
    fun start() {
        if (!_ui.value.playbackAllowed || engine.snapshot.state != SessionState.IDLE || pendingProjection != null || pendingAudioFinishId != null) return
        audioPlayer.pause()
        activeCaptureMode = AudioSourceMode.MICROPHONE
        stagedProjection = null
        startEngineSession()
    }

    /**
     * Starts a system audio or mixed session using the MediaProjection consent result.
     * On Android 14+ (targetSdk 35), RecordingService MUST enter the foreground with
     * FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION before MediaProjectionManager.getMediaProjection()
     * is invoked, so we wait for RecordingService.onStartCommand() to confirm foreground entry.
     */
    fun startWithProjection(resultCode: Int, data: Intent) {
        if (!_ui.value.playbackAllowed || engine.snapshot.state != SessionState.IDLE || pendingProjection != null || pendingAudioFinishId != null) return
        audioPlayer.pause()
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
            engine.notice(LiveMessage.SystemAudioUnsupported)
            return
        }
        val state = _ui.value
        val mode = state.effectiveAudioMode
        if (!mode.usesSystemAudio) {
            start()
            return
        }
        if (state.selectedId != null && state.viewed?.id != state.selectedId) return
        pendingProjection = PendingProjection(resultCode, data, mode)
        _ui.update { it.copy(startingProjection = true) }
        main.removeCallbacks(pendingProjectionTimeout)
        main.postDelayed(pendingProjectionTimeout, PROJECTION_FGS_TIMEOUT_MS)
        try {
            RecordingService.start(context, mode)
        } catch (_: Exception) {
            onForegroundServiceFailed()
        }
    }

    internal fun onForegroundServiceStarted(mode: AudioSourceMode) {
        val pending = pendingProjection ?: return
        main.removeCallbacks(pendingProjectionTimeout)
        pendingProjection = null
        _ui.update { it.copy(startingProjection = false) }
        activeCaptureMode = pending.mode
        stagedProjection = pending
        startEngineSession()
        if (engine.snapshot.state == SessionState.IDLE) {
            stagedProjection = null
            releaseProjection()
            RecordingService.stop(context)
        }
    }

    internal fun onForegroundServiceFailed() {
        main.removeCallbacks(pendingProjectionTimeout)
        val hadPending = pendingProjection != null
        pendingProjection = null
        stagedProjection = null
        _ui.update { it.copy(startingProjection = false) }
        if (hadPending) {
            RecordingService.stop(context)
            engine.notice(LiveMessage.ForegroundServiceFailed)
            recordAudioError(LiveMessage.ForegroundServiceFailed)
        }
    }

    internal fun onRecordingServiceDestroyed() {
        overlay.hide()
        if (pendingProjection != null) {
            main.removeCallbacks(pendingProjectionTimeout)
            pendingProjection = null
            stagedProjection = null
            _ui.update { it.copy(startingProjection = false) }
        }
    }

    private fun startEngineSession() {
        val state = _ui.value
        val base = state.selectedId?.let { id -> state.viewed?.takeIf { it.id == id } ?: return }
        audioPlayer.clear()
        // The live list shows only this recording; earlier rows come from the saved session.
        engine.clear()
        val record = recorder.begin(base, UUID.randomUUID().toString(), config.language)
        activeRecordingSessionId = record.id
        val prefix = base?.takeIf { it.rows.isNotEmpty() }?.let {
            val startedAt = record.segments.last().startedAtMs
            val stamp = SessionText.stamp(startedAt, "yyyy-MM-dd HH:mm", zone)
            it.subtitleRows(zone, state.recentDialogue) + SubtitleRow(
                "seg:live", "", true, "", true,
                SessionExport.continuedMarker(startedAt, zone),
                markerMessage = LiveMessage.ContinuedMarker(stamp),
            )
        }.orEmpty()
        _ui.update { it.copy(selectedId = record.id, viewed = null, viewError = "", recordingId = record.id, recordingPrefix = prefix) }
        publishSessions()
        engine.start(config, secrets.get(config.keyAccount).orEmpty(), options.autoReconnect)
        if (engine.snapshot.state == SessionState.IDLE && pendingAudioFinishId == null) {
            activeRecordingSessionId = null
            recorder.finish()
        }
    }

    fun stop() {
        if (pendingProjection != null) {
            main.removeCallbacks(pendingProjectionTimeout)
            pendingProjection = null
            stagedProjection = null
            _ui.update { it.copy(startingProjection = false) }
            RecordingService.stop(context)
            return
        }
        engine.stop()
    }

    /** Writes pending rows now (the app goes to the background). */
    fun flush() = recorder.flush()

    fun setAppForeground(foreground: Boolean) {
        appInForeground = foreground
        syncOverlay()
    }

    fun setAudioSourceMode(mode: AudioSourceMode) {
        if (engine.snapshot.state != SessionState.IDLE || _ui.value.startingProjection) return
        if (mode.usesSystemAudio && Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
            engine.notice(LiveMessage.SystemAudioUnsupported)
            return
        }
        val canOverlay = Settings.canDrawOverlays(context)
        val nextFloating = if (options.floatingSubtitleUserSet) options.floatingSubtitle else (mode.usesSystemAudio && canOverlay)
        val next = options.copy(
            audioSourceMode = mode,
            floatingSubtitle = nextFloating,
        )
        options = next
        settings.saveOptions(next)
        _ui.update { it.copy(options = next, overlayPermissionGranted = canOverlay) }
        syncOverlay()
    }

    fun setFloatingSubtitleEnabled(enabled: Boolean) {
        val next = options.copy(floatingSubtitle = enabled, floatingSubtitleUserSet = true)
        options = next
        settings.saveOptions(next)
        _ui.update { it.copy(options = next, overlayPermissionGranted = Settings.canDrawOverlays(context)) }
        syncOverlay()
    }

    fun setFloatingBilingual(bilingual: Boolean) {
        val next = options.copy(floatingBilingual = bilingual)
        options = next
        settings.saveOptions(next)
        _ui.update { it.copy(options = next) }
        syncOverlay()
    }

    fun markPendingOverlayPermission() {
        pendingEnableOverlayAfterPermission = true
    }

    fun refreshOverlayPermission() {
        val granted = Settings.canDrawOverlays(context)
        if (granted && pendingEnableOverlayAfterPermission) {
            pendingEnableOverlayAfterPermission = false
            setFloatingSubtitleEnabled(true)
            return
        }
        if (!granted) pendingEnableOverlayAfterPermission = false
        if (!options.floatingSubtitleUserSet) {
            val expected = options.audioSourceMode.usesSystemAudio && granted
            if (options.floatingSubtitle != expected) {
                val next = options.copy(floatingSubtitle = expected)
                options = next
                settings.saveOptions(next)
            }
        }
        _ui.update { it.copy(options = options, overlayPermissionGranted = granted) }
        syncOverlay()
    }

    fun notifySystemAudioDenied() {
        engine.notice(LiveMessage.SystemAudioPermissionDenied)
        recordAudioError(LiveMessage.SystemAudioPermissionDenied)
    }

    private fun recordAudioError(message: LiveMessage) {
        errorLog.record(LiveErrorEvents.audio(localizedContext().formatLiveMessage(message), _ui.value.effectiveAudioMode.id))
    }

    /** Service metadata, transport facts and the message shown; the key in use is passed only to be redacted. */
    private fun recordLiveError(report: LiveErrorReport, draftKey: String = "") {
        val localized = localizedContext()
        val stored = try {
            secrets.get(report.config.keyAccount).orEmpty()
        } catch (_: Exception) {
            ""
        }
        val keys = listOf(draftKey.trim().ifEmpty { stored }, stored).filter { it.isNotEmpty() }.distinct()
        errorLog.record(
            LiveErrorEvents.event(
                report,
                userMessage = report.message?.let(localized::formatLiveMessage).orEmpty(),
                causeText = report.cause?.let(localized::formatLiveMessage).orEmpty(),
                secrets = keys,
                audioSource = _ui.value.effectiveAudioMode.id,
                dialogue = _ui.value.dialogueMode,
            ),
        )
    }

    private fun saveOverlayPosition(x: Int, y: Int) {
        val next = options.copy(floatingOffsetX = x, floatingOffsetY = y)
        options = next
        settings.saveOptions(next)
        _ui.update { it.copy(options = next) }
    }

    private fun syncOverlay() {
        val snapshot = engine.snapshot
        val active = snapshot.state != SessionState.IDLE
        val showForMode = if (options.floatingSubtitleUserSet) options.floatingSubtitle else (activeCaptureMode.usesSystemAudio && options.floatingSubtitle)
        if (active && !appInForeground && showForMode && Settings.canDrawOverlays(context)) {
            overlay.showOrUpdate(
                snapshot = snapshot,
                bilingual = options.floatingBilingual,
                savedX = options.floatingOffsetX,
                savedY = options.floatingOffsetY,
            )
        } else {
            overlay.hide()
        }
    }

    /** Shows a session; null shows a new, empty one. Recording continues in its own session. */
    fun select(id: String?) {
        if (id != _ui.value.selectedId || id == _ui.value.recordingId) {
            audioPlayer.clear()
        }
        _ui.update { it.copy(
            selectedId = id, viewed = null, viewError = "",
            recentDialogue = if (id == it.selectedId) it.recentDialogue else emptyMap(),
        ) }
        if (id == null || id == _ui.value.recordingId) return
        library.load(id) { record ->
            if (_ui.value.selectedId != id) return@load
            _ui.update { it.copy(viewed = record, viewError = if (record == null) localizedContext().getString(R.string.session_read_detail_error) else "") }
            if (record != null && _ui.value.recordingId != id) {
                audioPlayer.load(record.id, record) { rel -> library.resolveAudioFile(record.id, rel) }
            }
        }
    }

    /** A blank title restores the automatic one. */
    fun rename(id: String, title: String) {
        if (id == _ui.value.recordingId) {
            recorder.rename(title)
            publishSessions()
            return
        }
        library.rename(id, title, zone, options.saveSessions) { renamed ->
            if (renamed != null && _ui.value.selectedId == id) _ui.update { it.copy(viewed = renamed) }
        }
    }

    /** The session being recorded cannot be deleted. */
    fun delete(id: String) {
        if (id == _ui.value.recordingId || id == pendingAudioFinishId || !SessionRecord.isValidId(id)) return
        if (_ui.value.audioPlayback.sessionId == id) audioPlayer.clear()
        library.delete(id) { success ->
            if (!success) engine.notice(LiveMessage.Raw(localizedContext().getString(R.string.session_delete_failed)))
        }
        if (_ui.value.selectedId == id) select(null)
    }

    fun deleteAll(done: (Boolean) -> Unit = {}) {
        if (!_ui.value.playbackAllowed || pendingAudioFinishId != null) return
        _ui.update { it.copy(clearingAudio = true) }
        audioPlayer.clear()
        library.deleteAll { success ->
            _ui.update { it.copy(clearingAudio = false) }
            done(success)
        }
        select(null)
    }

    /** Deletes all local raw audio files while preserving text transcripts; empty audio-only sessions are removed. */
    fun clearAllAudio(done: (Boolean) -> Unit = {}) {
        if (!_ui.value.playbackAllowed || pendingAudioFinishId != null) return
        _ui.update { it.copy(clearingAudio = true) }
        audioPlayer.clear()
        library.clearAllAudio(zone) { removedIds, remainingBytes, success ->
            _ui.update { it.copy(audioStorageBytes = remainingBytes, clearingAudio = false) }
            val currentSelected = _ui.value.selectedId
            if (currentSelected != null && currentSelected in removedIds) {
                select(null)
            } else if (currentSelected != null && currentSelected != _ui.value.recordingId) {
                select(currentSelected)
            }
            done(success)
        }
    }

    fun refreshAudioStorage() {
        library.queryAudioStorageBytes { bytes -> _ui.update { it.copy(audioStorageBytes = bytes) } }
    }

    fun toggleAudioPlayback() {
        if (!_ui.value.playbackAllowed) return
        if (!_ui.value.audioPlayback.isPlaying) engine.stopPlayback()
        audioPlayer.togglePlayPause()
    }
    fun pauseAudioPlayback() = audioPlayer.pause()
    fun releaseAudioPlayback() = audioPlayer.release()
    fun seekAudioTo(globalPositionMs: Long, autoPlay: Boolean = false) {
        if (_ui.value.playbackAllowed) audioPlayer.seekTo(globalPositionMs, autoPlay)
    }
    fun cycleAudioSpeed() = audioPlayer.cycleSpeed()

    fun canSeekSubtitleRow(uiRowKey: String): Boolean {
        val state = _ui.value
        if (!state.playbackAllowed) return false
        val viewed = state.viewed ?: return false
        return audioPlayer.timelineRowPositionMs(viewed, uiRowKey) != null
    }

    fun seekAudioToSubtitleRow(uiRowKey: String): Boolean {
        val state = _ui.value
        if (!state.playbackAllowed) return false
        val viewed = state.viewed ?: return false
        val targetMs = audioPlayer.timelineRowPositionMs(viewed, uiRowKey) ?: return false
        engine.stopPlayback()
        audioPlayer.seekTo(targetMs, autoPlay = true)
        return true
    }

    private fun resolveAudioFiles(record: SessionRecord): List<File> =
        record.segments.mapIndexedNotNull { index, seg ->
            if (!seg.hasAudio || seg.audioFile != SessionRecord.segmentAudioRelativePath(record.id, index)) null
            else library.resolveAudioFile(record.id, seg.audioFile)?.takeIf { it.isFile && it.length() > 0L }
        }

    fun hasExportableAudio(record: SessionRecord): Boolean =
        record.id != _ui.value.recordingId && resolveAudioFiles(record).isNotEmpty()

    /** Exports single-segment or losslessly merged multi-segment `.m4a` to a user-picked document URI. */
    fun exportAudioToUri(record: SessionRecord, uri: android.net.Uri, done: (Boolean) -> Unit) {
        if (_ui.value.exportingAudio) return
        _ui.update { it.copy(exportingAudio = true) }
        library.background {
            val files = resolveAudioFiles(record)
            val ok = try {
                if (files.isEmpty()) false
                else context.contentResolver.openOutputStream(uri)?.use { out ->
                    SessionAudioMerger.exportToStream(files, audioExportDir, out)
                } == true
            } catch (_: Exception) {
                false
            }
            main.post {
                _ui.update { it.copy(exportingAudio = false) }
                done(ok)
            }
        }
    }

    /** Prepares a named `.m4a` file under `cacheDir/audio_export/` for FileProvider sharing. */
    fun prepareAudioShare(record: SessionRecord, done: (File?) -> Unit) {
        if (_ui.value.exportingAudio) return
        _ui.update { it.copy(exportingAudio = true) }
        val fileName = SessionExport.audioFileName(record, zone)
        library.background {
            val files = resolveAudioFiles(record)
            val prepared = try {
                if (files.isEmpty()) null
                else SessionAudioMerger.prepareShareFile(files, audioExportDir, record.id, fileName)
            } catch (_: Exception) {
                null
            }
            main.post {
                _ui.update { it.copy(exportingAudio = false) }
                done(prepared)
            }
        }
    }

    /** The full session for export; [done] gets null when it cannot be read. */
    fun exportRecord(id: String, done: (SessionRecord?) -> Unit) {
        if (id == _ui.value.recordingId) done(recorder.record) else library.load(id, done)
    }

    /** Writes an export to a document the user picked; [done] runs on the main thread. */
    fun writeDocument(uri: android.net.Uri, text: String, done: (Boolean) -> Unit) {
        library.background {
            val ok = try {
                context.contentResolver.openOutputStream(uri)?.use { it.write(text.toByteArray(Charsets.UTF_8)) } != null
            } catch (_: Exception) {
                false
            }
            main.post { done(ok) }
        }
    }

    fun subtitleStartMs(key: String): Long? {
        val state = _ui.value
        return if (state.viewingRecording) recorder.firstSeenAtMs(key) ?: recorder.base?.subtitleStartMs(key)
        else state.viewed?.subtitleStartMs(key)
    }

    fun stopPlayback() = engine.stopPlayback()
    fun dismissMessages() = engine.dismissMessages()

    fun setDialogueMode(enabled: Boolean) {
        if (_ui.value.dialogueMode == enabled || engine.snapshot.state == SessionState.FINISHING || _ui.value.startingProjection) return
        // Dialogue mode always uses microphone only; never switch mid-session from system/mixed capture.
        if (enabled && engine.snapshot.state != SessionState.IDLE && activeCaptureMode.usesSystemAudio) return
        if (enabled) audioPlayer.pause()
        _ui.update { it.copy(dialogueMode = enabled) }
        configureMode()
    }

    fun setDialogueLanguages(a: String, b: String) {
        if (engine.snapshot.state == SessionState.FINISHING || a == b ||
            listOf(a, b).any { code -> LiveTranslateConfig.LANGUAGES.none { it.first == code } }) return
        settings.saveDialogueLanguages(a, b)
        _ui.update { it.copy(dialogueLanguageA = a, dialogueLanguageB = b, recentDialogue = emptyMap()) }
        configureMode()
    }

    fun setTargetLanguage(language: String) {
        if (config.language != language) saveSettings(config.copy(language = language), "", options)
    }

    private fun configureMode() {
        val state = _ui.value
        engine.configure(state.dialogueMode, state.dialogueLanguageA, state.dialogueLanguageB, config.language)
    }

    /** Saves settings; a blank key keeps the key already saved for this endpoint. */
    fun saveSettings(draft: LiveTranslateConfig, key: String, draftOptions: AppOptions): Boolean {
        val localized = localizedContext()
        val active = engine.snapshot.state != SessionState.IDLE
        if (_ui.value.recordingId != null &&
            (draftOptions.saveSessions != options.saveSessions || draftOptions.saveAudio != options.saveAudio)
        ) return false
        if (active && (key.isNotBlank() || draft.profile.id != config.profile.id || draft.endpoint != config.endpoint || draft.profile.protocolID != config.profile.protocolID)) {
            _ui.update { it.copy(settingsMessage = localized.getString(R.string.dialogue_service_locked)) }
            return false
        }
        return try {
            val saved = draft.normalized(allowLocalhost)
            if (key.isNotBlank()) secrets.put(saved.keyAccount, key.trim())
            settings.save(saved, allowLocalhost)
            settings.saveOptions(draftOptions)
            val targetChanged = config.language != saved.language
            config = saved
            options = draftOptions
            _ui.update {
                it.copy(
                    config = saved,
                    options = draftOptions,
                    hasKey = secrets.has(saved.keyAccount),
                    configuredProfileIDs = configuredProfileIDs(saved),
                    settingsMessage = localized.getString(R.string.saved),
                    testSucceeded = null,
                    overlayPermissionGranted = Settings.canDrawOverlays(context),
                )
            }
            if (active) {
                engine.updatePreferences(saved, draftOptions.autoReconnect)
                if (!saved.speechOutputActive) setEchoCancellation(false)
            }
            if (targetChanged) configureMode()
            syncOverlay()
            true
        } catch (e: LiveTranslateException) {
            _ui.update { it.copy(settingsMessage = localized.formatLiveMessage(e.liveMessage)) }
            false
        } catch (e: Exception) {
            _ui.update { it.copy(settingsMessage = localized.getString(R.string.err_save_failed_detail, e.javaClass.simpleName)) }
            false
        }
    }

    fun selectProfile(profile: LiveServiceProfile): Boolean {
        return saveSettings(config.copy(catalog = config.catalog.using(profile)), "", options)
    }

    /** Restores only the active built-in service slot's endpoint, model/resource ID, and advanced parameters. */
    fun resetProfileToDefault(): Boolean {
        val localized = localizedContext()
        if (engine.snapshot.state != SessionState.IDLE) {
            _ui.update { it.copy(settingsMessage = localized.getString(R.string.dialogue_service_locked)) }
            return false
        }
        return try {
            val saved = config.copy(catalog = config.catalog.resetToDefault(config.profile.id)).normalized(allowLocalhost)
            settings.save(saved, allowLocalhost)
            config = saved
            _ui.update {
                it.copy(
                    config = saved,
                    hasKey = secrets.has(saved.keyAccount),
                    configuredProfileIDs = configuredProfileIDs(saved),
                    settingsMessage = localized.getString(R.string.service_reset_done),
                    testSucceeded = null,
                )
            }
            true
        } catch (e: LiveTranslateException) {
            _ui.update { it.copy(settingsMessage = localized.formatLiveMessage(e.liveMessage)) }
            false
        } catch (e: Exception) {
            _ui.update { it.copy(settingsMessage = localized.getString(R.string.err_save_failed_detail, e.javaClass.simpleName)) }
            false
        }
    }

    fun switchRecordingProfile(profile: LiveServiceProfile) {
        if (engine.snapshot.state != SessionState.RECORDING || profile.id == config.profile.id) return
        try {
            val next = config.copy(catalog = config.catalog.using(profile)).normalized(allowLocalhost)
            val key = secrets.get(next.keyAccount)
            if (key.isNullOrBlank()) { engine.notice(LiveMessage.ProfileKeyMissing(profile.name)); return }
            config = settings.save(next, allowLocalhost)
            engine.switchProfile(config, key)
            _ui.update { it.copy(config = config, hasKey = true, configuredProfileIDs = configuredProfileIDs(config)) }
        } catch (e: LiveTranslateException) { engine.notice(e.liveMessage) }
    }

    private fun configuredProfileIDs(target: LiveTranslateConfig = config): Set<String> =
        target.catalog.profiles.filter { hasKey(it) }.map { it.id }.toSet()

    /** Refreshes localized foreground notifications, overlay and clears stale transient messages after a locale/theme change. */
    fun onInterfaceLanguageChanged() {
        _ui.update { it.copy(settingsMessage = "", testSucceeded = null) }
        RecordingService.refreshChannel(context)
        if (engine.snapshot.state != SessionState.IDLE) {
            notified = ""
            pushNotification()
        }
        syncOverlay()
    }

    /** Keys are stored under the normalized address. */
    fun hasKey(profile: LiveServiceProfile): Boolean {
        val draft = LiveTranslateConfig(catalog = LiveServiceCatalog(profile))
        val account = try {
            draft.normalized(allowLocalhost).keyAccount
        } catch (_: LiveTranslateException) {
            draft.keyAccount
        }
        return secrets.has(account)
    }

    /** Keys are stored under the normalized address. */
    fun hasKey(endpoint: String): Boolean = hasKey(LiveServiceProfile(endpoint = endpoint))

    fun clearSettingsFeedback() {
        _ui.update { it.copy(settingsMessage = "", testSucceeded = null) }
    }

    /** Establishes a session without capturing or sending audio. */
    fun testConnection(draft: LiveTranslateConfig, key: String) {
        if (_ui.value.testing || engine.snapshot.state != SessionState.IDLE) return
        val localized = localizedContext()
        val draftConfig = try {
            draft.normalized(allowLocalhost).withProviderCapabilities()
        } catch (e: LiveTranslateException) {
            _ui.update { it.copy(testSucceeded = false, settingsMessage = localized.formatLiveMessage(e.liveMessage)) }
            recordLiveError(LiveErrorReport(LiveErrorReport.TEST_CONNECTION, draft, e.liveMessage, cause = LiveMessage.Raw("draft rejected")), key)
            return
        }
        val secret = key.trim().ifEmpty { secrets.get(draftConfig.keyAccount).orEmpty() }
        lateinit var probe: LiveTransport
        probe = transport(draftConfig, object : LiveTransport.Listener {
            override fun onReady() = probe.finish()
            override fun onEvent(event: LiveSessionEvent) = Unit
            override fun onEnd(error: String?, recoverable: Boolean, cause: EndCause) {
                if (tester !== probe) return
                tester = null
                val msg = localizedContext()
                val formatted = cause.errorMessage?.let { msg.formatLiveMessage(it) } ?: error ?: msg.getString(R.string.test_succeeded)
                _ui.update { it.copy(testing = false, testSucceeded = error == null, settingsMessage = formatted) }
                if (error != null) {
                    val shown = cause.errorMessage ?: LiveMessage.Raw(error)
                    recordLiveError(LiveErrorReport(LiveErrorReport.TEST_CONNECTION, draftConfig, shown, cause.wire, cause.detailMessage), key)
                }
            }
        })
        try {
            probe.connect(draftConfig, secret)
        } catch (e: LiveTranslateException) {
            _ui.update { it.copy(testSucceeded = false, settingsMessage = localized.formatLiveMessage(e.liveMessage)) }
            recordLiveError(LiveErrorReport(LiveErrorReport.TEST_CONNECTION, draftConfig, e.liveMessage), key)
            return
        }
        tester = probe
        _ui.update { it.copy(testing = true, testSucceeded = null, settingsMessage = localized.getString(R.string.test_in_progress)) }
    }

    private fun recordingEnded(id: String, record: SessionRecord?) {
        activeRecordingSessionId = null
        // A session with no finalized text never reached the library. Keep any recoverable
        // .aac.part left after a failed remux for the next launch.
        recordingSummary = null
        val selected = _ui.value.selectedId == id
        val dialogue = if (selected && record != null) _ui.value.recentDialogue + recorder.finalizedDialogueRows() else emptyMap()
        _ui.update {
            it.copy(
                recordingId = null,
                recordingPrefix = emptyList(),
                recentDialogue = dialogue,
                selectedId = if (selected && record == null) null else it.selectedId,
                viewed = if (selected) record else it.viewed,
            )
        }
        if (selected && record != null && record.hasAudio) {
            audioPlayer.load(record.id, record) { rel -> library.resolveAudioFile(record.id, rel) }
        }
        publishSessions()
        refreshAudioStorage()
    }

    private fun onRawAudioFinalized(sessionId: String, segmentIndex: Int, result: SegmentAudio?) {
        if (result != null && result.isValid && recorder.record?.id == sessionId) {
            recorder.attachSegmentAudio(segmentIndex, result)
        }
        if (pendingAudioFinishId == sessionId) {
            pendingAudioFinishId = null
            _ui.update { it.copy(finalizingAudio = false) }
            if (engine.snapshot.state == SessionState.IDLE && recorder.record?.id == sessionId) {
                recorder.finish()
            }
        }
        refreshAudioStorage()
    }

    private fun onRawAudioDegraded(
        sessionId: String,
        segmentIndex: Int,
        reason: RawAudioRecorder.DegradeReason,
        partial: SegmentAudio?,
    ) {
        if (rawRecorder?.sessionId == sessionId && rawRecorder?.segmentIndex == segmentIndex) {
            rawRecorder = null
        }
        if (partial != null && partial.isValid && recorder.record?.id == sessionId) {
            recorder.attachSegmentAudio(segmentIndex, partial)
        }
        notifyRawAudioDegraded(reason)
        refreshAudioStorage()
    }

    private fun notifyRawAudioDegraded(reason: RawAudioRecorder.DegradeReason) {
        val resId = when (reason) {
            RawAudioRecorder.DegradeReason.LOW_STORAGE -> R.string.notice_raw_audio_low_storage
            RawAudioRecorder.DegradeReason.ENCODER_OR_IO_ERROR -> R.string.notice_raw_audio_failed
        }
        val text = localizedContext().getString(resId)
        engine.notice(LiveMessage.Raw(text))
        errorLog.record(LiveErrorEvents.audio(text, _ui.value.effectiveAudioMode.id))
    }

    private fun publishSessions() {
        val saved = library.summaries()
        val current = recorder.record?.summary
        recordingSummary = current
        val sessions = if (current == null) saved else listOf(current) + saved.filter { it.id != current.id }
        _ui.update { it.copy(sessions = sessions) }
    }

    private fun render(snapshot: SessionSnapshot) {
        val holdFinish = snapshot.state == SessionState.IDLE &&
            pendingAudioFinishId != null &&
            pendingAudioFinishId == recorder.record?.id
        recorder.observe(snapshot, finishOnIdle = !holdFinish)
        _ui.update { it.copy(session = snapshot) }
        if (recorder.record?.summary != recordingSummary) publishSessions()
        syncOverlay()
        if (snapshot.state == SessionState.IDLE || notificationPending) return
        val wait = notifiedAt + 1_000 - SystemClock.elapsedRealtime()
        if (wait <= 0) {
            pushNotification()
        } else {
            notificationPending = true
            main.postDelayed(notificationUpdate, wait)
        }
    }

    private fun pushNotification() {
        val snapshot = engine.snapshot
        if (snapshot.state == SessionState.IDLE) return
        val localized = localizedContext()
        val title = localized.getString(if (snapshot.state == SessionState.RECONNECTING) R.string.live_notification_reconnecting else R.string.live_notification_recording)
        val latest = snapshot.rows.asReversed().asSequence()
            .takeWhile { it.key != firstRowKey }
            .firstOrNull { it.translation.isNotEmpty() }
        val text = latest?.translation ?: localized.getString(RecordingService.notificationTextRes(activeCaptureMode))
        val content = "$title\n$text"
        if (content == notified) return
        if (RecordingService.update(context, title, text)) {
            notified = content
            notifiedAt = SystemClock.elapsedRealtime()
        }
    }

    // SessionPlatform

    override fun reportError(report: LiveErrorReport) = recordLiveError(report)

    override fun post(block: () -> Unit) {
        main.post(block)
    }

    override fun schedule(delayMs: Long, block: () -> Unit): Cancellable {
        val task = Runnable(block)
        main.postDelayed(task, delayMs)
        return Cancellable { main.removeCallbacks(task) }
    }

    override fun transport(configuration: LiveTranslateConfig, listener: LiveTransport.Listener): LiveTransport =
        configuration.profile.transport(listener, mainExecutor, allowLocalhost)

    override fun startCapture(onChunk: (ByteArray) -> Unit, onError: (String) -> Unit) {
        val activeRecord = recorder.record
        var startedRaw: RawAudioRecorder? = null
        if (options.saveSessions && options.saveAudio && activeRecord != null && !library.isTemporary(activeRecord.id)) {
            val segIndex = recorder.currentSegmentIndex
            val (partFile, tmpFile, finalFile) = library.segmentAudioTargets(activeRecord.id, segIndex)
            val relPath = SessionRecord.segmentAudioRelativePath(activeRecord.id, segIndex)
            val candidate = RawAudioRecorder(
                sessionId = activeRecord.id,
                segmentIndex = segIndex,
                partFile = partFile,
                tmpM4aFile = tmpFile,
                finalM4aFile = finalFile,
                relativePath = relPath,
                onDegraded = { reason, partial ->
                    val retry = partial == null && partFile.isFile && partFile.length() > 0L
                    main.post {
                        if (retry && recorder.record?.id == activeRecord.id && recorder.currentSegmentIndex == segIndex) {
                            recorder.reserveAudioSegment()
                        }
                        onRawAudioDegraded(activeRecord.id, segIndex, reason, partial)
                    }
                },
            )
            try {
                candidate.start()
                startedRaw = candidate
                rawRecorder = candidate
            } catch (_: Exception) {
                notifyRawAudioDegraded(RawAudioRecorder.DegradeReason.ENCODER_OR_IO_ERROR)
            }
        }
        var firstChunk = true
        val tappedOnChunk: (ByteArray) -> Unit = { pcm ->
            if (firstChunk && startedRaw != null) {
                firstChunk = false
                val origin = elapsedMs() - pcm.size / 32L // 16 kHz mono PCM16, in milliseconds
                main.post { if (rawRecorder === startedRaw) recorder.captureStarted(origin) }
            }
            // Retain the actual capture. Echo suppression may only change the recognition copy.
            startedRaw?.offer(pcm)
            onChunk(player?.recognitionPCM(pcm) ?: pcm)
        }
        try {
            when (activeCaptureMode) {
                AudioSourceMode.MICROPHONE -> startMicrophoneCapture(tappedOnChunk, onError)
                AudioSourceMode.SYSTEM_AUDIO -> startSystemAudioCapture(tappedOnChunk, onError, mixed = false)
                AudioSourceMode.SYSTEM_AND_MIC -> startSystemAudioCapture(tappedOnChunk, onError, mixed = true)
            }
        } catch (e: Exception) {
            if (startedRaw != null && rawRecorder === startedRaw) {
                rawRecorder = null
                startedRaw.finishAsync {}
            }
            throw e
        }
    }

    private fun startMicrophoneCapture(onChunk: (ByteArray) -> Unit, onError: (String) -> Unit) {
        val notices = mutableListOf<LiveMessage>()
        var headset: AudioDeviceInfo? = null
        if (options.bluetoothMicrophone) {
            headset = routing.startBluetoothMicrophone()
            if (headset == null) notices += LiveMessage.BluetoothFallback
        }
        // Translated speech from the loudspeaker would be captured and translated again.
        val loudspeaker = config.speechOutputActive && headset == null && !routing.hasHeadphones()
        val source = MicrophoneSource(
            onChunk,
            onError = { msg -> onError(localizedContext().formatLiveMessage(msg)) },
            loudspeaker = loudspeaker,
            preferredDevice = headset,
        )
        try {
            source.start()
        } catch (e: Exception) {
            routing.stopBluetoothMicrophone()
            throw e
        }
        microphone = source
        if (loudspeaker) {
            notices += if (source.echoCancelled) LiveMessage.LoudspeakerEchoCancelled
            else LiveMessage.LoudspeakerNoEchoCancel
        }
        audioManager.registerAudioRecordingCallback(recordingCallback, main)
        recordingCallbackRegistered = true
        emitNotices(notices)
    }

    private fun startSystemAudioCapture(onChunk: (ByteArray) -> Unit, onError: (String) -> Unit, mixed: Boolean) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
            throw LiveTranslateException(LiveMessage.SystemAudioUnsupported)
        }
        val staged = stagedProjection ?: throw LiveTranslateException(LiveMessage.SystemAudioOpenFailed)
        stagedProjection = null
        val projection = try {
            projectionManager?.getMediaProjection(staged.resultCode, staged.data)
        } catch (_: Exception) {
            null
        } ?: throw LiveTranslateException(LiveMessage.SystemAudioOpenFailed)

        // Android 14+ requires registering a MediaProjection.Callback before starting capture.
        projection.registerCallback(projectionCallback, main)
        activeProjection = projection

        val notices = mutableListOf<LiveMessage>()
        if (!mixed) {
            val source = PlaybackAudioSource(
                mediaProjection = projection,
                onChunk = onChunk,
                onError = { msg -> onError(localizedContext().formatLiveMessage(msg)) },
                onSilent = { main.post { if (playbackSource != null) engine.notice(LiveMessage.SystemAudioSilentNotice) } },
            )
            try {
                source.start()
            } catch (e: Exception) {
                releaseProjection()
                throw e
            }
            playbackSource = source
        } else {
            var headset: AudioDeviceInfo? = null
            if (options.bluetoothMicrophone) {
                headset = routing.startBluetoothMicrophone()
                if (headset == null) notices += LiveMessage.BluetoothFallback
            }
            val hasHeadphones = headset != null || routing.hasHeadphones()
            val loudspeaker = config.speechOutputActive && !hasHeadphones
            val source = MixedAudioSource(
                mediaProjection = projection,
                onChunk = onChunk,
                onError = { msg -> onError(localizedContext().formatLiveMessage(msg)) },
                onSystemSilent = { main.post { if (mixedSource != null) engine.notice(LiveMessage.SystemAudioSilentNotice) } },
                loudspeaker = loudspeaker,
                preferredDevice = headset,
            )
            try {
                source.start()
            } catch (e: Exception) {
                releaseProjection()
                routing.stopBluetoothMicrophone()
                throw e
            }
            mixedSource = source
            if (!hasHeadphones) {
                notices += LiveMessage.MixedModeHeadphonesNotice
            }
            audioManager.registerAudioRecordingCallback(recordingCallback, main)
            recordingCallbackRegistered = true
        }
        emitNotices(notices)
    }

    private fun emitNotices(notices: List<LiveMessage>) {
        if (notices.size == 1) engine.notice(notices.single())
        else if (notices.size > 1) engine.notice(LiveMessage.Composite(notices, "\n"))
    }

    override fun stopCapture() {
        main.removeCallbacks(silenceCheck)
        if (recordingCallbackRegistered) {
            recordingCallbackRegistered = false
            audioManager.unregisterAudioRecordingCallback(recordingCallback)
        }
        microphone?.stop()
        microphone = null
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            playbackSource?.stop()
            playbackSource = null
            mixedSource?.stop()
            mixedSource = null
        }
        stagedProjection = null
        releaseProjection()
        releaseRouting()
        val activeRaw = rawRecorder
        rawRecorder = null
        if (activeRaw != null) {
            val recId = activeRaw.sessionId
            val segIdx = activeRaw.segmentIndex
            pendingAudioFinishId = recId
            _ui.update { it.copy(finalizingAudio = true) }
            activeRaw.finishAsync { result ->
                main.post { onRawAudioFinalized(recId, segIdx, result) }
            }
        }
    }

    private fun releaseProjection() {
        val projection = activeProjection ?: return
        activeProjection = null
        releasingProjection = true
        try {
            projection.unregisterCallback(projectionCallback)
        } catch (_: Exception) {
        }
        try {
            projection.stop()
        } catch (_: Exception) {
        }
        releasingProjection = false
    }

    private fun setEchoCancellation(enabled: Boolean): Boolean =
        microphone?.setEchoCancellation(enabled) ?: mixedSource?.setEchoCancellation(enabled) ?: false

    override fun speech(): SpeechOutput {
        lateinit var created: SpeechPlayer
        created = SpeechPlayer(
            audioManager, main, voiceRoute = routing.bluetoothActive,
            captureMode = activeCaptureMode,
            setEchoCancellation = ::setEchoCancellation,
            onFocusLost = {
                if (player === created) engine.interruptPlayback(LiveMessage.AudioFocusLost)
            },
            onStopped = {
                if (player === created) {
                    player = null
                    releaseRouting()
                }
            },
        )
        player = created
        return created
    }

    override fun sessionActive(active: Boolean) {
        if (active) {
            firstRowKey = engine.snapshot.rows.lastOrNull()?.key
            notified = ""
            if (!RecordingService.isRunningFor(activeCaptureMode)) {
                RecordingService.start(context, activeCaptureMode)
            }
            if (!monitoringNetwork) {
                connectivity.registerDefaultNetworkCallback(networkCallback, main)
                monitoringNetwork = true
            }
            syncOverlay()
        } else {
            if (monitoringNetwork) {
                monitoringNetwork = false
                connectivity.unregisterNetworkCallback(networkCallback)
            }
            main.removeCallbacks(notificationUpdate)
            notificationPending = false
            RecordingService.stop(context)
            syncOverlay()
        }
    }

    /** The Bluetooth headset stays selected until both capture and the tail of the speech are done. */
    private fun releaseRouting() {
        if (microphone == null && mixedSource == null && player == null) routing.stopBluetoothMicrophone()
    }

    private val projectionCallback = object : MediaProjection.Callback() {
        override fun onStop() {
            if (releasingProjection) return
            activeProjection = null
            engine.captureInterrupted(LiveMessage.SystemAudioProjectionStopped)
        }
    }

    private val networkCallback = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: Network) = engine.networkAvailable(network.networkHandle)
        override fun onLost(network: Network) = engine.networkLost()
    }

    // A call or another recorder with priority silences this capture (reported on Android 10+).
    private val silenceCheck = Runnable {
        engine.captureInterrupted(LiveMessage.MicOccupied)
    }

    private val recordingCallback = object : AudioManager.AudioRecordingCallback() {
        override fun onRecordingConfigChanged(configs: List<AudioRecordingConfiguration>) {
            val session = microphone?.sessionId
                ?: (if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) mixedSource?.micSessionId else null)
                ?: return
            val silenced = Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q &&
                configs.any { it.clientAudioSessionId == session && it.isClientSilenced }
            main.removeCallbacks(silenceCheck)
            // Brief silencing (e.g. a voice assistant hotword) is tolerated.
            if (silenced) main.postDelayed(silenceCheck, 2_000)
        }
    }

    private companion object {
        const val PROJECTION_FGS_TIMEOUT_MS = 5_000L
    }
}
