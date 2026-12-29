package com.localrecorder.sessions

import com.localrecorder.live.Cancellable
import com.localrecorder.live.SessionSnapshot
import com.localrecorder.live.SessionState
import com.localrecorder.live.SubtitleRow
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.time.ZoneId

class SessionAudioCoreTest {
    @get:Rule
    val folder = TemporaryFolder()

    private val zone = ZoneId.of("Asia/Shanghai")
    private val idA = "11111111-0000-4000-8000-000000000001"
    private val idB = "22222222-0000-4000-8000-000000000002"
    private val idC = "33333333-0000-4000-8000-000000000003"
    private val idD = "44444444-0000-4000-8000-000000000004"

    @Test
    fun segmentAudioSchemaRoundTripsAndStaysBackwardCompatible() {
        val withAudio = SessionRecord(
            id = idA,
            title = "11-23 14:05 录音会话",
            titleEdited = false,
            createdAtMs = 1_795_413_900_000,
            updatedAtMs = 1_795_413_912_000,
            segments = listOf(
                SessionSegment(
                    startedAtMs = 1_795_413_900_000,
                    endedAtMs = 1_795_413_905_000,
                    targetLanguage = "zh",
                    audioFile = "audio/$idA/seg-0.m4a",
                    audioDurationMs = 5_000L,
                    audioMime = SessionRecord.AUDIO_MIME_MP4,
                ),
                SessionSegment(
                    startedAtMs = 1_795_413_906_000,
                    endedAtMs = 1_795_413_912_000,
                    targetLanguage = "en",
                ),
            ),
            rows = emptyList(),
        )
        assertTrue(withAudio.hasAudio)
        assertTrue(withAudio.hasContent)
        assertEquals(5_000L, withAudio.totalAudioDurationMs)
        assertTrue(withAudio.summary.hasAudio)
        assertEquals(5_000L, withAudio.summary.totalAudioDurationMs)

        val json = withAudio.toJson()
        assertTrue(json.contains("\"audio_file\":\"audio/$idA/seg-0.m4a\""))
        assertTrue(json.contains("\"audio_duration_ms\":5000"))
        assertTrue(json.contains("\"audio_mime\":\"audio/mp4\""))
        assertEquals(withAudio, SessionRecord.fromJson(json))

        // Explicit JSON null optional fields and unknown fields are tolerated.
        val explicitNullJson = """
            {
              "schema_version": 1,
              "id": "$idA",
              "title": "Old",
              "title_edited": true,
              "created_at_ms": 1000,
              "updated_at_ms": 2000,
              "segments": [{
                "started_at_ms": 1000,
                "ended_at_ms": 2000,
                "target_language": null,
                "mode": "live_translate",
                "audio_file": null,
                "audio_duration_ms": null,
                "audio_mime": null,
                "unknown_seg_field": 123
              }],
              "rows": []
            }
        """.trimIndent()
        val parsed = SessionRecord.fromJson(explicitNullJson)
        assertFalse(parsed.hasAudio)
        assertFalse(parsed.hasContent)
        assertEquals(0L, parsed.totalAudioDurationMs)
        assertNull(parsed.segments.single().audioFile)
    }

