package com.localrecorder.diagnostics

import com.localrecorder.live.LiveErrorReport
import com.localrecorder.live.LiveMessage
import com.localrecorder.live.LiveServiceCatalog
import com.localrecorder.live.LiveServiceProfile
import com.localrecorder.live.LiveTranslateConfig
import com.localrecorder.live.PlaybackTiming
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.nio.file.Files
import java.nio.file.attribute.PosixFilePermissions
import java.time.Instant

/** Redaction against tests/fixtures/error_log (shared with macOS), the report, retention with a virtual clock and caps. */
class ErrorLogTest {
    private val fixtures = File(System.getProperty("errorlog.fixtures") ?: error("errorlog.fixtures is not set"))

    private fun ms(timestamp: String) = Instant.parse(timestamp).toEpochMilli()
    private fun tempDir(): File = Files.createTempDirectory("error-log-test").toFile().resolve("logs")

    @Test
    fun redactionFixtures() {
        val cases = JSONArray(File(fixtures, "redaction.json").readText(Charsets.UTF_8))
        assertTrue(cases.length() >= 30)
        for (i in 0 until cases.length()) {
            val case = cases.getJSONObject(i)
            val name = case.getString("name")
            val input = case.getString("input")
            val secretsJson = case.getJSONArray("secrets")
            val secrets = (0 until secretsJson.length()).map { secretsJson.getString(it) }
            val expected = if (case.isNull("expected")) null else case.getString("expected")
            val r = ErrorLogRedactor
            val actual = when (val field = case.getString("field")) {
                "detail" -> r.redact(input, secrets, 500).ifEmpty { null }
                "userMessage" -> r.redact(input, secrets, 300).ifEmpty { null }
                "modelID" -> r.redact(input, secrets, 128).ifEmpty { null }
                "endpoint" -> r.endpoint(input, secrets)
                "traceID" -> r.token(input, 128, secrets = secrets)
                else -> error("unknown fixture field $field")
            }
            assertEquals("redaction $name", expected, actual)
            if (actual != null && case.getString("field") == "detail") {
                assertEquals("idempotent $name", actual, r.redact(actual, secrets, 500))
            }
        }
    }

    @Test
    fun report() {
        val entry = ErrorLogEntry.fromJson(File(fixtures, "entry.json").readText(Charsets.UTF_8))!!
        val expected = File(fixtures, "report.txt").readText(Charsets.UTF_8)
        assertEquals(expected, entry.report)
        assertEquals(listOf("HTTP 403", "WS 1008", "code 45000030", "auth: x-api-key"), entry.chips)
        assertEquals("$expected\n\n$expected", ErrorLogEntry.report(listOf(entry, entry)))
        assertEquals(entry, ErrorLogEntry.fromJson(entry.toJson()))
        assertNull(ErrorLogEntry.create(ErrorLogEvent("transcript"), 0, appVersion = "1"))
        val filtered = ErrorLogEntry.create(
            ErrorLogEvent(
                "session_error", authMode = "custom-secret-header", httpStatus = 42, wsCloseCode = 99,
                sessionParams = mapOf("targetLanguage" to "en", "text" to "should not be kept"),
            ),
            0, appVersion = "0.9.1",
        )!!
        assertTrue(filtered.authMode == null && filtered.httpStatus == null && filtered.wsCloseCode == null)
        assertEquals(mapOf("targetLanguage" to "en"), filtered.sessionParams)
        assertNull("wrong types are not trusted", ErrorLogEntry.fromJson("""{"schema":"1","timestamp":"2026-11-29T08:15:30.123Z","platform":"Android","category":"audio_error"}"""))
        assertNull(ErrorLogEntry.fromJson("not json"))
    }

