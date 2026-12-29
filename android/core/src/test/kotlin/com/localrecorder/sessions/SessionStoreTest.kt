package com.localrecorder.sessions

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.io.IOException
import java.time.ZoneId

class SessionStoreTest {
    @get:Rule
    val folder = TemporaryFolder()

    private val zone = ZoneId.of("Asia/Shanghai")

    private fun record(id: String, updated: Long, title: String = "标题", edited: Boolean = true) = SessionRecord(
        id = id,
        title = title,
        titleEdited = edited,
        createdAtMs = 1_795_413_900_000,
        updatedAtMs = updated,
        segments = listOf(SessionSegment(1_795_413_900_000, null, "zh")),
        rows = listOf(
            SessionRow(0, SessionRow.KIND_TEXT, 1200, "Hello\nthere \"quoted\" \\ /", "你好"),
            SessionRow(0, SessionRow.KIND_BREAK, 1500),
        ),
    )

    private val a = "aaaaaaaa-0000-4000-8000-000000000001"
    private val b = "bbbbbbbb-0000-4000-8000-000000000002"

    @Test
    fun roundTripListRenameDelete() {
        val dir = File(folder.root, "sessions")
        val store = SessionStore(dir)
        assertTrue("a missing directory lists as empty", store.list().isEmpty())
        store.save(record(a, 10))
        store.save(record(b, 20))
        assertEquals(record(a, 10), store.load(a))
        assertEquals(listOf(b, a), store.list().map { it.id })
        assertEquals("files are named by ID", setOf("$a.json", "$b.json"), dir.list()!!.toSet())

        val renamed = store.rename(a, "  新标题\n", zone)!!
        assertEquals("新标题", renamed.title)
        assertTrue(renamed.titleEdited)
        assertEquals("renaming does not move a session in the list", 10L, renamed.updatedAtMs)
        val automatic = store.rename(a, "   ", zone)!!
        assertFalse(automatic.titleEdited)
        assertEquals("11-23 14:05 Hello there \"quoted\"", automatic.title)
        assertEquals(automatic, store.load(a))

        assertTrue(store.delete(a))
        assertNull(store.load(a))
        assertFalse(store.delete(a))
        assertNull("IDs never become paths", store.load("../$b"))
        assertFalse(store.delete("../$b"))
        store.deleteAll()
        assertTrue(store.list().isEmpty())
        assertEquals(0, dir.list()!!.size)
    }

    @Test
    fun skipsCorruptAndNewerFilesWithoutDeletingThem() {
        val dir = folder.newFolder("sessions")
        val store = SessionStore(dir)
        store.save(record(a, 10))
        val c = "cccccccc-0000-4000-8000-000000000003"
        val d = "dddddddd-0000-4000-8000-000000000004"
        val e = "eeeeeeee-0000-4000-8000-000000000005"
        File(dir, "$b.json").writeText("{\"schema_version\": 1, \"id\": \"$b\", \"title\": ")
        File(dir, "$c.json").writeText(record(c, 30).toJson().replace("\"schema_version\":1", "\"schema_version\":2"))
        File(dir, "$d.json").writeText(record(a, 40).toJson()) // the ID does not match the file name
        File(dir, "$e.json").writeText(record(e, 50).toJson().replace("\"segment\":0", "\"segment\":3"))
        File(dir, "notes.txt").writeText("x")
        assertEquals(listOf(a), store.list().map { it.id })
        assertNull(store.load(b))
        assertNull(store.load(c))
        assertNull(store.load(e))
        assertTrue(File(dir, "$b.json").exists() && File(dir, "$c.json").exists())
        try {
            SessionRecord.fromJson(record(c, 30).toJson().replace("\"schema_version\":1", "\"schema_version\":2"))
            fail()
        } catch (expected: UnsupportedSessionVersion) {
            assertEquals(2, expected.version)
        }
    }

