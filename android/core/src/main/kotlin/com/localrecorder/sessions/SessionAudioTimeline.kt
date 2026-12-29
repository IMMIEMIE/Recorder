package com.localrecorder.sessions

import java.util.Locale

/** One audio-backed segment projected onto a session's virtual continuous playback timeline. */
data class AudioTrackSegment(
    val segmentIndex: Int,
    val audioFile: String,
    val durationMs: Long,
    val timelineStartMs: Long,
) {
    val timelineEndMs: Long get() = timelineStartMs + durationMs
}

/** Resolved target on the virtual continuous playback timeline. */
data class TimelinePosition(
    val trackIndex: Int,
    val segmentIndex: Int,
    val positionInSegmentMs: Long,
    val globalPositionMs: Long,
)

/**
 * Maps multi-segment ("continue recording") sessions onto one continuous audio timeline for
 * playback, seeking, and subtitle click-to-seek (docs/SESSIONS.md #88).
 */
class SessionAudioTimeline(val tracks: List<AudioTrackSegment>) {
    val isEmpty: Boolean get() = tracks.isEmpty()
    val totalDurationMs: Long get() = tracks.lastOrNull()?.timelineEndMs ?: 0L

    /** Resolves a global timestamp into a specific audio segment and offset within that segment. */
    fun resolveGlobalPosition(globalMs: Long): TimelinePosition? {
        if (tracks.isEmpty()) return null
        val clamped = globalMs.coerceIn(0L, totalDurationMs)
        for ((index, track) in tracks.withIndex()) {
            if (clamped < track.timelineEndMs || index == tracks.lastIndex) {
                val localMs = (clamped - track.timelineStartMs).coerceIn(0L, track.durationMs)
                return TimelinePosition(
                    trackIndex = index,
                    segmentIndex = track.segmentIndex,
                    positionInSegmentMs = localMs,
                    globalPositionMs = clamped,
                )
            }
        }
        return null
    }

    /**
     * Maps a subtitle row's `(segmentIndex, offsetInSegmentMs)` to the virtual continuous timeline:
     * `sum(prior audio segment durations) + clamp(offset, 0, segment.audioDurationMs)`.
     * Returns null if that segment has no audio track.
     */
    fun globalPositionOf(segmentIndex: Int, offsetInSegmentMs: Long): Long? {
        val track = tracks.firstOrNull { it.segmentIndex == segmentIndex } ?: return null
        return track.timelineStartMs + offsetInSegmentMs.coerceIn(0L, track.durationMs)
    }

    /** Computes the global seek timestamp for `record.rows[rowIndex]`, or null for breaks/unrecorded segments. */
    fun rowSeekPositionMs(record: SessionRecord, rowIndex: Int): Long? {
        val row = record.rows.getOrNull(rowIndex) ?: return null
        if (row.isBreak) return null
        return globalPositionOf(row.segment, row.offsetMs)
    }

    /** Computes the global seek timestamp for a UI row key (`r:<index>`). */
    fun rowSeekPositionMs(record: SessionRecord, uiRowKey: String): Long? {
        if (!uiRowKey.startsWith("r:")) return null
        val index = uiRowKey.substring(2).toIntOrNull() ?: return null
        return rowSeekPositionMs(record, index)
    }

    companion object {
        val PLAYBACK_SPEEDS: List<Float> = listOf(0.75f, 1.0f, 1.25f, 1.5f, 2.0f)

        /**
         * Builds a timeline from all audio-backed segments of [record] whose relative path is safe
         * and satisfies [exists].
         */
        fun from(record: SessionRecord, exists: (String) -> Boolean = { true }): SessionAudioTimeline {
            val tracks = ArrayList<AudioTrackSegment>(record.segments.size)
            var cursor = 0L
            record.segments.forEachIndexed { index, segment ->
                val file = segment.audioFile
                val duration = segment.audioDurationMs
                if (file != null && duration != null && duration > 0L &&
                    SessionRecord.isValidId(record.id) && file == SessionRecord.segmentAudioRelativePath(record.id, index) &&
                    exists(file)
                ) {
                    tracks.add(AudioTrackSegment(index, file, duration, cursor))
                    cursor += duration
                }
            }
            return SessionAudioTimeline(tracks)
        }

        fun nextSpeed(current: Float): Float {
            val idx = PLAYBACK_SPEEDS.indexOfFirst { kotlin.math.abs(it - current) < 0.01f }
            return if (idx < 0) 1.0f else PLAYBACK_SPEEDS[(idx + 1) % PLAYBACK_SPEEDS.size]
        }

        fun formatSpeed(speed: Float): String = when {
            kotlin.math.abs(speed - 0.75f) < 0.01f -> "0.75x"
            kotlin.math.abs(speed - 1.0f) < 0.01f -> "1.0x"
            kotlin.math.abs(speed - 1.25f) < 0.01f -> "1.25x"
            kotlin.math.abs(speed - 1.5f) < 0.01f -> "1.5x"
            kotlin.math.abs(speed - 2.0f) < 0.01f -> "2.0x"
            else -> String.format(Locale.US, "%.2gx", speed)
        }

        fun formatDuration(ms: Long): String {
            val totalSeconds = (ms.coerceAtLeast(0L) / 1_000L)
            val hours = totalSeconds / 3_600L
            val minutes = (totalSeconds % 3_600L) / 60L
            val seconds = totalSeconds % 60L
            return if (hours > 0L) String.format(Locale.US, "%d:%02d:%02d", hours, minutes, seconds)
            else String.format(Locale.US, "%02d:%02d", minutes, seconds)
        }

        fun formatStorageSize(bytes: Long): String {
            val safe = bytes.coerceAtLeast(0L)
            return when {
                safe < 1_024L -> "$safe B"
                safe < 1_024L * 1_024L -> String.format(Locale.US, "%.1f KB", safe / 1_024.0)
                safe < 1_024L * 1_024L * 1_024L -> String.format(Locale.US, "%.1f MB", safe / (1_024.0 * 1_024.0))
                else -> String.format(Locale.US, "%.2f GB", safe / (1_024.0 * 1_024.0 * 1_024.0))
            }
        }
    }
}
