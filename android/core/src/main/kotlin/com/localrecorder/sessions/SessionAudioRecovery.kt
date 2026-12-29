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
    private val PART_FILE_REGEX = Regex("^seg-([0-9]+)\\.aac\\.part$")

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
        activeRecordingId: String? = null,
        zone: ZoneId = ZoneId.systemDefault(),
        nowMs: () -> Long = { System.currentTimeMillis() },
        muxAdtsToM4a: (partFile: File, tmpM4aFile: File) -> Long?,
    ): RecoveryReport {
        val audioRoot = store.audioRoot
        if (!audioRoot.isDirectory) return RecoveryReport()

        val recoveredSessions = LinkedHashSet<String>()
        var cleanedTempFiles = 0
        var removedOrphanDirs = 0

        val children = audioRoot.listFiles().orEmpty().sortedBy { it.name }
        for (dir in children) {
            if (!dir.isDirectory || Files.isSymbolicLink(dir.toPath())) continue
            val sessionId = dir.name
            if (!SessionRecord.isValidId(sessionId)) continue
            if (sessionId == activeRecordingId) continue

            // 1. Remove any leftover `.m4a.tmp` files from an interrupted mux.
            dir.listFiles().orEmpty().forEach { file ->
                if (file.isFile && file.name.endsWith(".m4a.tmp")) {
                    if (file.delete()) cleanedTempFiles++
                }
            }

            // 2. Recover any leftover `seg-<index>.aac.part` ADTS streams.
            val partFiles = dir.listFiles().orEmpty()
                .mapNotNull { file ->
                    if (!file.isFile) return@mapNotNull null
                    val match = PART_FILE_REGEX.matchEntire(file.name) ?: return@mapNotNull null
                    val segIdx = match.groupValues[1].toIntOrNull() ?: return@mapNotNull null
                    segIdx to file
                }
                .sortedBy { it.first }

            val recoveredSegments = ArrayList<RecoveredSegment>()
            for ((segIndex, partFile) in partFiles) {
                val mtime = partFile.lastModified().takeIf { it > 0L } ?: nowMs()
                val tmpM4a = store.segmentTempFile(sessionId, segIndex)
                val finalM4a = store.segmentAudioFile(sessionId, segIndex)
                val durationMs = try {
                    if (partFile.length() > 0L) muxAdtsToM4a(partFile, tmpM4a) else null
                } catch (_: Exception) {
                    null
                }
                if (durationMs != null && durationMs > 0L && tmpM4a.isFile && tmpM4a.length() > 0L) {
                    moveAtomically(tmpM4a, finalM4a)
                    partFile.delete()
                    recoveredSegments.add(
                        RecoveredSegment(
                            index = segIndex,
                            relativePath = SessionRecord.segmentAudioRelativePath(sessionId, segIndex),
                            durationMs = durationMs,
                            lastModifiedMs = mtime,
                        ),
                    )
                } else {
                    if (tmpM4a.exists()) tmpM4a.delete()
                    if (partFile.delete()) cleanedTempFiles++
                }
            }

            // 3. Reconcile recovered audio with `<sessionId>.json` or clean orphan directories.
            val jsonFile = File(store.directory, "$sessionId.json")
            val jsonExists = jsonFile.isFile
            val existingRecord = if (jsonExists) store.load(sessionId) else null

            when {
                existingRecord != null && recoveredSegments.isNotEmpty() -> {
                    val updated = mergeRecoveredIntoExisting(existingRecord, recoveredSegments, zone)
                    store.save(updated)
                    recoveredSessions.add(sessionId)
                }
                !jsonExists && recoveredSegments.isNotEmpty() -> {
                    val created = createAudioOnlyRecord(sessionId, recoveredSegments, zone, nowMs())
                    store.save(created)
                    recoveredSessions.add(sessionId)
                }
                !jsonExists && recoveredSegments.isEmpty() -> {
                    // Orphan directory with no matching session JSON and no recoverable audio.
                    if (deleteRecursivelySafe(dir)) removedOrphanDirs++
                }
                // If jsonExists && existingRecord == null (corrupt or newer schema_version), leave untouched.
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