    @Test
    fun adtsHeaderBuilderAndParserHandleCompleteAndTruncatedCrashStreams() {
        // 16 kHz mono AAC-LC AudioSpecificConfig = 0x14 0x08
        assertArrayEquals(byteArrayOf(0x14, 0x08), AdtsParser.buildAudioSpecificConfig())

        val stream = ByteArrayOutputStream()
        val payloads = listOf(byteArrayOf(1, 2, 3, 4, 5), ByteArray(384) { (it % 251).toByte() }, byteArrayOf(9, 8, 7))
        for (payload in payloads) {
            stream.write(AdtsParser.buildAdtsHeader(payload.size))
            stream.write(payload)
        }
        val validBytes = stream.toByteArray()

        val parsedFrames = AdtsParser.parseFrames(validBytes)
        assertEquals(3, parsedFrames.size)
        parsedFrames.forEachIndexed { idx, frame ->
            assertEquals(AdtsParser.SAMPLE_RATE, frame.sampleRate)
            assertEquals(AdtsParser.CHANNEL_CONFIG_MONO, frame.channelConfig)
            assertEquals(AdtsParser.PROFILE_AAC_LC, frame.profileObjectType)
            assertEquals(payloads[idx].size, frame.payloadLength)
            assertArrayEquals(
                payloads[idx],
                validBytes.copyOfRange(frame.payloadOffset, frame.payloadOffset + frame.payloadLength),
            )
        }

        // Streamed parsing reports exact PTS (64,000 us per frame at 16 kHz) and duration (192 ms for 3 frames).
        val ptsList = ArrayList<Long>()
        val summary = AdtsParser.streamFrames(ByteArrayInputStream(validBytes)) { _, _, _, ptsUs ->
            ptsList.add(ptsUs)
        }
        assertEquals(3L, summary.frameCount)
        assertEquals(192L, summary.durationMs)
        assertFalse(summary.truncatedTail)
        assertEquals(listOf(0L, 64_000L, 128_000L), ptsList)

        // Simulate SIGKILL truncating the 3rd frame mid-payload: first 2 frames still recover cleanly.
        val truncatedBytes = validBytes.copyOf(validBytes.size - 2)
        val recoveredPayloads = ArrayList<ByteArray>()
        val truncatedSummary = AdtsParser.streamFrames(ByteArrayInputStream(truncatedBytes)) { _, _, payload, _ ->
            recoveredPayloads.add(payload)
        }
        assertEquals(2L, truncatedSummary.frameCount)
        assertEquals(128L, truncatedSummary.durationMs)
        assertTrue(truncatedSummary.truncatedTail)
        assertArrayEquals(payloads[0], recoveredPayloads[0])
        assertArrayEquals(payloads[1], recoveredPayloads[1])

        // Garbage bytes produce 0 frames safely.
        val garbage = AdtsParser.streamFrames(ByteArrayInputStream(byteArrayOf(0x00, 0x11, 0x22, 0x33)))
        assertEquals(0L, garbage.frameCount)
        assertEquals(0L, garbage.durationMs)
        assertTrue(garbage.truncatedTail)
    }

    @Test
    fun timelineMapsMultiSegmentSeekingAndSubtitleOffsets() {
        val record = SessionRecord(
            id = idA,
            title = "Multi-seg",
            titleEdited = true,
            createdAtMs = 1_000L,
            updatedAtMs = 50_000L,
            segments = listOf(
                SessionSegment(1_000L, 11_000L, "zh", audioFile = "audio/$idA/seg-0.m4a", audioDurationMs = 10_000L, audioMime = SessionRecord.AUDIO_MIME_MP4),
                SessionSegment(20_000L, 25_000L, "zh"), // Segment 1 had audio disabled.
                SessionSegment(30_000L, 45_000L, "en", audioFile = "audio/$idA/seg-2.m4a", audioDurationMs = 15_000L, audioMime = SessionRecord.AUDIO_MIME_MP4),
                SessionSegment(46_000L, 49_000L, "en", audioFile = "../escape.m4a", audioDurationMs = 3_000L, audioMime = SessionRecord.AUDIO_MIME_MP4), // Unsafe path ignored.
            ),
            rows = listOf(
                SessionRow(0, SessionRow.KIND_TEXT, 2_500L, "seg0 line", "段0"),
                SessionRow(0, SessionRow.KIND_BREAK, 5_000L),
                SessionRow(1, SessionRow.KIND_TEXT, 1_000L, "seg1 no audio", "无录音"),
                SessionRow(2, SessionRow.KIND_TEXT, 4_000L, "seg2 line", "段2"),
                SessionRow(2, SessionRow.KIND_TEXT, 99_000L, "overrun offset", "越界"),
                SessionRow(2, SessionRow.KIND_TEXT, -500L, "negative offset", "负值"),
            ),
        )

        val timeline = SessionAudioTimeline.from(record)
        assertEquals(2, timeline.tracks.size)
        assertEquals(25_000L, timeline.totalDurationMs)

        // Subtitle click-to-seek mappings
        assertEquals(2_500L, timeline.rowSeekPositionMs(record, "r:0"))
        assertNull("break row is not seekable", timeline.rowSeekPositionMs(record, "r:1"))
        assertNull("segment without audio is not seekable", timeline.rowSeekPositionMs(record, "r:2"))
        assertEquals(14_000L, timeline.rowSeekPositionMs(record, "r:3"))
        assertEquals(25_000L, timeline.rowSeekPositionMs(record, "r:4")) // clamped to seg2 duration
        assertEquals(10_000L, timeline.rowSeekPositionMs(record, "r:5")) // clamped to 0 in seg2

        // Global seek resolution across segment boundary
        val p0 = timeline.resolveGlobalPosition(9_999L)!!
        assertEquals(0, p0.trackIndex)
        assertEquals(0, p0.segmentIndex)
        assertEquals(9_999L, p0.positionInSegmentMs)

        val p1 = timeline.resolveGlobalPosition(10_000L)!!
        assertEquals(1, p1.trackIndex)
        assertEquals(2, p1.segmentIndex)
        assertEquals(0L, p1.positionInSegmentMs)

        val pEnd = timeline.resolveGlobalPosition(999_999L)!!
        assertEquals(1, pEnd.trackIndex)
        assertEquals(15_000L, pEnd.positionInSegmentMs)
        assertEquals(25_000L, pEnd.globalPositionMs)

        // Speed cycle and formatting helpers
        assertEquals(1.25f, SessionAudioTimeline.nextSpeed(1.0f))
        assertEquals(0.75f, SessionAudioTimeline.nextSpeed(2.0f))
        assertEquals("00:05", SessionAudioTimeline.formatDuration(5_200L))
        assertEquals("1:01:05", SessionAudioTimeline.formatDuration(3_665_000L))
        assertEquals("0 B", SessionAudioTimeline.formatStorageSize(0L))
        assertEquals("1.5 KB", SessionAudioTimeline.formatStorageSize(1536L))
        assertEquals("2.0 MB", SessionAudioTimeline.formatStorageSize(2L * 1024L * 1024L))
    }

