package com.localrecorder.live

import org.json.JSONObject
import org.junit.AfterClass
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.BeforeClass
import org.junit.Test
import java.io.File
import java.util.concurrent.Executors

class SonioxLiveTests {
    companion object {
        private lateinit var server: Process
        private lateinit var base: String

        @BeforeClass @JvmStatic
        fun startServer() {
            val script = System.getProperty("soniox.mock") ?: error("run through Gradle")
            val portFile = File.createTempFile("soniox-port", ".txt").apply { deleteOnExit() }
            portFile.writeText("")
            server = ProcessBuilder("python3", script, portFile.absolutePath).inheritIO().start()
            repeat(100) {
                if (portFile.readText().isNotBlank()) {
                    base = "ws://127.0.0.1:" + portFile.readText().trim()
                    return
                }
                Thread.sleep(50)
            }
            error("soniox mock server did not start")
        }

        @AfterClass @JvmStatic
        fun stopServer() {
            server.destroy()
        }

        fun token(text: String, final: Boolean = true, translated: Boolean = false, start: Int? = null, end: Int? = null): JSONObject =
            JSONObject().put("text", text).put("is_final", final)
                .put("translation_status", if (translated) "translation" else "original")
                .apply {
                    start?.let { put("start_ms", it) }
                    end?.let { put("end_ms", it) }
                }
    }

    private val callbacks = Executors.newSingleThreadExecutor()

    private fun config(route: String, language: String = "zh", audio: Boolean = false) = LiveTranslateConfig(
        catalog = LiveServiceCatalog(LiveServiceProfile.sonioxDefault().copy(endpoint = base + route)),
        language = language,
        audioOutput = audio,
    )

    private inner class Probe(finishTimeoutMs: Long = 15_000) : LiveTransport.Listener {
        @Volatile var ready = false
        @Volatile var ended = false
        @Volatile var error: String? = null
        @Volatile var recoverable = false
        @Volatile var cause = EndCause()
        val events = LiveTranslateEvents()
        val client = SonioxLiveClient(this, callbacks, finishTimeoutMs = finishTimeoutMs, allowLocalhost = true)

        override fun onReady() { ready = true }
        override fun onEvent(event: LiveSessionEvent) { events.apply(event) }
        override fun onEnd(error: String?, recoverable: Boolean, cause: EndCause) {
            this.error = error
            this.recoverable = recoverable
            this.cause = cause
            ended = true
        }

        fun row(id: String): Pair<LiveTranslateEvents.Part, LiveTranslateEvents.Part>? =
            callbacks.submit<Pair<LiveTranslateEvents.Part, LiveTranslateEvents.Part>?> {
                events.rows[id]?.let { it.source to events.translation(it) }
            }.get()

        fun waitFor(condition: () -> Boolean) {
            repeat(800) {
                if (condition()) return
                Thread.sleep(10)
            }
            fail("timed out waiting for soniox websocket fixture")
        }
    }

    @Test
    fun profileSlotUrlAndSpeechCapability() {
        val soniox = LiveServiceProfile.sonioxDefault()
        assertTrue(soniox.isSoniox)
        assertEquals("stt-rt-v6", soniox.modelID)
        assertEquals("wss://stt-rt.soniox.com/transcribe-websocket", soniox.endpoint)
        soniox.validate()
        assertFalse(soniox.supportsSpeechOutput)
        assertTrue(LiveServiceProfile.qwenDefault().supportsSpeechOutput)
        assertEquals(soniox, LiveServiceProfile.builtInDefaultForSlot(LiveServiceProfile.SONIOX_DEFAULT_ID))
        assertFalse(soniox.isCustomizedFromDefault())

        val switched = LiveServiceProfile().switchingProtocol(LiveServiceProfile.SONIOX_PROTOCOL_ID)
        assertEquals(LiveServiceProfile.SONIOX_DEFAULT_ENDPOINT, switched.endpoint)
        assertEquals(LiveServiceProfile.SONIOX_DEFAULT_MODEL, switched.modelID)
        assertEquals(LiveServiceProfile.SONIOX_DISPLAY_NAME, switched.name)

        val config = LiveTranslateConfig(catalog = LiveServiceCatalog(soniox), language = "ja", audioOutput = true)
        assertEquals(LiveServiceProfile.SONIOX_DEFAULT_ENDPOINT, config.url())
        assertEquals(LiveServiceProfile.SONIOX_DEFAULT_ID, config.normalized().profile.id)
        for (bad in listOf("${LiveServiceProfile.SONIOX_DEFAULT_ENDPOINT}?api_key=secret", "https://stt-rt.soniox.com/transcribe-websocket")) {
            try {
                LiveTranslateConfig(catalog = LiveServiceCatalog(soniox.copy(endpoint = bad))).url()
                fail("unsafe Soniox URL accepted: $bad")
            } catch (_: LiveTranslateException) {
            }
        }
        assertTrue(config.audioOutput)
        assertFalse(config.speechOutputActive)
        assertFalse(config.withProviderCapabilities().audioOutput)
        val qwen = config.copy(catalog = config.catalog.select(LiveServiceProfile.QWEN_DEFAULT_ID))
        assertTrue(qwen.speechOutputActive)
        assertTrue(qwen.withProviderCapabilities().audioOutput)

        val start = SonioxAdapter.startRequest(config)
        assertFalse(start.has("api_key"))
        assertEquals("stt-rt-v6", start.getString("model"))
        assertEquals("pcm_s16le", start.getString("audio_format"))
        assertEquals(16_000, start.getInt("sample_rate"))
        assertEquals(1, start.getInt("num_channels"))
        assertTrue(start.getBoolean("enable_endpoint_detection"))
        assertEquals("one_way", start.getJSONObject("translation").getString("type"))
        assertEquals("ja", start.getJSONObject("translation").getString("target_language"))
    }