    /** Keys, tokens, URL credentials, transcripts and translations never reach the files, a copy or an export. */
    @Test
    fun secretsNeverPersisted() {
        val dir = tempDir()
        val store = ErrorLogStore(dir, { ms("2026-11-29T08:00:00Z") }, "0.9.1")
        val apiKey = "sk-9f8e7d6c5b4a39281706f5e4d3c2b1a0"
        val seedKey = "0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0"
        val appKey = "8765432109"
        val accessKey = "AbCdEfGhIjKlMnOp1234"
        val gemini = "AIzaSyA1b2C3d4E5f6G7h8I9j0KlMnOpQrStUv"
        val oauth = "ya29.a0AfH6SMBxOAuthTokenValue"
        val transcript = "今天下午三点在会议室讨论预算"
        val translation = "We will discuss the budget at three"
        assertTrue(
            store.record(
                ErrorLogEvent(
                    category = "test_connection", profileID = "volc-ast-default", protocolID = "volc-ast", version = "2.0",
                    endpoint = "wss://$appKey:$accessKey@openspeech.bytedance.com/api/v4/ast/v2/translate?api_key=$apiKey",
                    modelID = "volc.service_type.10053", authMode = "x-api-key",
                    sessionParams = mapOf("targetLanguage" to "en", "transcript" to transcript, "mode" to "s2t token=$oauth"),
                    httpStatus = 401, serviceCode = apiKey, traceID = "trace-$seedKey",
                    userMessage = "API Key 无效：$apiKey",
                    detail = "X-Api-Key: $seedKey X-Api-App-Key: $appKey X-Api-Access-Key: $accessKey x-goog-api-key=$gemini " +
                        "Authorization: Bearer $oauth wss://h.example.com/p?key=$apiKey",
                    secrets = listOf(apiKey, seedKey, appKey, accessKey),
                ),
            ),
        )
        val file = File(dir, "errors-2026-11-29.jsonl")
        val persisted = file.readText(Charsets.UTF_8)
        // A line written by another build with raw secrets is re-sanitized when it is read back.
        file.appendText(
            """{"schema":1,"timestamp":"2026-11-29T08:00:01.000Z","platform":"macOS","category":"session_error","detail":"Bearer $oauth api_key=$apiKey $gemini"}""" + "\n",
        )
        val entries = store.entries()
        assertEquals(2, entries.size)
        val copy = ErrorLogEntry.report(entries)
        for (secret in listOf(apiKey, seedKey, appKey, accessKey, gemini, oauth, transcript, translation, "a0AfH6SMBx")) {
            assertFalse("$secret never written", persisted.contains(secret))
            assertFalse("$secret never copied or exported", copy.contains(secret))
        }
        val first = entries[1]
        assertEquals("wss://openspeech.bytedance.com/api/v4/ast/v2/translate", first.endpoint)
        assertTrue(first.serviceCode == null && first.traceID == null)
        assertTrue(first.authMode == "x-api-key" && first.httpStatus == 401 && first.modelID == "volc.service_type.10053")
        assertEquals(mapOf("mode" to "s2t token=[REDACTED]", "targetLanguage" to "en"), first.sessionParams)
        assertTrue(entries[0].platform == "macOS" && entries[0].detail!!.contains("[REDACTED]"))
    }

    @Test
    fun retention() {
        val dir = tempDir().apply { mkdirs() }
        val line = """{"schema":1,"timestamp":"2026-10-01T00:00:00.000Z","platform":"Android","category":"audio_error"}""" + "\n"
        for (day in listOf("2026-10-29", "2026-10-30", "2026-10-31", "2026-11-28")) File(dir, "errors-$day.jsonl").writeText(line)
        File(dir, "notes.txt").writeText("keep")
        var now = ms("2026-11-29T10:00:00Z")
        val store = ErrorLogStore(dir, { now }, "0.9.1")
        fun names() = dir.list()!!.sorted()
        assertEquals("launch prunes expired days", listOf("errors-2026-10-31.jsonl", "errors-2026-11-28.jsonl", "notes.txt"), names())
        now += 86_400_000
        assertTrue(store.record(ErrorLogEvent("session_interrupted", protocolID = "qwen-livetranslate")))
        assertEquals("crossing a day prunes", listOf("errors-2026-11-28.jsonl", "errors-2026-11-30.jsonl", "notes.txt"), names())
        now += 29 * 86_400_000L
        val entries = store.entries()
        assertEquals("viewer prunes", listOf("errors-2026-11-30.jsonl", "notes.txt"), names())
        assertEquals(listOf("session_interrupted"), entries.map { it.category })
        assertEquals(1, store.count())
        store.clear()
        assertEquals(listOf("notes.txt"), names())
        assertTrue(store.entries().isEmpty())
        assertEquals(0, store.count())
    }