    @Test
    fun crashRecoveryReconcilesExistingCreatesAudioOnlyAndCleansOrphans() {
        val dir = folder.newFolder("recovery_sessions")
        val store = SessionStore(dir)

        // Helper: write N valid ADTS frames to a `.aac.part` file.
        fun writeAdtsPart(file: File, frames: Int, mtimeMs: Long) {
            file.parentFile!!.mkdirs()
            val out = ByteArrayOutputStream()
            repeat(frames) {
                val payload = ByteArray(32) { (it + 1).toByte() }
                out.write(AdtsParser.buildAdtsHeader(payload.size))
                out.write(payload)
            }
            file.writeBytes(out.toByteArray())
            file.setLastModified(mtimeMs)
        }

        // Case 1 (idA): Existing session whose segment 0 crashed (endedAtMs = null) + leftover `.m4a.tmp`.
        val existing = SessionRecord(
            id = idA,
            title = "11-23 14:05 Crash test",
            titleEdited = false,
            createdAtMs = 1_795_413_900_000,
            updatedAtMs = 1_795_413_901_000,
            segments = listOf(SessionSegment(1_795_413_900_000, null, "zh")),
            rows = listOf(SessionRow(0, SessionRow.KIND_TEXT, 500, "Crash test", "崩溃测试")),
        )
        store.save(existing)
        writeAdtsPart(store.segmentPartFile(idA, 0), frames = 50, mtimeMs = 1_795_413_903_200) // 50 * 64 ms = 3200 ms
        store.segmentTempFile(idA, 0).writeBytes(byteArrayOf(1, 2, 3))

        // Case 2 (idB): Crash before first JSON save (no idB.json), valid seg-0.aac.part -> creates audio-only session.
        writeAdtsPart(store.segmentPartFile(idB, 0), frames = 100, mtimeMs = 1_795_413_906_400) // 6400 ms

        // Case 3 (idC): Orphan directory with corrupt/empty part and no JSON -> deleted.
        store.segmentPartFile(idC, 0).apply {
            parentFile!!.mkdirs()
            writeBytes(byteArrayOf(0x00, 0x01, 0x02))
        }

        // Case 4 (idD): Currently active recording session -> skipped untouched!
        writeAdtsPart(store.segmentPartFile(idD, 0), frames = 10, mtimeMs = 1_795_413_910_000)

        // JVM stub muxer using AdtsParser to validate ADTS bytes and emit a fake M4A file.
        val stubMuxer: (File, File) -> Long? = { part, tmp ->
            val summary = part.inputStream().use { AdtsParser.streamFrames(it) }
            if (summary.frameCount > 0L) {
                tmp.writeBytes("ftypM4A ".toByteArray())
                summary.durationMs
            } else null
        }

        val report = SessionAudioRecovery.recover(
            store = store,
            isRecording = { it == idD },
            zone = zone,
            nowMs = { 1_795_414_000_000 },
            muxAdtsToM4a = stubMuxer,
        )

        assertEquals(setOf(idA, idB), report.recoveredSessionIds)
        assertEquals(1, report.removedOrphanDirs)

        // Verify idA
        val recoveredA = store.load(idA)!!
        assertTrue(store.segmentAudioFile(idA, 0).isFile)
        assertFalse(store.segmentPartFile(idA, 0).exists())
        assertFalse(store.segmentTempFile(idA, 0).exists())
        val segA = recoveredA.segments.single()
        assertEquals("audio/$idA/seg-0.m4a", segA.audioFile)
        assertEquals(3_200L, segA.audioDurationMs)
        assertEquals(SessionRecord.AUDIO_MIME_MP4, segA.audioMime)
        assertEquals(1_795_413_900_000L + 3_200L, segA.endedAtMs)

        // Verify idB (synthesized audio-only session)
        val recoveredB = store.load(idB)!!
        assertTrue(store.segmentAudioFile(idB, 0).isFile)
        assertFalse(store.segmentPartFile(idB, 0).exists())
        assertTrue(recoveredB.hasAudio)
        assertTrue(recoveredB.hasContent)
        assertTrue(recoveredB.rows.isEmpty())
        assertEquals("11-23 14:05 录音会话", recoveredB.title)
        assertEquals(6_400L, recoveredB.segments.single().audioDurationMs)

        // Verify idC (orphan cleaned)
        assertFalse(store.audioDirectory(idC).exists())
        assertNull(store.load(idC))

        // Verify idD (active recording skipped)
        assertTrue(store.segmentPartFile(idD, 0).isFile)
        assertFalse(store.segmentAudioFile(idD, 0).exists())
    }

