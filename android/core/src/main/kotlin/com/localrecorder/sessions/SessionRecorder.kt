package com.localrecorder.sessions

import com.localrecorder.live.Cancellable
import com.localrecorder.live.SessionSnapshot
import com.localrecorder.live.SessionState
import com.localrecorder.live.SubtitleRow
import java.time.ZoneId

/** Metadata of the finalized raw audio file recorded for a single segment. */
data class SegmentAudio(
    val relativePath: String,
    val durationMs: Long,
    val mime: String = SessionRecord.AUDIO_MIME_MP4,
) {
    val isValid: Boolean get() = relativePath.isNotBlank() && durationMs > 0L
}

/**
 * Turns the snapshots of one recording into a [SessionRecord]: finalized text and optional raw audio
 * metadata are kept. A row is stored once its source is done (a translation-only row once its
 * connection has ended); its translation is stored once that is done, and a later translation
 * updates the same row in place. Break markers become `break` rows. If a segment ends with no text
 * rows (e.g. network outage or service error) but valid raw audio (`durationMs > 0`), the segment
 * and session are preserved (docs/SESSIONS.md #88). Changes reach [Sink.save] at most about once a
 * second, and immediately on [flush] and when the recording ends. Call everything on the session
 * thread.
 */
class SessionRecorder(
    private val clock: () -> Long,
    private val schedule: (Long, () -> Unit) -> Cancellable,
    private val zone: ZoneId,
    private val sink: Sink,
) {
    interface Sink {
        /** Persist [record] (or keep it in memory when saving is off). */
        fun save(record: SessionRecord)

        /**
         * The recording ended. [record] is the session as it now stands, or null when a new session ended
         * without any text and was dropped (anything saved for it should go too).
         */
        fun ended(id: String, record: SessionRecord?)
    }

    companion object {
        const val SAVE_DELAY_MS = 1_000L
    }

    private class Seen(val row: SubtitleRow, val atMs: Long)

    /** The session being recorded, including rows not yet handed to the sink; null when not recording. */
    var record: SessionRecord? = null
        private set

    /** The session before this recording (null for a new one). */
    var base: SessionRecord? = null
        private set

    /** Segment index currently being recorded (valid while [record] is non-null). */
    val currentSegmentIndex: Int get() = segment

    private var segment = 0
    private var segmentStart = 0L
    private var audioOriginMs: Long? = null
    private var awaitingRecovery = false
    private var segmentAudio: SegmentAudio? = null
    private var earlier: List<SessionRow> = emptyList()
    private val keys = ArrayList<String>()
    private val rows = ArrayList<SessionRow>()
    private val index = HashMap<String, Int>()
    private val seen = HashMap<String, Seen>()
    private var sawActive = false
    private var dirty = false
    private var pending: Cancellable? = null

    /** Starts a new segment in [existing] (continue recording) or in a new session with [newId]. */
    fun begin(existing: SessionRecord?, newId: String, targetLanguage: String?, mode: String = SessionRecord.MODE_LIVE_TRANSLATE): SessionRecord {
        finish()
        val now = clock()
        val start = existing ?: SessionRecord(newId, "", false, now, now, emptyList(), emptyList()).retitled(zone)
        base = existing
        segment = start.segments.size
        segmentStart = now
        audioOriginMs = null
        awaitingRecovery = false
        segmentAudio = null
        earlier = start.rows
        keys.clear()
        rows.clear()
        index.clear()
        seen.clear()
        sawActive = false
        dirty = false
        val started = start.copy(segments = start.segments + SessionSegment(now, null, targetLanguage, mode))
        record = started
        return started
    }

    /** [SubtitleRow.audioStartMs] is measured on the monotonic capture clock, not the wall clock. */
    fun captureStarted(elapsedMs: Long) {
        if (record != null && audioOriginMs == null) audioOriginMs = elapsedMs
    }

    /** An appended segment's slot must not be reused while its ADTS file awaits a retry. */
    fun reserveAudioSegment() {
        awaitingRecovery = true
    }

    /** Attaches finalized local raw audio metadata for the currently open segment. */
    fun attachSegmentAudio(segmentIndex: Int, audio: SegmentAudio) {
        val current = record ?: return
        if (segmentIndex != segment || !audio.isValid) return
        segmentAudio = audio
        val segments = current.segments.toMutableList()
        if (segmentIndex in segments.indices) {
            segments[segmentIndex] = segments[segmentIndex].copy(
                audioFile = audio.relativePath,
                audioDurationMs = audio.durationMs,
                audioMime = audio.mime,
            )
            record = current.copy(segments = segments).retitled(zone)
            dirty = true
        }
    }

    /** In-memory overlay for the just-ended dialogue. Use absolute row indices so repeated
     * phrases, late inserts and continuation markers never attach the wrong translation. */
    fun finalizedDialogueRows(): Map<Int, SubtitleRow> = buildMap {
        this@SessionRecorder.keys.forEachIndexed { index, key ->
            val live = seen[key]?.row ?: return@forEachIndexed
            if (live.speaker != "unknown" || !live.sourceDone) return@forEachIndexed
            val stored = rows[index]
            val absolute = earlier.size + index
            put(absolute, live.copy(
                key = "r:$absolute",
                translation = stored.translation,
                translationDone = true,
                translationA = if (live.translationADone) live.translationA else "",
                translationB = if (live.translationBDone) live.translationB else "",
                translationADone = true,
                translationBDone = true,
            ))
        }
    }

    /** Arrival time already tracked for subtitle offsets, including an unfinished row. */
    fun firstSeenAtMs(key: String): Long? = seen[key]?.atMs

    fun observe(snapshot: SessionSnapshot) = observe(snapshot, finishOnIdle = true)

    fun observe(snapshot: SessionSnapshot, finishOnIdle: Boolean) {
        if (record == null) return
        if (snapshot.state != SessionState.IDLE) sawActive = true
        var changed = false
        var anchor = -1
        for (row in snapshot.rows) {
            val previous = seen[row.key]
            if (previous != null && previous.row === row) {
                index[row.key]?.let { anchor = it }
                continue
            }
            val at = previous?.atMs ?: clock()
            seen[row.key] = Seen(row, at)
            val position = index[row.key]
            val stored = stored(row, at, position?.let(rows::get))
            if (position != null) {
                anchor = position
                if (stored != null && stored != rows[position]) {
                    rows[position] = stored
                    changed = true
                }
            } else if (stored != null) {
                // Keep the on-screen order even when an earlier row is finalized after a later one.
                val insertAt = when {
                    anchor >= 0 -> anchor + 1
                    snapshot.trimmed -> rows.size
                    else -> 0
                }
                rows.add(insertAt, stored)
                keys.add(insertAt, row.key)
                if (insertAt == rows.size - 1) index[row.key] = insertAt else reindex()
                anchor = insertAt
                changed = true
            }
        }
        if (changed) {
            record = record?.copy(rows = earlier + rows, updatedAtMs = clock())?.retitled(zone)
            dirty = true
            if (pending == null) pending = schedule(SAVE_DELAY_MS) {
                pending = null
                flush()
            }
        }
        if (finishOnIdle && sawActive && snapshot.state == SessionState.IDLE) finish()
    }

    /** A blank title restores the automatic one. */
    fun rename(title: String) {
        val current = record ?: return
        record = SessionStore.renamed(current, title, zone)
        dirty = true
        flush()
    }

    /** Hands pending changes to the sink now (stop, app in the background). */
    fun flush() {
        pending?.cancel()
        pending = null
        val current = record ?: return
        // A new session is written only once it has text or valid raw audio.
        if (!dirty) return
        dirty = false
        if (rows.any { !it.isBreak } || segmentAudio?.isValid == true) {
            sink.save(current)
        } else {
            // An early rename may change the base, but a break alone must not append a segment.
            val previous = base ?: return
            if (current.title != previous.title || current.titleEdited != previous.titleEdited) {
                sink.save(previous.copy(title = current.title, titleEdited = current.titleEdited))
            }
        }
    }

    /** Ends the segment; safe to call more than once. Optionally attaches finalized segment audio. */
    fun finish(audio: SegmentAudio? = null) {
        val current = record ?: return
        pending?.cancel()
        pending = null
        record = null
        val previous = base
        base = null
        val effectiveAudio = audio?.takeIf { it.isValid } ?: segmentAudio?.takeIf { it.isValid }
        segmentAudio = null
        val final: SessionRecord? = when {
            rows.any { !it.isBreak } || effectiveAudio != null || (previous != null && awaitingRecovery) -> {
                val now = clock()
                val segments = current.segments.toMutableList()
                val last = segments.last()
                segments[segments.lastIndex] = last.copy(
                    endedAtMs = now,
                    audioFile = effectiveAudio?.relativePath ?: last.audioFile,
                    audioDurationMs = effectiveAudio?.durationMs ?: last.audioDurationMs,
                    audioMime = effectiveAudio?.mime ?: last.audioMime,
                )
                current.copy(segments = segments, updatedAtMs = now).retitled(zone)
            }
            // Neither text nor valid audio: the session stays as it was, apart from a rename.
            previous != null -> previous.copy(title = current.title, titleEdited = current.titleEdited)
            else -> null
        }
        if (final != null && final != previous) sink.save(final)
        sink.ended(current.id, final)
    }

    private fun stored(row: SubtitleRow, firstSeenMs: Long, existing: SessionRow?): SessionRow? {
        val offset = (firstSeenMs - segmentStart).coerceAtLeast(0)
        // The on-screen switch marker is saved on the first utterance in the new language.
        if (row.languageChange) return null
        if (row.marker.isNotEmpty()) return existing ?: SessionRow(segment, SessionRow.KIND_BREAK, offset)
        if (!row.sourceDone) return existing
        val target = if (row.speaker == null) row.targetLanguage ?: record?.segments?.get(segment)?.targetLanguage else row.targetLanguage
        val translation = when {
            row.translationDone -> row.translation
            existing?.speaker == row.speaker && existing?.targetLanguage == target -> existing?.translation.orEmpty()
            else -> ""
        }
        if (row.source.isEmpty() && translation.isEmpty()) return existing
        val origin = audioOriginMs
        val capturedOffset = if (origin != null) row.audioStartMs?.let { (it - origin).coerceAtLeast(0) } else null
        return SessionRow(segment, SessionRow.KIND_TEXT, capturedOffset ?: existing?.offsetMs ?: offset, row.source, translation,
            targetLanguage = target,
            sourceLanguage = row.sourceLanguage, speaker = row.speaker, languageSwitch = row.languageSwitch)
    }

    private fun reindex() {
        index.clear()
        keys.forEachIndexed { position, key -> index[key] = position }
    }
}
