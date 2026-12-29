package com.localrecorder.shengjian

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.media.MediaPlayer
import android.os.Build
import android.os.Handler
import com.localrecorder.sessions.SessionAudioTimeline
import com.localrecorder.sessions.SessionRecord
import java.io.File

/** Snapshot of historical session audio playback for Compose UI. */
data class AudioPlaybackState(
    val sessionId: String? = null,
    val totalDurationMs: Long = 0L,
    val positionMs: Long = 0L,
    val isPlaying: Boolean = false,
    val speed: Float = 1.0f,
    val activeSegmentIndex: Int? = null,
) {
    val hasAudio: Boolean get() = sessionId != null && totalDurationMs > 0L
}

/**
 * Virtual continuous multi-segment audio player built purely on Android's native [MediaPlayer]
 * and [AudioManager] focus APIs (docs/SESSIONS.md #88). Call all methods on the main thread.
 */
class SessionAudioPlayer(
    private val context: Context,
    private val audioManager: AudioManager,
    private val main: Handler,
    private val onStateChanged: (AudioPlaybackState) -> Unit,
    private val onError: () -> Unit,
) {
    private var state = AudioPlaybackState()
    private var timeline = SessionAudioTimeline(emptyList())
    private var trackFiles: List<File> = emptyList()
    private var currentTrackIndex = -1
    private var mediaPlayer: MediaPlayer? = null
    private var prepared = false
    private var focusRequest: AudioFocusRequest? = null
    private var noisyReceiverRegistered = false

    private val audioAttributes: AudioAttributes = AudioAttributes.Builder()
        .setUsage(AudioAttributes.USAGE_MEDIA)
        .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
        .build()

    private val noisyReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            if (intent?.action == AudioManager.ACTION_AUDIO_BECOMING_NOISY) {
                main.post { pause() }
            }
        }
    }

    private val progressTicker = object : Runnable {
        override fun run() {
            val mp = mediaPlayer
            val track = timeline.tracks.getOrNull(currentTrackIndex)
            if (mp == null || !prepared || track == null || !state.isPlaying) return
            val localMs = try {
                mp.currentPosition.toLong().coerceIn(0L, track.durationMs)
            } catch (_: IllegalStateException) {
                return
            }
            val globalMs = (track.timelineStartMs + localMs).coerceIn(0L, timeline.totalDurationMs)
            publish(state.copy(positionMs = globalMs, activeSegmentIndex = track.segmentIndex))
            main.postDelayed(this, PROGRESS_TICK_MS)
        }
    }

    /** Loads a finished session's audio timeline. Keeps playback intact if the same timeline is already loaded. */
    fun load(sessionId: String, record: SessionRecord, fileResolver: (String) -> File?) {
        val nextTimeline = SessionAudioTimeline.from(record) { rel ->
            fileResolver(rel)?.let { it.isFile && it.length() > 0L } == true
        }
        val nextFiles = nextTimeline.tracks.mapNotNull { fileResolver(it.audioFile) }
        if (nextTimeline.isEmpty || nextFiles.size != nextTimeline.tracks.size) {
            clear()
            return
        }
        if (state.sessionId == sessionId && timeline.tracks == nextTimeline.tracks) {
            return
        }
        releasePlayerAndFocus()
        timeline = nextTimeline
        trackFiles = nextFiles
        currentTrackIndex = -1
        publish(
            AudioPlaybackState(
                sessionId = sessionId,
                totalDurationMs = nextTimeline.totalDurationMs,
                positionMs = 0L,
                isPlaying = false,
                speed = state.speed,
                activeSegmentIndex = nextTimeline.tracks.firstOrNull()?.segmentIndex,
            ),
        )
    }

    /** Retain the selection, not a player or audio focus, across Activity restarts. */
    fun release() {
        pause()
        releasePlayerAndFocus()
    }

    /** Releases playback and clears loaded session state. */
    fun clear() {
        releasePlayerAndFocus()
        timeline = SessionAudioTimeline(emptyList())
        trackFiles = emptyList()
        currentTrackIndex = -1
        publish(AudioPlaybackState(speed = state.speed))
    }

    fun togglePlayPause() {
        if (!state.hasAudio) return
        if (state.isPlaying) {
            pause()
        } else {
            val startAt = if (state.positionMs >= state.totalDurationMs) 0L else state.positionMs
            seekTo(startAt, autoPlay = true)
        }
    }

    fun pause() {
        main.removeCallbacks(progressTicker)
        val mp = mediaPlayer
        val track = timeline.tracks.getOrNull(currentTrackIndex)
        var currentPos = state.positionMs
        if (mp != null && prepared && track != null) {
            try {
                currentPos = (track.timelineStartMs + mp.currentPosition.toLong().coerceIn(0L, track.durationMs))
                    .coerceIn(0L, timeline.totalDurationMs)
                if (mp.isPlaying) mp.pause()
            } catch (_: IllegalStateException) {
            }
        }
        abandonFocusAndNoisy()
        if (state.isPlaying || state.positionMs != currentPos) {
            publish(state.copy(isPlaying = false, positionMs = currentPos))
        }
    }

    /** Seeks to [globalPositionMs] across segments, optionally starting playback immediately. */
    fun seekTo(globalPositionMs: Long, autoPlay: Boolean = false) {
        if (!state.hasAudio) return
        val resolved = timeline.resolveGlobalPosition(globalPositionMs) ?: return
        val shouldPlay = autoPlay || state.isPlaying

        if (resolved.trackIndex == currentTrackIndex && mediaPlayer != null && prepared) {
            try {
                mediaPlayer?.seekTo(resolved.positionInSegmentMs, MediaPlayer.SEEK_CLOSEST)
            } catch (_: Exception) {
                try {
                    mediaPlayer?.seekTo(resolved.positionInSegmentMs.toInt())
                } catch (_: Exception) {
                }
            }
            publish(state.copy(positionMs = resolved.globalPositionMs, activeSegmentIndex = resolved.segmentIndex))
            if (shouldPlay && !state.isPlaying) {
                startPreparedPlayer()
            }
            return
        }

        openTrack(
            trackIndex = resolved.trackIndex,
            offsetMs = resolved.positionInSegmentMs,
            globalPositionMs = resolved.globalPositionMs,
            startImmediately = shouldPlay,
        )
    }

    fun cycleSpeed() {
        setSpeed(SessionAudioTimeline.nextSpeed(state.speed))
    }

    fun setSpeed(newSpeed: Float) {
        val clamped = newSpeed.coerceIn(0.5f, 2.5f)
        if (kotlin.math.abs(state.speed - clamped) < 0.001f) return
        publish(state.copy(speed = clamped))
        val mp = mediaPlayer
        // Only apply PlaybackParams while playing: on some Android devices calling setPlaybackParams
        // on a paused MediaPlayer silently resumes playback.
        if (mp != null && prepared && state.isPlaying) {
            applySpeedSafely(mp, clamped)
        }
    }

    /** Maps a finished session's subtitle row key (`r:<index>`) to its seek timestamp, or null. */
    fun timelineRowPositionMs(record: SessionRecord, uiRowKey: String): Long? {
        if (state.sessionId != record.id || timeline.isEmpty) return null
        return timeline.rowSeekPositionMs(record, uiRowKey)
    }

    private fun openTrack(
        trackIndex: Int,
        offsetMs: Long,
        globalPositionMs: Long,
        startImmediately: Boolean,
    ) {
        val track = timeline.tracks.getOrNull(trackIndex) ?: return
        val file = trackFiles.getOrNull(trackIndex) ?: return
        if (!file.isFile || file.length() <= 0L) {
            failPlayback()
            return
        }

        releaseMediaPlayerOnly()
        currentTrackIndex = trackIndex
        val mp = MediaPlayer()
        mediaPlayer = mp
        prepared = false

        try {
            mp.setAudioAttributes(audioAttributes)
            mp.setDataSource(file.absolutePath)
            mp.setOnCompletionListener { completed ->
                if (completed !== mediaPlayer || !state.isPlaying) return@setOnCompletionListener
                onTrackCompleted()
            }
            mp.setOnErrorListener { failed, _, _ ->
                if (failed !== mediaPlayer) return@setOnErrorListener true
                failPlayback()
                true
            }
            mp.prepare()
            prepared = true
            if (offsetMs > 0L) {
                try {
                    mp.seekTo(offsetMs, MediaPlayer.SEEK_CLOSEST)
                } catch (_: Exception) {
                    mp.seekTo(offsetMs.toInt())
                }
            }
            publish(state.copy(positionMs = globalPositionMs, activeSegmentIndex = track.segmentIndex))
            if (startImmediately) {
                startPreparedPlayer()
            } else {
                abandonFocusAndNoisy()
                publish(state.copy(isPlaying = false))
            }
        } catch (_: Exception) {
            failPlayback()
        }
    }

    private fun startPreparedPlayer() {
        val mp = mediaPlayer ?: return
        if (!prepared) return
        val granted = requestAudioFocus()
        if (!granted) {
            publish(state.copy(isPlaying = false))
            return
        }
        registerNoisyReceiver()
        try {
            mp.setVolume(1.0f, 1.0f)
            applySpeedSafely(mp, state.speed)
            if (!mp.isPlaying) mp.start()
            publish(state.copy(isPlaying = true))
            main.removeCallbacks(progressTicker)
            main.postDelayed(progressTicker, PROGRESS_TICK_MS)
        } catch (_: Exception) {
            failPlayback()
        }
    }

    private fun onTrackCompleted() {
        main.removeCallbacks(progressTicker)
        val nextIndex = currentTrackIndex + 1
        val nextTrack = timeline.tracks.getOrNull(nextIndex)
        if (nextTrack != null) {
            openTrack(
                trackIndex = nextIndex,
                offsetMs = 0L,
                globalPositionMs = nextTrack.timelineStartMs,
                startImmediately = true,
            )
        } else {
            abandonFocusAndNoisy()
            publish(state.copy(isPlaying = false, positionMs = timeline.totalDurationMs))
        }
    }

    private fun failPlayback() {
        releasePlayerAndFocus()
        publish(state.copy(isPlaying = false))
        onError()
    }

    private fun applySpeedSafely(mp: MediaPlayer, speed: Float) {
        try {
            val params = mp.playbackParams
            params.speed = speed
            mp.playbackParams = params
        } catch (_: Exception) {
        }
    }

    private fun requestAudioFocus(): Boolean {
        if (focusRequest != null) return true
        val req = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN)
            .setAudioAttributes(audioAttributes)
            .setOnAudioFocusChangeListener({ change ->
                when (change) {
                    AudioManager.AUDIOFOCUS_LOSS,
                    AudioManager.AUDIOFOCUS_LOSS_TRANSIENT,
                    -> pause()
                    AudioManager.AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK -> {
                        try {
                            mediaPlayer?.setVolume(0.25f, 0.25f)
                        } catch (_: Exception) {
                        }
                    }
                    AudioManager.AUDIOFOCUS_GAIN -> {
                        try {
                            mediaPlayer?.setVolume(1.0f, 1.0f)
                        } catch (_: Exception) {
                        }
                    }
                }
            }, main)
            .build()
        val result = audioManager.requestAudioFocus(req)
        return if (result == AudioManager.AUDIOFOCUS_REQUEST_GRANTED) {
            focusRequest = req
            true
        } else {
            false
        }
    }

    private fun registerNoisyReceiver() {
        if (noisyReceiverRegistered) return
        val filter = IntentFilter(AudioManager.ACTION_AUDIO_BECOMING_NOISY)
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                context.registerReceiver(noisyReceiver, filter, Context.RECEIVER_NOT_EXPORTED)
            } else {
                @Suppress("UnspecifiedRegisterReceiverFlag")
                context.registerReceiver(noisyReceiver, filter)
            }
            noisyReceiverRegistered = true
        } catch (_: Exception) {
        }
    }

    private fun abandonFocusAndNoisy() {
        focusRequest?.let { req ->
            try {
                audioManager.abandonAudioFocusRequest(req)
            } catch (_: Exception) {
            }
        }
        focusRequest = null
        if (noisyReceiverRegistered) {
            noisyReceiverRegistered = false
            try {
                context.unregisterReceiver(noisyReceiver)
            } catch (_: Exception) {
            }
        }
    }

    private fun releaseMediaPlayerOnly() {
        main.removeCallbacks(progressTicker)
        prepared = false
        val mp = mediaPlayer
        mediaPlayer = null
        if (mp != null) {
            try {
                mp.setOnCompletionListener(null)
                mp.setOnErrorListener(null)
                if (mp.isPlaying) mp.stop()
            } catch (_: Exception) {
            }
            try {
                mp.release()
            } catch (_: Exception) {
            }
        }
    }

    private fun releasePlayerAndFocus() {
        releaseMediaPlayerOnly()
        abandonFocusAndNoisy()
        currentTrackIndex = -1
    }

    private fun publish(next: AudioPlaybackState) {
        state = next
        onStateChanged(next)
    }

    private companion object {
        const val PROGRESS_TICK_MS = 120L
    }
}