    @Test
    fun recorderPreservesAudioOnlyNewAndResumedSessions() {
        var now = 1_795_413_900_000L
        val saved = ArrayList<SessionRecord>()
        val ended = ArrayList<Pair<String, SessionRecord?>>()
        val recorder = SessionRecorder({ now }, { _, _ -> Cancellable {} }, zone, object : SessionRecorder.Sink {
            override fun save(record: SessionRecord) { saved.add(record) }
            override fun ended(id: String, record: SessionRecord?) { ended.add(id to record) }
        })

        // 1. New session with NO text rows (e.g. network failure) but valid raw audio -> preserved!
        recorder.begin(null, idA, "zh")
        recorder.observe(SessionSnapshot(state = SessionState.RECORDING, rows = emptyList()), finishOnIdle = false)
        now += 8_000L
        recorder.observe(SessionSnapshot(state = SessionState.IDLE, rows = emptyList()), finishOnIdle = false)
        recorder.attachSegmentAudio(0, SegmentAudio(SessionRecord.segmentAudioRelativePath(idA, 0), 8_000L))
        recorder.finish()

        val firstEnded = ended.last().second
        assertNotNull(firstEnded)
        assertEquals("11-23 14:05 录音会话", firstEnded!!.title)
        assertTrue(firstEnded.hasAudio)
        assertTrue(firstEnded.hasContent)
        assertEquals(8_000L, firstEnded.segments.single().audioDurationMs)
        assertEquals(now, firstEnded.segments.single().endedAtMs)

        // 2. Continue recording on an existing session: no new text rows, valid raw audio -> segment appended!
        now += 2_000L
        recorder.begin(firstEnded, idB, "en")
        assertEquals(1, recorder.currentSegmentIndex)
        recorder.observe(SessionSnapshot(state = SessionState.RECORDING, rows = emptyList()), finishOnIdle = false)
        now += 5_000L
        recorder.finish(SegmentAudio(SessionRecord.segmentAudioRelativePath(idA, 1), 5_000L))

        val resumedEnded = ended.last().second!!
        assertEquals(2, resumedEnded.segments.size)
        assertEquals(13_000L, resumedEnded.totalAudioDurationMs)
        assertEquals("audio/$idA/seg-1.m4a", resumedEnded.segments[1].audioFile)

        // 3. New session with neither text nor valid audio -> dropped (null).
        recorder.begin(null, idC, "zh")
        recorder.observe(SessionSnapshot(state = SessionState.RECORDING, rows = emptyList()))
        recorder.finish(SegmentAudio(SessionRecord.segmentAudioRelativePath(idC, 0), 0L))
        assertNull(ended.last().second)

        // 4. Text row + audio -> title uses source text rather than "录音会话".
        recorder.begin(null, idD, "zh")
        recorder.observe(
            SessionSnapshot(
                state = SessionState.RECORDING,
                rows = listOf(SubtitleRow("k1", "项目进度同步", true, "Project sync", true)),
            ),
            finishOnIdle = false,
        )
        now += 3_000L
        recorder.finish(SegmentAudio(SessionRecord.segmentAudioRelativePath(idD, 0), 3_000L))
        val textAndAudio = ended.last().second!!
        assertEquals("11-23 14:05 项目进度同步", textAndAudio.title)
        assertTrue(textAndAudio.hasAudio)
    }

