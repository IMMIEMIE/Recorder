package com.localrecorder.sessions

import org.json.JSONArray
import org.json.JSONObject
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.time.temporal.ChronoUnit

/** One recording (the first one or a "continue recording") inside a session. */
data class SessionSegment(
    val startedAtMs: Long,
    /** Null while recording. */
    val endedAtMs: Long?,
    /** Null when the segment had no translation. */
    val targetLanguage: String?,
    val mode: String = SessionRecord.MODE_LIVE_TRANSLATE,
    /** Relative path under sessions/ root, e.g. `audio/<sessionId>/seg-<index>.m4a`. */
    val audioFile: String? = null,
    /** Actual recorded audio duration in milliseconds (> 0 when valid). */
    val audioDurationMs: Long? = null,
    /** MIME type of the recorded audio, fixed `audio/mp4`. */
    val audioMime: String? = null,
) {
    val hasAudio: Boolean get() = !audioFile.isNullOrBlank() && (audioDurationMs ?: 0L) > 0L

    fun withoutAudio(): SessionSegment =
        if (audioFile == null && audioDurationMs == null && audioMime == null) this
        else copy(audioFile = null, audioDurationMs = null, audioMime = null)
}

/** A finalized row: text, or a connection break (`kind = break`, empty texts). */
data class SessionRow(
    /** Index into [SessionRecord.segments]. */
    val segment: Int,
    val kind: String,
    /** Relative to the start of its segment. */
    val offsetMs: Long,
    val source: String = "",
    val translation: String = "",
    val targetLanguage: String? = null,
    val sourceLanguage: String? = null,
    val speaker: String? = null,
    val languageSwitch: String? = null,
) {
    val switchMarker: String? get() = languageSwitch?.let(SessionText::clean)?.takeIf { it.isNotEmpty() }
        ?.let { "译文语言已切换为 $it" }
    val speakerPrefix: String get() = when (speaker) {
        "A", "B" -> "$speaker："
        "unknown" -> "未识别："
        else -> ""
    }

    val isBreak: Boolean get() = kind == KIND_BREAK

    companion object {
        const val KIND_TEXT = "text"
        const val KIND_BREAK = "break"
    }
}

