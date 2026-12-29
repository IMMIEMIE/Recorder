package com.localrecorder.sessions

import java.io.File
import java.nio.file.AtomicMoveNotSupportedException
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.time.ZoneId

/**
 * Startup crash recovery and orphan cleanup for `sessions/audio/<sessionId>/` (docs/SESSIONS.md #88).
 *
 * Pure JVM orchestration: platform code injects [muxAdtsToM4a] (Android `MediaMuxer`) while JVM
 * unit tests inject a stub using [AdtsParser], so every metadata reconciliation, audio-only session
 * synthesis, and orphan cleanup path is verified offline in `:core:test`.
 */
object SessionAudioRecovery {
    private val AUDIO_NAME = Regex("""seg-(0|[1-9][0-9]*)\.(aac\.part|m4a)""")

    data class RecoveryReport(
        val recoveredSessionIds: Set<String> = emptySet(),
        val cleanedTempFiles: Int = 0,
        val removedOrphanDirs: Int = 0,
    )

    private data class RecoveredSegment(
        val index: Int,
        val relativePath: String,
        val durationMs: Long,
        val lastModifiedMs: Long,
    )

    fun recover(
        store: SessionStore,
        zone: ZoneId = ZoneId.systemDefault(),
        nowMs: () -> Long = { System.currentTimeMillis() },
        isRecording: (String) -> Boolean = { false },
        durationOfM4a: (File) -> Long? = { null },
        muxAdtsToM4a: (partFile: File, tmpM4aFile: File) -> Long?,
    ): RecoveryReport {
        val audioRoot = store.audioRoot
        if (!audioRoot.isDirectory || Files.isSymbolicLink(audioRoot.toPath())) return RecoveryReport()

        val recoveredSessions = LinkedHashSet<String>()
        var cleanedTempFiles = 0
        var removedOrphanDirs = 0

        val children = audioRoot.listFiles().orEmpty().sortedBy { it.name }
        for (dir in children) {
            if (!dir.isDirectory || Files.isSymbolicLink(dir.toPath())) continue
            val sessionId = dir.name
            if (!SessionRecord.isValidId(sessionId)) continue
            if (isRecording(sessionId)) continue
            val existing = store.load(sessionId)
            // Unreadable/newer session data must not be replaced, including its audio.
            if (existing == null && File(store.directory, "$sessionId.json").exists()) continue

            val indices = sortedSetOf<Int>()
            for (file in dir.listFiles().orEmpty()) {
                if (!file.isFile || Files.isSymbolicLink(file.toPath())) continue
                if (file.name.endsWith(".m4a.tmp")) {
                    if (file.delete()) cleanedTempFiles++
                    continue
                }
                val match = AUDIO_NAME.matchEntire(file.name) ?: continue
                val index = match.groupValues[1].toIntOrNull() ?: continue
                // Do not allocate arbitrarily many empty slots from a malformed file name.
                if (index <= (existing?.segments?.size ?: 0) + 10_000) indices += index
            }

            val recovered = ArrayList<RecoveredSegment>()
            var retry = false
            for (index in indices) {
                val part = store.segmentPartFile(sessionId, index)
                val final = store.segmentAudioFile(sessionId, index)
                val tmp = store.segmentTempFile(sessionId, index)
                if (listOf(part, final, tmp).any { Files.isSymbolicLink(it.toPath()) }) continue
                val relativePath = SessionRecord.segmentAudioRelativePath(sessionId, index)
                val current = existing?.segments?.getOrNull(index)
                if (final.isFile && final.length() > 0 && current?.audioFile == relativePath && current.hasAudio) {
                    if (current.endedAtMs == null) {
                        recovered += RecoveredSegment(index, relativePath, current.audioDurationMs!!, final.lastModified())
                    }
                    if (part.delete()) cleanedTempFiles++
                    continue
                }

                // A process can die after atomic rename but before the JSON writer commits.
                val mtime = (if (part.isFile) part else final).lastModified().takeIf { it > 0 } ?: nowMs()
                try {
                    var duration = if (final.isFile && final.length() > 0) durationOfM4a(final) else 0L
                    if ((duration ?: 0L) <= 0L && part.isFile) {
                        // Only discard streams with no complete frame. A low disk or codec failure
                        // must leave the original stream in place for a future launch.
                        if (!hasCompleteFrame(part)) {
                            if (part.delete()) cleanedTempFiles++
                        } else {
                            duration = muxAdtsToM4a(part, tmp)
                            if (duration == null || duration <= 0L || !tmp.isFile || tmp.length() <= 0L) {
                                retry = true
                                continue
                            }
                            moveAtomically(tmp, final)
                        }
                    }
                    if (duration == null) {
                        retry = true
                    } else if (duration > 0L) {
                        recovered += RecoveredSegment(index, relativePath, duration, mtime)
                    }
                } catch (_: Exception) {
                    retry = true
                } finally {
                    tmp.delete()
                }
            }

            if (recovered.isNotEmpty()) {
                val record = if (existing != null) mergeRecoveredIntoExisting(existing, recovered, zone)
                    else createAudioOnlyRecord(sessionId, recovered, zone, nowMs())
                try {
                    store.save(record)
                } catch (_: Exception) {
                    continue
                }
                for (item in recovered) store.segmentPartFile(sessionId, item.index).delete()
                recoveredSessions.add(sessionId)
            } else if (existing == null && !retry) {
                if (deleteRecursivelySafe(dir)) removedOrphanDirs++
            }

            // Remove directory if empty after cleanup.
            if (dir.isDirectory && dir.listFiles().isNullOrEmpty()) {
                dir.delete()
            }
        }

        return RecoveryReport(
            recoveredSessionIds = recoveredSessions,
            cleanedTempFiles = cleanedTempFiles,
            removedOrphanDirs = removedOrphanDirs,
        )
    }