    @Test
    fun decoderReplacesNonFinalTextAndClosesRowsOnEndToken() {
        val decoder = SonioxTokenDecoder()
        val events = LiveTranslateEvents()
        fun feed(vararg tokens: JSONObject) = decoder.decode(tokens.toList(), 0).forEach(events::apply)
        fun row(id: String) = events.rows[id]!!.let { it.source to events.translation(it) }

        feed(token("Hel", final = false, start = 0))
        assertEquals(LiveTranslateEvents.Part("Hel"), row("soniox-1").first)
        feed(token("Hello", start = 0, end = 300), token(" wor", final = false, start = 320), token("你", final = false, translated = true))
        assertEquals("Hello wor", row("soniox-1").first.text)
        assertEquals("你", row("soniox-1").second.text)
        feed(token(" world.", start = 320, end = 600), token("你好，", translated = true), token("<end>"), token("By", final = false, start = 1000))
        assertEquals(LiveTranslateEvents.Part("Hello world.", done = true), row("soniox-1").first)
        assertEquals(LiveTranslateEvents.Part("你好，", done = true), row("soniox-1").second)
        assertEquals(1.0, events.rows["soniox-2"]!!.seconds, 0.0)
        assertEquals("By", row("soniox-2").first.text)
        // A final translation after <end> and before new speech belongs to the closed row.
        feed(token("世界🌏。", translated = true))
        assertEquals(LiveTranslateEvents.Part("你好，世界🌏。", done = true), row("soniox-1").second)
        feed(token("Bye.", start = 1000, end = 1300), token("再见。", translated = true))
        decoder.finishAll(1300).forEach(events::apply)
        assertEquals(LiveTranslateEvents.Part("Bye.", done = true), row("soniox-2").first)
        assertEquals(LiveTranslateEvents.Part("再见。", done = true), row("soniox-2").second)
        assertEquals(listOf("soniox-1", "soniox-2"), events.order)
        assertTrue(decoder.finishAll(1300).isEmpty())
        assertEquals(2, decoder.completedRows)
    }

    @Test
    fun closingOnlyCommitsExplicitlyFinalTokens() {
        val decoder = SonioxTokenDecoder()
        val events = LiveTranslateEvents()
        decoder.decode(listOf(token("draft", final = false), token("草稿", final = false, translated = true)), 0)
            .forEach(events::apply)
        decoder.finishAll(100).forEach(events::apply)
        val draft = events.rows.values.single()
        assertEquals(LiveTranslateEvents.Part("draft"), draft.source)
        assertEquals(LiveTranslateEvents.Part("草稿"), events.translation(draft))
        assertEquals(0, decoder.completedRows)

        decoder.decode(listOf(token("Confirmed"), token(" draft", final = false),
            token("已确认", translated = true), token("草稿", final = false, translated = true)), 200)
            .forEach(events::apply)
        decoder.finishAll(300).forEach(events::apply)
        val confirmed = events.rows.values.last()
        assertEquals(LiveTranslateEvents.Part("Confirmed", done = true), confirmed.source)
        assertEquals(LiveTranslateEvents.Part("已确认", done = true), events.translation(confirmed))
        assertEquals(1, decoder.completedRows)
    }