/** Session file v1 (docs/SESSIONS.md). Stores finalized text and optional local raw audio metadata. */
data class SessionRecord(
    val id: String,
    val title: String,
    val titleEdited: Boolean,
    val createdAtMs: Long,
    val updatedAtMs: Long,
    val segments: List<SessionSegment>,
    val rows: List<SessionRow>,
) {
    val hasAudio: Boolean get() = segments.any { it.hasAudio }
    val hasContent: Boolean get() = rows.any { it.kind == SessionRow.KIND_TEXT } || hasAudio
    val totalAudioDurationMs: Long get() = segments.sumOf { if (it.hasAudio) it.audioDurationMs ?: 0L else 0L }

    val summary: SessionSummary get() = SessionSummary(
        id = id,
        title = title,
        createdAtMs = createdAtMs,
        updatedAtMs = updatedAtMs,
        hasAudio = hasAudio,
        totalAudioDurationMs = totalAudioDurationMs,
    )

    fun toJson(): String {
        val segmentArray = JSONArray()
        for (segment in segments) {
            val obj = JSONObject()
                .put("started_at_ms", segment.startedAtMs)
                .put("ended_at_ms", segment.endedAtMs ?: JSONObject.NULL)
                .put("target_language", segment.targetLanguage ?: JSONObject.NULL)
                .put("mode", segment.mode)
            if (segment.audioFile != null) obj.put("audio_file", segment.audioFile)
            if (segment.audioDurationMs != null) obj.put("audio_duration_ms", segment.audioDurationMs)
            if (segment.audioMime != null) obj.put("audio_mime", segment.audioMime)
            segmentArray.put(obj)
        }
        val rowArray = JSONArray()
        for (row in rows) {
            rowArray.put(
                JSONObject()
                    .put("segment", row.segment)
                    .put("kind", row.kind)
                    .put("offset_ms", row.offsetMs)
                    .put("source", row.source)
                    .put("translation", row.translation)
                    .put("target_language", row.targetLanguage)
                    .put("source_language", row.sourceLanguage)
                    .put("speaker", row.speaker)
                    .put("language_switch", row.languageSwitch),
            )
        }
        return JSONObject()
            .put("schema_version", SCHEMA_VERSION)
            .put("id", id)
            .put("title", title)
            .put("title_edited", titleEdited)
            .put("created_at_ms", createdAtMs)
            .put("updated_at_ms", updatedAtMs)
            .put("segments", segmentArray)
            .put("rows", rowArray)
            .toString()
    }

    /** The title to use after rows or audio change: kept when the user renamed the session, otherwise regenerated. */
    fun retitled(zone: ZoneId): SessionRecord =
        if (titleEdited) this else copy(title = SessionText.defaultTitle(createdAtMs, rows, zone, hasAudio = hasAudio))

    companion object {
        const val SCHEMA_VERSION = 1
        const val MODE_LIVE_TRANSLATE = "live_translate"
        const val AUDIO_MIME_MP4 = "audio/mp4"

        private val ID = Regex("^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")

        /** Lowercase UUIDs only: the ID is also the file name. */
        fun isValidId(id: String): Boolean = ID.matches(id)

        /** Canonical relative path stored in `SessionSegment.audioFile`. */
        fun segmentAudioRelativePath(sessionId: String, segmentIndex: Int): String {
            require(isValidId(sessionId)) { "invalid session id" }
            require(segmentIndex >= 0) { "invalid segment index" }
            return "audio/$sessionId/seg-$segmentIndex.m4a"
        }

        /**
         * Validates that [relativePath] strictly points to a single file inside `audio/<sessionId>/`
         * without path traversal (`..`, `.`, leading `/`, `\`, or subdirectories).
         */
        fun isValidAudioRelativePath(sessionId: String, relativePath: String?): Boolean {
            if (relativePath.isNullOrEmpty() || !isValidId(sessionId)) return false
            if (relativePath.contains('\\') || relativePath.contains('\u0000')) return false
            val prefix = "audio/$sessionId/"
            if (!relativePath.startsWith(prefix)) return false
            val fileName = relativePath.removePrefix(prefix)
            if (fileName.isEmpty() || fileName == "." || fileName == ".." || fileName.contains('/') || fileName.contains("..")) {
                return false
            }
            return true
        }

        /**
         * Parses a session file; unknown fields are ignored. Throws [UnsupportedSessionVersion] for a newer
         * schema and [SessionFormatException] for anything malformed.
         */
        fun fromJson(text: String): SessionRecord {
            val json = try {
                JSONObject(text)
            } catch (e: Exception) {
                throw SessionFormatException("not a JSON object")
            }
            try {
                val version = json.getInt("schema_version")
                if (version > SCHEMA_VERSION) throw UnsupportedSessionVersion(version)
                if (version < 1) throw SessionFormatException("schema_version $version")
                val id = json.getString("id")
                if (!isValidId(id)) throw SessionFormatException("id")
                val segmentArray = json.getJSONArray("segments")
                val segments = (0 until segmentArray.length()).map { index ->
                    val item = segmentArray.getJSONObject(index)
                    SessionSegment(
                        startedAtMs = item.getLong("started_at_ms"),
                        endedAtMs = if (item.isNull("ended_at_ms")) null else item.getLong("ended_at_ms"),
                        targetLanguage = if (item.isNull("target_language")) null else item.getString("target_language"),
                        mode = item.getString("mode"),
                        audioFile = if (item.isNull("audio_file")) null else item.opt("audio_file") as? String,
                        audioDurationMs = if (item.isNull("audio_duration_ms")) null else (item.opt("audio_duration_ms") as? Number)?.toLong(),
                        audioMime = if (item.isNull("audio_mime")) null else item.opt("audio_mime") as? String,
                    )
                }
                val rowArray = json.getJSONArray("rows")
                val rows = (0 until rowArray.length()).map { index ->
                    val item = rowArray.getJSONObject(index)
                    val segment = item.getInt("segment")
                    if (segment !in segments.indices) throw SessionFormatException("row segment $segment")
                    SessionRow(
                        segment = segment,
                        kind = item.getString("kind"),
                        offsetMs = item.getLong("offset_ms"),
                        source = item.getString("source"),
                        translation = item.getString("translation"),
                        targetLanguage = item.opt("target_language") as? String,
                        sourceLanguage = item.opt("source_language") as? String,
                        speaker = item.opt("speaker") as? String,
                        languageSwitch = item.opt("language_switch") as? String,
                    )
                }
                return SessionRecord(
                    id = id,
                    title = json.getString("title"),
                    titleEdited = json.getBoolean("title_edited"),
                    createdAtMs = json.getLong("created_at_ms"),
                    updatedAtMs = json.getLong("updated_at_ms"),
                    segments = segments,
                    rows = rows,
                )
            } catch (e: SessionFormatException) {
                throw e
            } catch (e: UnsupportedSessionVersion) {
                throw e
            } catch (e: Exception) {
                throw SessionFormatException(e.message ?: e.javaClass.simpleName)
            }
        }
    }
}