    /** ADTS frame length is a 13-bit unsigned value, including its header. */
    private fun hasCompleteFrame(part: File): Boolean {
        if (part.length() < AdtsParser.ADTS_HEADER_SIZE) return false
        val prefix = ByteArray(minOf(8191L, part.length()).toInt())
        java.io.DataInputStream(part.inputStream()).use { it.readFully(prefix) }
        return AdtsParser.parseHeader(prefix) != null
    }

    private fun mergeRecoveredIntoExisting(
        existing: SessionRecord,
        recovered: List<RecoveredSegment>,
        zone: ZoneId,
    ): SessionRecord {
        val segments = existing.segments.toMutableList()
        val fallbackTarget = segments.lastOrNull()?.targetLanguage
        val fallbackMode = segments.lastOrNull()?.mode ?: SessionRecord.MODE_LIVE_TRANSLATE

        for (item in recovered) {
            while (segments.size <= item.index) {
                val anchorStart = segments.lastOrNull()?.let { it.endedAtMs ?: it.startedAtMs }
                    ?: (item.lastModifiedMs - item.durationMs).coerceAtLeast(0L)
                segments.add(
                    SessionSegment(
                        startedAtMs = anchorStart,
                        endedAtMs = if (segments.size == item.index) null else anchorStart,
                        targetLanguage = fallbackTarget,
                        mode = fallbackMode,
                    ),
                )
            }
            val current = segments[item.index]
            segments[item.index] = current.copy(
                endedAtMs = current.endedAtMs ?: (current.startedAtMs + item.durationMs),
                audioFile = item.relativePath,
                audioDurationMs = item.durationMs,
                audioMime = SessionRecord.AUDIO_MIME_MP4,
            )
        }

        val latestEnd = segments.maxOfOrNull { it.endedAtMs ?: it.startedAtMs } ?: existing.updatedAtMs
        return existing.copy(
            segments = segments,
            updatedAtMs = maxOf(existing.updatedAtMs, latestEnd),
        ).retitled(zone)
    }

    private fun createAudioOnlyRecord(
        sessionId: String,
        recovered: List<RecoveredSegment>,
        zone: ZoneId,
        fallbackNowMs: Long,
    ): SessionRecord {
        val maxIndex = recovered.maxOf { it.index }
        val byIndex = recovered.associateBy { it.index }
        val first = recovered.first()
        val createdAtMs = (first.lastModifiedMs - first.durationMs).coerceAtLeast(0L)
            .takeIf { it > 0L } ?: fallbackNowMs
        val segments = ArrayList<SessionSegment>(maxIndex + 1)
        var cursorMs = createdAtMs
        for (idx in 0..maxIndex) {
            val item = byIndex[idx]
            if (item != null) {
                val started = if (idx == first.index) createdAtMs else maxOf(cursorMs, (item.lastModifiedMs - item.durationMs).coerceAtLeast(0L))
                val ended = started + item.durationMs
                segments.add(
                    SessionSegment(
                        startedAtMs = started,
                        endedAtMs = ended,
                        targetLanguage = null,
                        mode = SessionRecord.MODE_LIVE_TRANSLATE,
                        audioFile = item.relativePath,
                        audioDurationMs = item.durationMs,
                        audioMime = SessionRecord.AUDIO_MIME_MP4,
                    ),
                )
                cursorMs = ended
            } else {
                segments.add(
                    SessionSegment(
                        startedAtMs = cursorMs,
                        endedAtMs = cursorMs,
                        targetLanguage = null,
                        mode = SessionRecord.MODE_LIVE_TRANSLATE,
                    ),
                )
            }
        }
        val updatedAtMs = segments.maxOf { it.endedAtMs ?: it.startedAtMs }
        return SessionRecord(
            id = sessionId,
            title = "",
            titleEdited = false,
            createdAtMs = createdAtMs,
            updatedAtMs = updatedAtMs,
            segments = segments,
            rows = emptyList(),
        ).retitled(zone)
    }

    private fun moveAtomically(source: File, target: File) {
        try {
            Files.move(source.toPath(), target.toPath(), StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING)
        } catch (_: AtomicMoveNotSupportedException) {
            Files.move(source.toPath(), target.toPath(), StandardCopyOption.REPLACE_EXISTING)
        }
    }

    private fun deleteRecursivelySafe(file: File): Boolean {
        if (!file.exists()) return false
        if (Files.isSymbolicLink(file.toPath())) return file.delete()
        if (file.isDirectory) {
            file.listFiles()?.forEach { deleteRecursivelySafe(it) }
        }
        return file.delete()
    }
}