    @Test
    fun writesAreAtomic() {
        val dir = folder.newFolder("sessions")
        val store = SessionStore(dir)
        val original = record(a, 10)
        store.save(original)
        store.beforeCommit = { temporary ->
            assertTrue(temporary.parentFile == dir && temporary.name.endsWith(".tmp"))
            assertEquals("the target is untouched until the rename", original, store.load(a))
            throw IOException("disk full")
        }
        try {
            store.save(record(a, 20, title = "新"))
            fail()
        } catch (_: IOException) {
        }
        assertEquals(original, store.load(a))
        assertEquals("no temporary file is left behind", listOf("$a.json"), dir.list()!!.toList())
        store.beforeCommit = null
        store.save(record(a, 20, title = "新"))
        assertEquals("新", store.load(a)!!.title)
        assertEquals(listOf("$a.json"), dir.list()!!.toList())
    }

    @Test
    fun audioPathsPreventTraversalAndSyncDeletesWithSessions() {
        val dir = folder.newFolder("sessions_audio")
        val store = SessionStore(dir)

        val validRel = SessionRecord.segmentAudioRelativePath(a, 0)
        assertEquals("audio/$a/seg-0.m4a", validRel)
        val resolved = store.resolveAudioFile(a, validRel)
        assertEquals(store.segmentAudioFile(a, 0).canonicalPath, resolved!!.canonicalPath)

        // Path traversal and mismatched session IDs must be rejected.
        assertNull(store.resolveAudioFile(a, "audio/$a/../$b/seg-0.m4a"))
        assertNull(store.resolveAudioFile(a, "audio/$b/seg-0.m4a"))
        assertNull(store.resolveAudioFile(a, "../$a.json"))
        assertNull(store.resolveAudioFile(a, "/etc/passwd"))
        assertNull(store.resolveAudioFile(a, "audio/$a/sub/seg-0.m4a"))
        assertNull(store.resolveAudioFile(a, "audio/$a/.."))
        assertNull(store.resolveAudioFile(a, "audio/$a\\seg-0.m4a"))
        assertNull(store.resolveAudioFile("../$a", validRel))
        assertNull(store.resolveAudioFile(a, "audio/$a/seg-0.aac.part"))
        assertNull(store.resolveAudioFile(a, "audio/$a/seg-00.m4a"))
        store.audioDirectory(a).mkdirs()
        val link = store.segmentAudioFile(a, 0).toPath()
        java.nio.file.Files.createSymbolicLink(link, folder.newFile("outside").toPath())
        assertNull(store.resolveAudioFile(a, validRel))
        java.nio.file.Files.delete(link)

        store.save(record(a, 10))
        store.save(record(b, 20))
        store.audioDirectory(a).mkdirs()
        store.audioDirectory(b).mkdirs()
        store.segmentAudioFile(a, 0).writeBytes(ByteArray(100))
        store.segmentAudioFile(b, 0).writeBytes(ByteArray(250))
        assertEquals(350L, store.totalAudioBytes())

        assertTrue(store.delete(a))
        assertFalse(store.audioDirectory(a).exists())
        assertEquals(250L, store.totalAudioBytes())

        store.deleteAll()
        assertFalse(store.audioRoot.exists())
        assertEquals(0L, store.totalAudioBytes())
        assertEquals(0, dir.list()!!.size)
    }