    @Test
    fun guidePromptIsAStaticTemplateForEveryService() {
        val template = "%1\$s|%2\$s|%3\$s|%4\$s"
        for (profile in LiveServiceProfile.builtInDefaults()) {
            val prompt = LiveServiceGuide.prompt(profile.copy(endpoint = "wss://saved.example/never-shown"), template, "fields")
            assertEquals(listOf(profile.name, LiveServiceGuide.protocolLine(profile), LiveServiceGuide.guideUrl(profile), "fields"), prompt.split("|"))
            assertTrue(LiveServiceGuide.guideUrl(profile).startsWith("https://"))
            assertFalse(prompt.contains("never-shown"))
        }
        assertTrue(LiveServiceGuide.protocolLine(LiveServiceProfile.sonioxDefault()).contains("stt-rt-v6"))
        assertTrue(LiveServiceGuide.protocolLine(LiveServiceProfile.geminiDefault()).contains("models/gemini-4-live-translate"))
    }

    @Test
    fun errorClassification() {
        val rate = SonioxAdapter.classifyError(429, "limit_exceeded")
        assertEquals(EndCause.Kind.RATE_LIMITED, rate.kind)
        assertTrue(rate.recoverable)
        assertEquals(EndCause.Kind.RATE_LIMITED, SonioxAdapter.classifyError(null, "max_concurrent_connections_reached").kind)
        assertEquals(LiveMessage.AuthError, SonioxAdapter.classifyError(401, "unauthenticated").error)
        assertEquals(LiveMessage.QuotaOrLimitError, SonioxAdapter.classifyError(402, "organization_balance_exhausted").error)
        assertEquals(LiveMessage.ServiceFailed, SonioxAdapter.classifyError(400, "invalid_request").error)
        assertTrue(SonioxAdapter.classifyError(408, "request_timeout").recoverable)
        assertFalse(SonioxAdapter.classifyError(400, "model_not_available").recoverable)
    }

    @Test
    fun connectionTestConfirmsTheStartRequestWithoutAudio() {
        val probe = Probe()
        probe.client.connect(config("/expect-lang/ja", language = "ja"), "mock-soniox")
        probe.waitFor { probe.ready || probe.ended }
        assertTrue(probe.ready)
        probe.client.finish()
        probe.waitFor { probe.ended }
        assertNull(probe.error)

        for ((route, language) in listOf("/expect-lang/ja" to "zh", "/unauthorized" to "zh")) {
            val failed = Probe()
            failed.client.connect(config(route, language), "mock-soniox")
            failed.waitFor { failed.ended }
            assertFalse("$route must fail before ready", failed.ready)
            assertNotNull(failed.error)
            assertFalse(failed.error!!.contains("mock-soniox"))
        }
    }

    @Test
    fun recordingPairsRowsAndDrainsTheTail() {
        for (route in listOf("/ok", "/no-finished")) {
            val probe = Probe()
            probe.client.connect(config(route), "mock-soniox")
            probe.waitFor { probe.ready }
            assertEquals(AppendResult.SENT, probe.client.append(ByteArray(3200)))
            probe.waitFor { probe.row("soniox-1")?.second?.text == "你好，世界🌏。" }
            probe.client.finish()
            probe.waitFor { probe.ended }
            assertNull("$route ends cleanly", probe.error)
            assertEquals(LiveTranslateEvents.Part("Hello world.", done = true) to LiveTranslateEvents.Part("你好，世界🌏。", done = true), probe.row("soniox-1"))
            assertEquals(LiveTranslateEvents.Part("Bye.", done = true) to LiveTranslateEvents.Part("再见。", done = true), probe.row("soniox-2"))
        }
    }

    @Test
    fun errorFramesAndFinishTimeout() {
        for ((route, expected) in listOf(
            "/error-frame/429" to LiveMessage.RateLimited,
            "/error-frame/401" to LiveMessage.AuthError,
            "/error-frame/402" to LiveMessage.QuotaOrLimitError,
        )) {
            val probe = Probe()
            probe.client.connect(config(route), "mock-soniox")
            probe.waitFor { probe.ready }
            probe.client.append(ByteArray(640))
            probe.waitFor { probe.ended }
            assertEquals(route, expected.defaultText, probe.error)
            assertEquals(route, expected == LiveMessage.RateLimited, probe.cause.kind == EndCause.Kind.RATE_LIMITED)
        }

        val probe = Probe(finishTimeoutMs = 500)
        probe.client.connect(config("/hang-on-finish"), "mock-soniox")
        probe.waitFor { probe.ready }
        probe.client.append(ByteArray(640))
        probe.waitFor { probe.row("soniox-1")?.second?.done == true }
        probe.client.finish()
        probe.waitFor { probe.ended }
        assertEquals(LiveMessage.FinishTimeout.defaultText, probe.error)
        // The draft remains visible, but a timeout cannot confirm a token.
        assertEquals(LiveTranslateEvents.Part("By", done = false), probe.row("soniox-2")?.first)
    }
}
