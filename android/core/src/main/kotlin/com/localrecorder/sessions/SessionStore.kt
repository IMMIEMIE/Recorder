package com.localrecorder.sessions

import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.nio.file.AtomicMoveNotSupportedException
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.time.ZoneId

/**
 * One JSON file per session (`<id>.json`) in [directory], plus optional local raw audio files under
 * `audio/<id>/seg-<index>.m4a`. Writes are atomic (temporary file, fsync, rename). Unreadable,
 * corrupt or newer-schema files are skipped, never deleted by reads. Not thread-safe: the app
 * calls it from one I/O thread.
 */
class SessionStore(val directory: File) {
    /** Test hook: runs after the temporary file is written, before it replaces the session file. */
    internal var beforeCommit: ((File) -> Unit)? = null
    internal var beforeDelete: ((File) -> Unit)? = null

    val audioRoot: File get() = File(directory, AUDIO_DIR_NAME)

    fun audioDirectory(id: String): File {
        require(SessionRecord.isValidId(id)) { "invalid session id" }
        return File(audioRoot, id)
    }

    fun segmentAudioFile(id: String, segmentIndex: Int): File {
        require(segmentIndex >= 0) { "invalid segment index" }
        return File(audioDirectory(id), "seg-$segmentIndex.m4a")
    }

    fun segmentPartFile(id: String, segmentIndex: Int): File {
        require(segmentIndex >= 0) { "invalid segment index" }
        return File(audioDirectory(id), "seg-$segmentIndex.aac.part")
    }

    fun segmentTempFile(id: String, segmentIndex: Int): File {
        require(segmentIndex >= 0) { "invalid segment index" }
        return File(audioDirectory(id), "seg-$segmentIndex.m4a.tmp")
    }

    /**
     * Resolves a segment's `audio_file` relative path strictly within `sessions/audio/<id>/`.
     * Rejects path traversal (`..`, absolute paths, wrong session ID, or nested directories).
     */
    fun resolveAudioFile(id: String, relativePath: String?): File? {
        if (!SessionRecord.isValidAudioRelativePath(id, relativePath)) return null
        val expectedDir = audioDirectory(id).toPath().toAbsolutePath().normalize()
        val candidate = directory.toPath().toAbsolutePath().resolve(relativePath!!).normalize()
        if (!candidate.startsWith(expectedDir) || candidate.parent != expectedDir) return null
        if (Files.isSymbolicLink(audioRoot.toPath()) || Files.isSymbolicLink(expectedDir) || Files.isSymbolicLink(candidate)) return null
        return candidate.toFile()
    }

    /** Valid sessions, most recently updated first. */
    fun list(): List<SessionRecord> =
        sessionFiles(directory.listFiles().orEmpty()).mapNotNull { read(it) }.sortedWith(compareByDescending<SessionRecord> { it.updatedAtMs }.thenBy { it.id })

    fun load(id: String): SessionRecord? = if (SessionRecord.isValidId(id)) read(fileFor(id)) else null

    fun save(record: SessionRecord) {
        require(SessionRecord.isValidId(record.id)) { "invalid session id" }
        if (!directory.isDirectory && !directory.mkdirs() && !directory.isDirectory) throw IOException("无法创建会话目录")
        val bytes = record.toJson().toByteArray(Charsets.UTF_8)
        val temporary = File.createTempFile(".${record.id}.", ".tmp", directory)
        try {
            FileOutputStream(temporary).use { out ->
                out.write(bytes)
                out.fd.sync()
            }
            beforeCommit?.invoke(temporary)
            val target = fileFor(record.id).toPath()
            try {
                Files.move(temporary.toPath(), target, StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING)
            } catch (_: AtomicMoveNotSupportedException) {
                Files.move(temporary.toPath(), target, StandardCopyOption.REPLACE_EXISTING)
            }
        } finally {
            temporary.delete()
        }
    }