    @Test
    fun clearAllAudioStripsAudioAndRemovesEmptyAudioOnlySessions() {
        val dir = folder.newFolder("sessions_clear_audio")
        val store = SessionStore(dir)
        val c = "cccccccc-0000-4000-8000-000000000003"

        val textAndAudio = SessionRecord(
            id = a,
            title = "11-23 14:05 Hello there",
            titleEdited = false,
            createdAtMs = 1_795_413_900_000,
            updatedAtMs = 100,
            segments = listOf(
                SessionSegment(
                    startedAtMs = 1_795_413_900_000,
                    endedAtMs = 1_795_413_910_000,
                    targetLanguage = "zh",
                    audioFile = SessionRecord.segmentAudioRelativePath(a, 0),
                    audioDurationMs = 10_000L,
                    audioMime = SessionRecord.AUDIO_MIME_MP4,
                ),
            ),
            rows = listOf(SessionRow(0, SessionRow.KIND_TEXT, 500, "Hello there", "你好")),
        )
        val audioOnly = SessionRecord(
            id = b,
            title = "11-23 14:05 录音会话",
            titleEdited = false,
            createdAtMs = 1_795_413_900_000,
            updatedAtMs = 200,
            segments = listOf(
                SessionSegment(
                    startedAtMs = 1_795_413_900_000,
                    endedAtMs = 1_795_413_920_000,
                    targetLanguage = "zh",
                    audioFile = SessionRecord.segmentAudioRelativePath(b, 0),
                    audioDurationMs = 20_000L,
                    audioMime = SessionRecord.AUDIO_MIME_MP4,
                ),
            ),
            rows = emptyList(),
        )
        val translationOnlyWithAudio = SessionRecord(
            id = c,
            title = "11-23 14:05 录音会话",
            titleEdited = false,
            createdAtMs = 1_795_413_900_000,
            updatedAtMs = 300,
            segments = listOf(
                SessionSegment(
                    startedAtMs = 1_795_413_900_000,
                    endedAtMs = 1_795_413_905_000,
                    targetLanguage = "zh",
                    audioFile = SessionRecord.segmentAudioRelativePath(c, 0),
                    audioDurationMs = 5_000L,
                    audioMime = SessionRecord.AUDIO_MIME_MP4,
                ),
            ),
            rows = listOf(SessionRow(0, SessionRow.KIND_TEXT, 200, "", "只有译文")),
        )

        store.save(textAndAudio)
        store.save(audioOnly)
        store.save(translationOnlyWithAudio)
        store.audioDirectory(a).mkdirs()
        store.audioDirectory(b).mkdirs()
        store.audioDirectory(c).mkdirs()
        store.segmentAudioFile(a, 0).writeBytes(ByteArray(400))
        store.segmentAudioFile(b, 0).writeBytes(ByteArray(600))
        store.segmentAudioFile(c, 0).writeBytes(ByteArray(200))
        assertEquals(1200L, store.totalAudioBytes())

        val removed = store.clearAllAudio(zone)
        assertEquals(listOf(b), removed)
        assertEquals(0L, store.totalAudioBytes())
        assertFalse(store.audioRoot.exists())
        assertNull("audio-only session removed", store.load(b))

        val loadedA = store.load(a)!!
        assertFalse(loadedA.hasAudio)
        assertTrue(loadedA.hasContent)
        assertEquals(1, loadedA.rows.size)
        assertNull(loadedA.segments.single().audioFile)
        assertNull(loadedA.segments.single().audioDurationMs)
        assertNull(loadedA.segments.single().audioMime)
        assertEquals("11-23 14:05 Hello there", loadedA.title)

        val loadedC = store.load(c)!!
        assertFalse(loadedC.hasAudio)
        assertTrue(loadedC.hasContent)
        assertEquals("11-23 14:05 新会话", loadedC.title)
    }

    @Test
    fun failedAudioDeletionKeepsTheSessionAndIsRetryable() {
        for (all in listOf(false, true)) {
            val store = SessionStore(folder.newFolder("delete-$all"))
            val rec = record(a, 1234)
            store.save(rec)
            val audio = store.segmentAudioFile(a, 0)
            audio.parentFile!!.mkdirs()
            audio.writeBytes(byteArrayOf(1))
            store.beforeDelete = { if (it == audio) throw IOException("busy") }
            fun remove() { if (all) store.deleteAll() else store.delete(a) }
            assertTrue(runCatching { remove() }.isFailure)
            assertEquals(rec, store.load(a))
            assertTrue(audio.isFile)
            store.beforeDelete = { file ->
                if (file.extension == "json") assertFalse(audio.exists())
            }
            remove()
            assertNull(store.load(a))
            assertFalse(audio.exists())
        }
    }

    @Test
    fun clearingAudioRetriesMetadataEvenWhenNoBytesRemain() {
        val store = SessionStore(folder.newFolder("retry-clear"))
        val audio = store.segmentAudioFile(a, 0)
        audio.parentFile!!.mkdirs()
        audio.writeBytes(ByteArray(100))
        val original = record(a, 1234)
        val segment = original.segments.single().copy(
            audioFile = "audio/$a/seg-0.m4a", audioDurationMs = 500, audioMime = "audio/mp4")
        store.save(original.copy(segments = listOf(segment)))
        store.beforeCommit = { throw IOException("busy") }
        assertTrue(runCatching { store.clearAllAudio() }.isFailure)
        assertEquals(0L, store.totalAudioBytes())
        assertTrue(store.list().single().summary.hasAudio)
        store.beforeCommit = null
        store.clearAllAudio()
        assertEquals(original, store.load(a))
    }
}