    @Test
    fun recoveryRepairsRenameBeforeJsonCommitAndRetriesTransientErrors() {
        val store = SessionStore(folder.newFolder("recovery_retry"))
        val previous = SessionRecord(idA, "Edited", true, 1000L, 2000L,
            listOf(SessionSegment(1000L, 2000L, "en")),
            listOf(SessionRow(0, SessionRow.KIND_TEXT, 0, "hello")))
        store.save(previous)
        fun place(file: File, bytes: ByteArray) {
            file.parentFile!!.mkdirs()
            file.writeBytes(bytes)
        }
        val part = store.segmentPartFile(idC, 0)
        val adts = AdtsParser.buildAdtsHeader(5) + ByteArray(5)
        place(part, adts)
        place(store.segmentAudioFile(idA, 1), byteArrayOf(1))
        place(store.segmentAudioFile(idB, 0), byteArrayOf(2))
        val unreadable = store.segmentPartFile(idD, 0)
        place(unreadable, adts)
        File(store.directory, "$idD.json").writeText("invalid JSON")

        fun recover(fail: Boolean) = SessionAudioRecovery.recover(
            store, durationOfM4a = { 64L },
            muxAdtsToM4a = { _, tmp ->
                if (fail) null else { tmp.writeBytes(byteArrayOf(3)); 64L }
            },
        )

        val report = recover(fail = true)
        assertEquals(setOf(idA, idB), report.recoveredSessionIds)
        val resumed = store.load(idA)!!
        assertEquals("Edited", resumed.title)
        assertEquals(2, resumed.segments.size)
        assertEquals(2064L, resumed.segments.last().endedAtMs)
        assertEquals("audio/$idA/seg-1.m4a", resumed.segments.last().audioFile)
        assertTrue(store.load(idB)!!.hasAudio)
        assertTrue(store.load(idB)!!.rows.isEmpty())
        assertTrue(part.isFile)

        store.beforeCommit = { throw java.io.IOException("out of space") }
        assertTrue(recover(fail = false).recoveredSessionIds.isEmpty())
        assertTrue(part.isFile)
        assertTrue(store.segmentAudioFile(idC, 0).isFile)
        store.beforeCommit = null
        assertEquals(setOf(idC), recover(fail = false).recoveredSessionIds)
        assertTrue(store.load(idC)!!.hasAudio)
        assertFalse(part.exists())
        assertTrue(unreadable.isFile)
        assertTrue(recover(fail = false).recoveredSessionIds.isEmpty())
    }