    /** A blank title restores the automatic one. Returns the saved record, or null when it cannot be read. */
    fun rename(id: String, title: String, zone: ZoneId): SessionRecord? {
        val record = load(id) ?: return null
        return renamed(record, title, zone).also(::save)
    }

    fun delete(id: String): Boolean {
        if (!SessionRecord.isValidId(id)) return false
        // Recovery treats unreferenced AAC/M4A as a recording that crashed before its
        // first JSON commit. Never remove the JSON while any recoverable files remain.
        if (Files.isSymbolicLink(audioRoot.toPath())) throw IOException("Invalid recording directory")
        val audioDeleted = deleteRecursivelySafe(audioDirectory(id))
        return deleteFile(fileFor(id)) || audioDeleted
    }

    /** Removes every file in the directory (including unreadable ones) and the entire `audio/` subtree. */
    fun deleteAll() {
        deleteRecursivelySafe(audioRoot)
        for (file in children(directory)) {
            if (file.isFile || Files.isSymbolicLink(file.toPath())) deleteFile(file)
        }
    }

    /** Total bytes occupied by local raw audio files under `audio/`. */
    fun totalAudioBytes(): Long = directoryBytesSafe(audioRoot)

    /**
     * Deletes every audio file under `audio/`, strips audio metadata from all readable saved
     * sessions, and deletes any session that becomes completely empty (audio-only sessions with
     * no text rows). Returns the IDs of removed empty sessions.
     */
    fun clearAllAudio(zone: ZoneId = ZoneId.systemDefault()): List<String> {
        deleteRecursivelySafe(audioRoot)
        val removed = ArrayList<String>()
        for (file in sessionFiles(children(directory))) {
            val record = read(file) ?: continue
            val hadAudioFields = record.segments.any {
                it.audioFile != null || it.audioDurationMs != null || it.audioMime != null
            }
            if (!hadAudioFields) continue
            val stripped = record.copy(segments = record.segments.map { it.withoutAudio() })
            if (!stripped.hasContent) {
                deleteFile(file)
                removed.add(record.id)
            } else {
                save(stripped.retitled(zone))
            }
        }
        return removed
    }

    private fun fileFor(id: String) = File(directory, "$id.json")

    private fun sessionFiles(files: Array<out File>): List<File> = files
        .filter { it.isFile && it.name.endsWith(".json") && SessionRecord.isValidId(it.name.removeSuffix(".json")) }

    private fun read(file: File): SessionRecord? {
        val record = try {
            SessionRecord.fromJson(file.readText(Charsets.UTF_8))
        } catch (_: Exception) {
            return null
        }
        // The ID is also the file name; a mismatch would make delete and save target another file.
        return record.takeIf { file.name == "${it.id}.json" }
    }

    private fun directoryBytesSafe(root: File): Long {
        if (!root.exists() || Files.isSymbolicLink(root.toPath())) return 0L
        if (root.isFile) return root.length().coerceAtLeast(0L)
        if (!root.isDirectory) return 0L
        var sum = 0L
        root.listFiles()?.forEach { child ->
            sum += directoryBytesSafe(child)
        }
        return sum
    }

    private fun children(folder: File): Array<File> {
        if (Files.notExists(folder.toPath())) return emptyArray()
        return folder.listFiles() ?: throw IOException("Cannot list session files")
    }

    private fun deleteFile(file: File): Boolean {
        beforeDelete?.invoke(file)
        return Files.deleteIfExists(file.toPath())
    }

    private fun deleteRecursivelySafe(file: File): Boolean {
        if (!Files.isSymbolicLink(file.toPath()) && file.isDirectory) {
            children(file).forEach { deleteRecursivelySafe(it) }
        }
        return deleteFile(file)
    }

    companion object {
        const val AUDIO_DIR_NAME = "audio"

        fun renamed(record: SessionRecord, title: String, zone: ZoneId): SessionRecord {
            val trimmed = SessionText.clean(title)
            return if (trimmed.isEmpty()) record.copy(titleEdited = false).retitled(zone)
            else record.copy(title = trimmed, titleEdited = true)
        }
    }
}