data class SessionSummary(
    val id: String,
    val title: String,
    val createdAtMs: Long,
    val updatedAtMs: Long,
    val hasAudio: Boolean = false,
    val totalAudioDurationMs: Long = 0L,
)

class SessionFormatException(message: String) : Exception(message)

class UnsupportedSessionVersion(val version: Int) : Exception("schema_version $version")

/** Sidebar groups by the last update, in the device's zone. */
enum class SessionGroup(val label: String) {
    TODAY("今天"),
    YESTERDAY("昨天"),
    WEEK("7 天内"),
    EARLIER("更早");

    companion object {
        fun of(updatedAtMs: Long, nowMs: Long, zone: ZoneId): SessionGroup {
            val day = Instant.ofEpochMilli(updatedAtMs).atZone(zone).toLocalDate()
            val today = Instant.ofEpochMilli(nowMs).atZone(zone).toLocalDate()
            val days = ChronoUnit.DAYS.between(day, today)
            return when {
                days <= 0 -> TODAY
                days == 1L -> YESTERDAY
                days < 7 -> WEEK
                else -> EARLIER
            }
        }
    }
}

/** Text rules shared by titles, exports and file names; they mirror scripts/make_session_export_fixtures.py. */
object SessionText {
    const val NEW_SESSION = "新会话"
    const val AUDIO_SESSION = "录音会话"
    private const val TITLE_PREFIX_CODE_POINTS = 20

    /** CR/LF sequences become one space, then surrounding whitespace is trimmed (Python `str.strip`). */
    fun clean(text: String): String = strip(text.replace("\r\n", " ").replace("\r", " ").replace("\n", " "))

    /** Python's `str.strip()`: Kotlin's `trim()` disagrees on U+0085 (NEL). */
    fun strip(text: String): String {
        var start = 0
        var end = text.length
        while (start < end && isSpace(text[start])) start++
        while (end > start && isSpace(text[end - 1])) end--
        return text.substring(start, end)
    }

    /** Python's `str.isspace` set (all of it lies in the BMP). */
    fun isSpace(c: Char): Boolean = when (c) {
        '\t', '\n', '\u000b', '\u000c', '\r', '\u001c', '\u001d', '\u001e', '\u001f', ' ',
        '\u0085', '\u00a0', '\u1680', '\u2028', '\u2029', '\u202f', '\u205f', '\u3000' -> true
        else -> c in '\u2000'..'\u200a'
    }

    /** The first [count] Unicode code points (a surrogate pair counts once). */
    fun prefix(text: String, count: Int): String =
        if (text.codePointCount(0, text.length) <= count) text else text.substring(0, text.offsetByCodePoints(0, count))

    fun stamp(ms: Long, pattern: String, zone: ZoneId): String =
        DateTimeFormatter.ofPattern(pattern).format(Instant.ofEpochMilli(ms).atZone(zone))

    /** `MM-dd HH:mm` plus the first 20 code points of the first non-empty source text, or 新会话. */
    fun defaultTitle(createdAtMs: Long, rows: List<SessionRow>, zone: ZoneId): String =
        defaultTitle(createdAtMs, rows, zone, hasAudio = false)

    /**
     * `MM-dd HH:mm` plus the first 20 code points of the first non-empty source text; if no source
     * text exists, uses `录音会话` when [hasAudio] is true or `新会话` otherwise.
     */
    fun defaultTitle(createdAtMs: Long, rows: List<SessionRow>, zone: ZoneId, hasAudio: Boolean): String {
        val first = rows.asSequence()
            .filter { it.kind == SessionRow.KIND_TEXT }
            .map { clean(it.source) }
            .firstOrNull { it.isNotEmpty() }
        val fallback = if (hasAudio) AUDIO_SESSION else NEW_SESSION
        return stamp(createdAtMs, "MM-dd HH:mm", zone) + " " + (first?.let { prefix(it, TITLE_PREFIX_CODE_POINTS) } ?: fallback)
    }
}