    @Test
    fun breakAndPartialRowsAloneNeverProduceASavedSession() {
        val saved = mutableListOf<SessionRecord>()
        val ended = mutableListOf<SessionRecord?>()
        val recorder = SessionRecorder({ 1000L }, { _, _ -> Cancellable {} }, zone, object : SessionRecorder.Sink {
            override fun save(record: SessionRecord) { saved += record }
            override fun ended(id: String, record: SessionRecord?) { ended += record }
        })
        val rows = listOf(
            SubtitleRow("marker", "", true, "", true, marker = "network"),
            SubtitleRow("partial", "draft", false, "translation", false),
        )
        recorder.begin(null, idA, "zh")
        recorder.observe(SessionSnapshot(state = SessionState.RECORDING, rows = rows))
        recorder.flush()
        recorder.finish()
        assertNull(ended.single())
        assertTrue(saved.isEmpty())

        recorder.begin(null, idB, "zh")
        recorder.observe(SessionSnapshot(state = SessionState.RECORDING, rows = rows))
        recorder.finish(SegmentAudio("audio/$idB/seg-0.m4a", 64L))
        val audioOnly = saved.single()
        assertTrue(audioOnly.hasAudio)
        assertTrue(audioOnly.rows.single().isBreak)
        recorder.begin(audioOnly, idC, "ja")
        recorder.observe(SessionSnapshot(state = SessionState.RECORDING, rows = rows))
        recorder.flush()
        recorder.finish()
        assertEquals(audioOnly, ended.last())
        assertEquals(listOf(audioOnly), saved)
    }

    @Test
    fun captionOffsetUsesCapturedSpeechTimeAndPendingRemuxReservesItsSlot() {
        var now = 1_000L
        val saved = mutableListOf<SessionRecord>()
        val recorder = SessionRecorder({ now }, { _, _ -> Cancellable {} }, zone, object : SessionRecorder.Sink {
            override fun save(record: SessionRecord) { saved += record }
            override fun ended(id: String, record: SessionRecord?) {}
        })
        recorder.begin(null, idA, "zh")
        recorder.captureStarted(40_000L)
        now += 8_000L // A delayed cloud result must still seek to the beginning of the utterance.
        recorder.observe(SessionSnapshot(state = SessionState.RECORDING, rows = listOf(
            SubtitleRow("text", "hello", true, "", true, audioStartMs = 40_750L),
        )))
        recorder.finish()
        assertEquals(750L, saved.single().rows.single().offsetMs)
        recorder.begin(saved.last(), idB, "en")
        recorder.reserveAudioSegment()
        recorder.finish()
        assertEquals(2, saved.last().segments.size)
        recorder.begin(saved.last(), idC, "ja")
        assertEquals(2, recorder.currentSegmentIndex)
    }

    @Test
    fun stoppedDialogueRetainsOnlyFinalSideTranslationsWithoutChangingSessionJson() {
        val saved = mutableListOf<SessionRecord>()
        val recorder = SessionRecorder({ 1000L }, { _, _ -> Cancellable {} }, zone, object : SessionRecorder.Sink {
            override fun save(record: SessionRecord) { saved += record }
            override fun ended(id: String, record: SessionRecord?) {}
        })
        val third = SubtitleRow("first", "Hello", true, "你好", true, speaker = "unknown",
            targetLanguage = "zh", sourceLanguage = "en",
            translationA = "你好", translationADone = true,
            translationB = "こんにちは", translationBDone = true)
        recorder.begin(null, idA, "zh")
        recorder.observe(SessionSnapshot(state = SessionState.RECORDING, rows = listOf(
            third, third.copy(key = "draft", sourceDone = false),
            third.copy(key = "second", translationB = "incomplete", translationBDone = false),
        )))
        recorder.finish()
        val recent = recorder.finalizedDialogueRows()
        assertEquals(setOf(0, 1), recent.keys)
        assertEquals("こんにちは", recent.getValue(0).unknownTranslation("B", "ja"))
        assertEquals("", recent.getValue(1).unknownTranslation("B", "ja"))
        assertEquals("r:1", recent.getValue(1).key)
        val json = saved.single().toJson()
        assertFalse(json.contains("こんにちは"))
        assertFalse(json.contains("incomplete"))
        val history = third.copy(translationA = "", translationB = "")
        assertEquals("你好", history.unknownTranslation("A", "zh"))
        assertEquals("", history.unknownTranslation("B", "ja"))
        assertEquals("你好", history.unknownTranslation("B", "zh"))
        recorder.begin(saved.single(), idB, "zh")
        recorder.observe(SessionSnapshot(state = SessionState.RECORDING, rows = listOf(third)))
        recorder.finish()
        assertEquals(setOf(2), recorder.finalizedDialogueRows().keys)
    }
}