    @Test
    fun caps() {
        val dir = tempDir()
        var now = ms("2026-11-01T00:00:00Z")
        val store = ErrorLogStore(dir, { now }, "0.9.1", dailyLimit = 4096, totalLimit = 10_000)
        val event = ErrorLogEvent("session_interrupted", protocolID = "gemini-live", detail = "reconnect storm ".repeat(30))
        // A reconnect storm: 200 entries on one day stay under the daily cap.
        repeat(200) { store.record(event) }
        val size = File(dir, "errors-2026-11-01.jsonl").length()
        assertTrue("daily cap: $size", size in 3001..4096)
        val perDay = store.entries().size
        assertTrue("entries beyond the cap are dropped: $perDay", perDay in 2..199)
        repeat(5) {
            now += 86_400_000
            repeat(50) { store.record(event) }
        }
        val files = dir.list()!!.sorted()
        val total = files.sumOf { File(dir, it).length() }
        assertTrue("total cap: $total", total <= 10_000)
        assertTrue("oldest days removed first: $files", files.last() == "errors-2026-11-06.jsonl" && "errors-2026-11-01.jsonl" !in files)
        assertEquals(7, store.entries(limit = 7).size)
    }

    @Test
    fun storeFiles() {
        val dir = tempDir()
        var now = ms("2026-11-29T23:59:59.999Z")
        val store = ErrorLogStore(dir, { now }, "0.9.1")
        assertTrue(store.record(ErrorLogEvent("audio_error", protocolID = "audio-input", authMode = "none", userMessage = "麦克风被占用")))
        now += 2
        assertTrue(store.record(ErrorLogEvent("session_error", protocolID = "soniox-rt")))
        assertFalse("unknown category rejected", store.record(ErrorLogEvent("transcript")))
        val first = File(dir, "errors-2026-11-29.jsonl")
        val second = File(dir, "errors-2026-11-30.jsonl")
        assertEquals("rwx------", PosixFilePermissions.toString(Files.getPosixFilePermissions(dir.toPath())))
        assertEquals("rw-------", PosixFilePermissions.toString(Files.getPosixFilePermissions(first.toPath())))
        assertTrue(second.isFile)
        val text = first.readText(Charsets.UTF_8)
        assertTrue(text.endsWith("\n") && text.trim().lines().size == 1)
        val json = JSONObject(text)
        assertEquals(setOf("schema", "timestamp", "platform", "appVersion", "category", "service", "authMode", "userMessage"), json.keySet())
        assertEquals("2026-11-29T23:59:59.999Z", json.getString("timestamp"))
        assertEquals("Android", json.getString("platform"))
        assertEquals(listOf("session_error", "audio_error"), store.entries().map { it.category })
    }

    @Test
    fun liveErrorEventsUseEffectiveSpeechCapability() {
        val sonioxConfig = LiveTranslateConfig(
            catalog = LiveServiceCatalog(LiveServiceProfile.sonioxDefault()),
            language = "en",
            audioOutput = true,
            playbackTiming = PlaybackTiming.AFTER_FINAL,
        )
        val sonioxEvent = LiveErrorEvents.event(
            report = LiveErrorReport(LiveErrorReport.TEST_CONNECTION, sonioxConfig, LiveMessage.InvalidEndpointOrLanguage),
            userMessage = "invalid",
            causeText = "draft rejected",
            secrets = emptyList(),
            audioSource = "microphone",
        )
        assertEquals("false", sonioxEvent.sessionParams["audioOutput"])
        assertNull("Soniox must not log playbackTiming", sonioxEvent.sessionParams["playbackTiming"])
        assertEquals("soniox-rt", sonioxEvent.protocolID)

        val seedConfig = LiveTranslateConfig(
            catalog = LiveServiceCatalog(LiveServiceProfile.seedLiveInterpret()),
            language = "en",
            audioOutput = true,
            playbackTiming = PlaybackTiming.AFTER_FINAL,
        )
        val seedEvent = LiveErrorEvents.event(
            report = LiveErrorReport(LiveErrorReport.TEST_CONNECTION, seedConfig, LiveMessage.AuthError),
            userMessage = "auth failed",
            causeText = "",
            secrets = emptyList(),
            audioSource = "microphone",
        )
        assertEquals("true", seedEvent.sessionParams["audioOutput"])
        assertEquals("afterFinal", seedEvent.sessionParams["playbackTiming"])
        assertEquals("s2s", seedEvent.sessionParams["mode"])
    }
}
