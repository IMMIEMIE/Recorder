package com.localrecorder.live

import org.json.JSONObject
import org.junit.AfterClass
import org.junit.Assert.assertArrayEquals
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
import java.util.concurrent.TimeUnit

class GeminiLiveTests {
    companion object {
        private lateinit var server: Process
        private lateinit var base: String

        @BeforeClass @JvmStatic
        fun startServer() {
            val script = System.getProperty("gemini.live.mock") ?: error("run through Gradle")
            val portFile = File.createTempFile("gemini-live-port", ".txt").apply { deleteOnExit() }
            portFile.writeText("")
            server = ProcessBuilder("python3", script, portFile.absolutePath).inheritIO().start()
            repeat(100) {
                if (portFile.readText().isNotBlank()) {
                    base = "ws://127.0.0.1:" + portFile.readText().trim()
                    return
                }
                Thread.sleep(50)
            }
            error("gemini mock server did not start")
        }

        @AfterClass @JvmStatic
        fun stopServer() {
            server.destroy()
        }
    }

    private val callbacks = Executors.newSingleThreadExecutor()

    private fun geminiProfile(
        id: String = "gemini-default",
        name: String = "Gemini Live",
        endpoint: String = "$base/ok",
        modelID: String = LiveServiceProfile.GEMINI_DEFAULT_MODEL,
    ) = LiveServiceProfile(
        id = id,
        name = name,
        endpoint = endpoint,
        modelID = modelID,
        protocolID = LiveServiceProfile.GEMINI_PROTOCOL_ID,
        version = LiveServiceProfile.GEMINI_VERSION,
    )

    private inline fun assertRejected(message: String, block: () -> Unit) {
        try {
            block()
        } catch (_: Exception) {
            return
        }
        fail(message)
    }

    private inner class Probe(timeoutMs: Long = 15_000, timing: PlaybackTiming = PlaybackTiming.STREAMING) : LiveTransport.Listener {
        @Volatile var ready = false
        @Volatile var ended = false
        @Volatile var error: String? = null
        @Volatile var recoverable = false
        @Volatile var cause = EndCause()
        @Volatile var audioBytes = 0
        @Volatile var audioError: LiveMessage? = null
        @Volatile var callbackCount = 0
        val events = LiveTranslateEvents()
        private val playback = LiveTranslatePlaybackQueue(timing)
        val client = GeminiLiveClient(this, callbacks, finishTimeoutMs = timeoutMs, allowLocalhost = true)

        override fun onReady() { ready = true; callbackCount++ }
        override fun onEvent(event: LiveSessionEvent) {
            callbackCount++
            events.apply(event)
            try {
                for (pcm in playback.consume(event, events)) {
                    audioBytes += pcm.size
                }
            } catch (e: LiveTranslateException) {
                audioError = e.liveMessage
            }
        }
        override fun onEnd(error: String?, recoverable: Boolean, cause: EndCause) {
            this.error = error
            this.recoverable = recoverable
            this.cause = cause
            callbackCount++
            ended = true
        }

        fun connect(
            route: String,
            audio: Boolean = false,
            modelID: String = LiveServiceProfile.GEMINI_DEFAULT_MODEL,
            key: String = "mock-gemini",
            language: String = "zh",
        ) {
            val config = LiveTranslateConfig(
                catalog = LiveServiceCatalog(geminiProfile(endpoint = base + route, modelID = modelID)),
                language = language,
                audioOutput = audio,
            )
            client.connect(config, key)
        }

        fun waitFor(condition: () -> Boolean) {
            repeat(600) {
                if (condition()) return
                Thread.sleep(10)
            }
            error("timed out waiting for gemini websocket fixture")
        }
    }

    @Test
    fun profileSwitchingValidationAndUrlNormalization() {
        val qwen = LiveServiceProfile()
        val switched = qwen.switchingProtocol(LiveServiceProfile.GEMINI_PROTOCOL_ID)
        assertEquals(LiveServiceProfile.GEMINI_PROTOCOL_ID, switched.protocolID)
        assertEquals(LiveServiceProfile.GEMINI_VERSION, switched.version)
        assertEquals(LiveServiceProfile.GEMINI_DEFAULT_ENDPOINT, switched.endpoint)
        assertEquals(LiveServiceProfile.GEMINI_DEFAULT_MODEL, switched.modelID)

        val backToQwen = switched.switchingProtocol(LiveServiceProfile.QWEN_PROTOCOL_ID)
        assertEquals(LiveServiceProfile.QWEN_PROTOCOL_ID, backToQwen.protocolID)
        assertEquals(LiveServiceProfile.QWEN_VERSION, backToQwen.version)
        assertEquals(LiveTranslateConfig.DEFAULT_ENDPOINT, backToQwen.endpoint)
        assertEquals(LiveTranslateConfig.MODEL, backToQwen.modelID)

        val switchedFromLegacy35 = LiveServiceProfile.geminiDefault(modelID = LiveServiceProfile.LEGACY_GEMINI_35_DEFAULT_MODEL)
            .switchingProtocol(LiveServiceProfile.QWEN_PROTOCOL_ID)
        assertEquals(LiveTranslateConfig.DEFAULT_ENDPOINT, switchedFromLegacy35.endpoint)
        assertEquals(LiveTranslateConfig.MODEL, switchedFromLegacy35.modelID)

        // Custom endpoints and models are preserved across protocol switches.
        val custom = qwen.copy(endpoint = "wss://proxy.example.com/live", modelID = "custom-model")
        val customSwitched = custom.switchingProtocol(LiveServiceProfile.GEMINI_PROTOCOL_ID)
        assertEquals("wss://proxy.example.com/live", customSwitched.endpoint)
        assertEquals("custom-model", customSwitched.modelID)

        // Minimal Gemini JSON without Qwen VAD fields parses cleanly.
        val minimalJson = JSONObject(
            """{"id":"g1","name":"Gemini","endpoint":"${LiveServiceProfile.GEMINI_DEFAULT_ENDPOINT}","modelID":"gemini-2.5-flash-native-audio-preview-12-2025","protocolID":"gemini-live","version":"1.0"}""",
        )
        val parsed = LiveServiceProfile.parse(minimalJson)
        assertTrue(parsed.isGeminiLive)
        parsed.validate()

        // Unsupported Gemini version rejected.
        assertRejected("unsupported gemini version") {
            parsed.copy(version = "2.0").validate()
        }

        // URL validation & normalization: AI Studio and Vertex AI endpoints allowed without ?model= query.
        val aiStudio = LiveTranslateConfig(
            catalog = LiveServiceCatalog(geminiProfile(endpoint = "wss://GENERATIVELANGUAGE.GOOGLEAPIS.COM:443/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent")),
        ).normalized()
        assertEquals(LiveServiceProfile.GEMINI_DEFAULT_ENDPOINT, aiStudio.endpoint)
        assertEquals(LiveServiceProfile.GEMINI_DEFAULT_ENDPOINT, aiStudio.url())
        assertEquals("livetranslate:" + LiveServiceProfile.GEMINI_DEFAULT_ENDPOINT, aiStudio.keyAccount)

        val vertexEndpoint = "wss://us-central1-aiplatform.googleapis.com/ws/google.cloud.aiplatform.v1beta1.LlmBidiService/BidiGenerateContent"
        val vertex = LiveTranslateConfig(
            catalog = LiveServiceCatalog(geminiProfile(endpoint = vertexEndpoint, modelID = "projects/p/locations/us-central1/publishers/google/models/gemini-live-2.5-flash-native-audio")),
        ).normalized()
        assertEquals(vertexEndpoint, vertex.url())
        assertTrue(GeminiLiveAdapter.usesBearerAuth(vertex.url(), "access-token"))
        assertTrue(GeminiLiveAdapter.usesBearerAuth(aiStudio.url(), "ya29.oauth-token"))
        assertFalse(GeminiLiveAdapter.usesBearerAuth(aiStudio.url(), "AIzaSyMockKey"))

        // Reject query parameters (prevents ?key=secret in saved endpoint).
        for (bad in listOf(
            "${LiveServiceProfile.GEMINI_DEFAULT_ENDPOINT}?key=secret",
            "${LiveServiceProfile.GEMINI_DEFAULT_ENDPOINT}?model=foo",
            "https://generativelanguage.googleapis.com/ws/foo",
            "wss://user:pass@generativelanguage.googleapis.com/ws/foo",
            "wss://generativelanguage.googleapis.com/",
        )) {
            assertRejected("unsafe gemini URL rejected: $bad") {
                LiveTranslateConfig(catalog = LiveServiceCatalog(geminiProfile(endpoint = bad))).url()
            }
        }
    }

    @Test
    fun setupMessageAndModelNormalization() {
        assertEquals("models/gemini-4-live-translate", GeminiLiveAdapter.DEFAULT_MODEL)
        assertEquals("models/gemini-4-live-translate", LiveServiceProfile.GEMINI_DEFAULT_MODEL)

        assertEquals("models/gemini-4-live-translate", GeminiLiveAdapter.normalizedModelName("gemini-4-live-translate"))
        assertEquals("models/gemini-3.5-live-translate-preview", GeminiLiveAdapter.normalizedModelName("gemini-3.5-live-translate-preview"))
        assertEquals("models/gemini-2.5-flash-native-audio-preview-12-2025", GeminiLiveAdapter.normalizedModelName("gemini-2.5-flash-native-audio-preview-12-2025"))
        assertEquals("models/gemini-2.0-flash-exp", GeminiLiveAdapter.normalizedModelName("models/gemini-2.0-flash-exp"))
        val vertexModel = "projects/my-proj/locations/us-central1/publishers/google/models/gemini-live-2.5-flash-native-audio"
        val vertexTranslateModel = "projects/my-proj/locations/us-central1/publishers/google/models/gemini-4-live-translate"
        val vertex4LiveModel = "projects/my-proj/locations/us-central1/publishers/google/models/gemini-4-live"
        val vertex38LiveModel = "projects/my-proj/locations/us-central1/publishers/google/models/gemini-3.8-live"
        assertEquals(vertexModel, GeminiLiveAdapter.normalizedModelName(vertexModel))
        assertEquals(vertexTranslateModel, GeminiLiveAdapter.normalizedModelName(vertexTranslateModel))

        // Model classification across bare, models/, and Vertex AI paths.
        for (dedicated in listOf(
            "gemini-4-live-translate",
            "models/gemini-4-live-translate",
            "gemini-3.5-live-translate-preview",
            "models/gemini-3.5-live-translate-preview",
            vertexTranslateModel,
        )) {
            assertTrue("dedicated translate model recognized: $dedicated", GeminiLiveAdapter.isDedicatedTranslateModel(dedicated))
            assertTrue("dedicated translate model requires AUDIO modality: $dedicated", GeminiLiveAdapter.requiresAudioModality(dedicated))
        }
        for (audioOnlyGeneral in listOf(
            "gemini-4-live",
            "models/gemini-4-live",
            "models/gemini-4-live-preview",
            "models/gemini-4-live-001",
            "models/gemini-4.0-live",
            "models/gemini-4-flash-live",
            "models/gemini-4.0-flash-live-preview",
            "models/gemini-4-pro-live",
            "models/gemini-live-4",
            vertex4LiveModel,
            "projects/my-live-translate-app/locations/us-central1/publishers/google/models/gemini-4-live",
            "models/gemini-3.8-live",
            vertex38LiveModel,
            "models/gemini-3.1-flash-live-preview",
            "gemini-3.1-flash-live-preview",
            "models/gemini-2.5-flash-native-audio-preview-12-2025",
            vertexModel,
        )) {
            assertFalse("general Live model not classified as dedicated translate: $audioOnlyGeneral", GeminiLiveAdapter.isDedicatedTranslateModel(audioOnlyGeneral))
            assertTrue("audio-only general Live model requires AUDIO modality: $audioOnlyGeneral", GeminiLiveAdapter.requiresAudioModality(audioOnlyGeneral))
        }
        for (textCapable in listOf(
            "models/gemini-2.0-flash-exp",
            "models/gemini-2.4-live",
            "models/gemini-2.0-flash-2024-live",
            "models/gemini-40-live",
            "projects/my-4-live-app/locations/us-central1/publishers/google/models/gemini-2.0-flash-exp",
            "projects/my-live-translate-app/locations/us-central1/publishers/google/models/gemini-2.0-flash-exp",
        )) {
            assertFalse("text-capable model not dedicated translate: $textCapable", GeminiLiveAdapter.isDedicatedTranslateModel(textCapable))
            assertFalse("text-capable model supports TEXT modality: $textCapable", GeminiLiveAdapter.requiresAudioModality(textCapable))
        }

        // BCP-47 targetLanguageCode mapping for all app target languages.
        for ((appLang, expectedBCP47) in listOf(
            "zh" to "zh-Hans",
            "zh-CN" to "zh-Hans",
            "zh-TW" to "zh-Hant",
            "en" to "en",
            "ja" to "ja",
            "ko" to "ko",
            "fr" to "fr",
            "de" to "de",
            "es" to "es",
            "ru" to "ru",
        )) {
            assertEquals("targetLanguageCode($appLang)", expectedBCP47, GeminiLiveAdapter.targetLanguageCode(appLang))
        }

        // Dedicated live-translate model uses generationConfig.translationConfig, AUDIO + transcriptions, and omits systemInstruction.
        val dedicatedTextOnly = LiveTranslateConfig(
            catalog = LiveServiceCatalog(geminiProfile()),
            language = "zh",
            audioOutput = false,
        )
        val dedicatedSetup = GeminiLiveAdapter.setupMessage(dedicatedTextOnly).getJSONObject("setup")
        val dedicatedGen = dedicatedSetup.getJSONObject("generationConfig")
        assertEquals("models/gemini-4-live-translate", dedicatedSetup.getString("model"))
        assertEquals("AUDIO", dedicatedGen.getJSONArray("responseModalities").getString(0))
        assertTrue(dedicatedSetup.has("inputAudioTranscription"))
        assertTrue(dedicatedSetup.has("outputAudioTranscription"))
        assertFalse("translationConfig must be under generationConfig, not top-level setup", dedicatedSetup.has("translationConfig"))
        assertFalse("dedicated translate model omits conflicting systemInstruction", dedicatedSetup.has("systemInstruction"))
        val tc = dedicatedGen.getJSONObject("translationConfig")
        assertEquals("zh-Hans", tc.getString("targetLanguageCode"))
        assertFalse(tc.getBoolean("echoTargetLanguage"))

        // General audio-only Live models keep systemInstruction, omit translationConfig, and still request AUDIO + outputAudioTranscription.
        for (generalModel in listOf(
            "models/gemini-4-live",
            "models/gemini-3.8-live",
            "models/gemini-3.1-flash-live-preview",
            "gemini-2.5-flash-native-audio-preview-12-2025",
            vertexModel,
        )) {
            val generalConfig = LiveTranslateConfig(
                catalog = LiveServiceCatalog(geminiProfile(modelID = generalModel)),
                language = "ja",
                audioOutput = false,
            )
            val generalSetup = GeminiLiveAdapter.setupMessage(generalConfig).getJSONObject("setup")
            val generalGen = generalSetup.getJSONObject("generationConfig")
            assertEquals(GeminiLiveAdapter.normalizedModelName(generalModel), generalSetup.getString("model"))
            assertEquals("AUDIO", generalGen.getJSONArray("responseModalities").getString(0))
            assertTrue(generalSetup.has("inputAudioTranscription"))
            assertTrue(generalSetup.has("outputAudioTranscription"))
            assertFalse("general model omits translationConfig ($generalModel)", generalGen.has("translationConfig"))
            assertFalse(generalSetup.has("translationConfig"))
            assertTrue(generalSetup.getJSONObject("systemInstruction").getJSONArray("parts").getJSONObject(0).getString("text").contains("Japanese"))
        }

        // Legacy text-capable model uses TEXT modality + systemInstruction without translationConfig when audioOutput is false.
        val textCapable = LiveTranslateConfig(
            catalog = LiveServiceCatalog(geminiProfile(modelID = "gemini-2.0-flash-exp")),
            language = "zh",
            audioOutput = false,
        )
        val textSetup = GeminiLiveAdapter.setupMessage(textCapable).getJSONObject("setup")
        val textGen = textSetup.getJSONObject("generationConfig")
        assertEquals("models/gemini-2.0-flash-exp", textSetup.getString("model"))
        assertEquals("TEXT", textGen.getJSONArray("responseModalities").getString(0))
        assertTrue(textSetup.has("inputAudioTranscription"))
        assertFalse(textSetup.has("outputAudioTranscription"))
        assertFalse(textGen.has("translationConfig"))
        assertTrue(textSetup.has("systemInstruction"))
    }

    @Test
    fun connectionTestSendsNoAudioAndFinishesCleanly() {
        val probe = Probe()
        assertEquals(AppendResult.CLOSED, probe.client.append(ByteArray(2)))
        probe.connect("/ok")
        probe.waitFor { probe.ready || probe.ended }
        assertTrue("setupComplete received", probe.ready)
        probe.client.finish()
        probe.waitFor { probe.ended }
        assertNull(probe.error)
        assertTrue(probe.events.rows.isEmpty())
    }

    @Test
    fun textModalityNativeAudioTextOnlyAndAudioPlaybackModes() {
        // 1. Non-native-audio model in TEXT modality.
        val textProbe = Probe()
        textProbe.connect("/ok", audio = false, modelID = "gemini-2.0-flash-exp")
        textProbe.waitFor { textProbe.ready || textProbe.ended }
        assertTrue(textProbe.ready)
        assertEquals(AppendResult.SENT, textProbe.client.append(ByteArray(640)))
        textProbe.client.finish()
        textProbe.waitFor { textProbe.ended }
        assertNull(textProbe.error)
        val textRow = textProbe.events.rows.values.single()
        assertEquals("Hello world.", textRow.source.text)
        assertTrue(textRow.source.done)
        assertEquals("你好，世界🌏。", textProbe.events.translation(textRow).text)
        assertTrue(textProbe.events.translation(textRow).done)
        assertEquals(0, textProbe.audioBytes)

        // 2. Native-audio model with audioOutput = false discards inline audio while keeping subtitles.
        val nativeSilent = Probe()
        nativeSilent.connect("/ok", audio = false)
        nativeSilent.waitFor { nativeSilent.ready }
        assertEquals(AppendResult.SENT, nativeSilent.client.append(ByteArray(640)))
        nativeSilent.client.finish()
        nativeSilent.waitFor { nativeSilent.ended }
        assertNull(nativeSilent.error)
        assertEquals(0, nativeSilent.audioBytes)
        val silentRow = nativeSilent.events.rows.values.single()
        assertEquals("Hello world.", silentRow.source.text)
        assertEquals("你好，世界🌏。", nativeSilent.events.translation(silentRow).text)

        // 3. Native-audio model with audioOutput = true in STREAMING and AFTER_FINAL modes (odd-byte PCM split).
        for (timing in listOf(PlaybackTiming.STREAMING, PlaybackTiming.AFTER_FINAL)) {
            val spoken = Probe(timing = timing)
            spoken.connect("/ok", audio = true)
            spoken.waitFor { spoken.ready }
            assertEquals(AppendResult.SENT, spoken.client.append(ByteArray(640)))
            spoken.client.finish()
            spoken.waitFor { spoken.ended }
            assertNull(spoken.error)
            assertNull(spoken.audioError)
            assertEquals("odd-byte PCM16 chunks reassembled ($timing)", 4800, spoken.audioBytes)
            val row = spoken.events.rows.values.single()
            assertEquals("Hello world.", row.source.text)
            assertEquals("你好，世界🌏。", spoken.events.translation(row).text)
        }
    }

    @Test
    fun dedicatedTranslateTargetLanguagesGeneralModelFallbackAndContinuousStreaming() {
        // 1. Verify all 8 app target languages map to valid BCP-47 codes on the wire.
        for ((appLang, expectedBCP47) in listOf(
            "zh" to "zh-Hans", "en" to "en", "ja" to "ja", "ko" to "ko",
            "fr" to "fr", "de" to "de", "es" to "es", "ru" to "ru",
        )) {
            val probe = Probe()
            probe.connect("/expect-lang/$expectedBCP47", audio = false, language = appLang)
            probe.waitFor { probe.ready || probe.ended }
            assertTrue("wire targetLanguageCode verified: $appLang -> $expectedBCP47", probe.ready)
            probe.client.finish()
            probe.waitFor { probe.ended }
            assertNull(probe.error)
        }

        // 2. General audio-only Live models (4-live, 3.8-live, 3.1-flash-live, native-audio, Vertex AI) send systemInstruction
        //    without translationConfig and avoid 1007 in subtitle-only mode.
        val vertexModel = "projects/my-proj/locations/us-central1/publishers/google/models/gemini-live-2.5-flash-native-audio"
        for (compatModel in listOf(
            "models/gemini-4-live",
            "models/gemini-3.8-live",
            "models/gemini-3.1-flash-live-preview",
            "models/gemini-2.5-flash-native-audio-preview-12-2025",
            vertexModel,
        )) {
            val probe = Probe()
            probe.connect("/ok", audio = false, modelID = compatModel)
            probe.waitFor { probe.ready || probe.ended }
            assertTrue("general Live model ready without 1007: $compatModel", probe.ready)
            assertEquals(AppendResult.SENT, probe.client.append(ByteArray(640)))
            probe.client.finish()
            probe.waitFor { probe.ended }
            assertNull("general Live model clean end: $compatModel", probe.error)
            assertEquals(0, probe.audioBytes)
            val row = probe.events.rows.values.single()
            assertEquals("Hello world.", row.source.text)
            assertEquals("你好，世界🌏。", probe.events.translation(row).text)
        }

        // 3. Continuous multi-fragment streaming on dedicated live-translate model in silent & audio modes.
        for (audioMode in listOf(false, true)) {
            val probe = Probe()
            probe.connect("/continuous-stream", audio = audioMode)
            probe.waitFor { probe.ready || probe.ended }
            assertTrue("continuous stream ready (audio=$audioMode)", probe.ready)
            assertEquals(AppendResult.SENT, probe.client.append(ByteArray(640)))
            probe.waitFor { probe.events.rows.values.any { it.source.text == "Good morning." && it.source.done } }
            probe.client.finish()
            probe.waitFor { probe.ended }
            assertNull("continuous stream clean finish (audio=$audioMode)", probe.error)
            assertNull(probe.audioError)
            assertEquals("no ghost rows created (audio=$audioMode)", 2, probe.events.order.size)
            val first = probe.events.rows[probe.events.order[0]]!!
            val second = probe.events.rows[probe.events.order[1]]!!
            assertEquals("Good morning.", first.source.text)
            assertEquals("大家早上好。", probe.events.translation(first).text)
            assertTrue(first.source.done && probe.events.translation(first).done)
            assertEquals("How are you today?", second.source.text)
            assertEquals("你今天怎么样？", probe.events.translation(second).text)
            assertTrue(second.source.done && probe.events.translation(second).done)
            if (audioMode) {
                assertEquals("24 kHz PCM reassembled across 2 continuous turns", 9600, probe.audioBytes)
            } else {
                assertEquals("zero audio playback overhead in subtitle-only mode", 0, probe.audioBytes)
            }
        }
    }

    @Test
    fun bearerAuthAndInterruptedTurnPreserveSubtitles() {
        val bearer = Probe()
        bearer.connect("/bearer", audio = false, key = "ya29.mock-token")
        bearer.waitFor { bearer.ready || bearer.ended }
        assertTrue("Bearer auth succeeded", bearer.ready)
        bearer.client.finish()
        bearer.waitFor { bearer.ended }
        assertNull(bearer.error)

        val interrupted = Probe()
        interrupted.connect("/interrupted", audio = false)
        interrupted.waitFor { interrupted.ready }
        assertEquals(AppendResult.SENT, interrupted.client.append(ByteArray(640)))
        interrupted.waitFor { interrupted.events.rows.values.any { it.source.text == "First part" && !it.source.done } }
        interrupted.client.finish()
        interrupted.waitFor { interrupted.ended }
        assertNull(interrupted.error)
        assertEquals(2, interrupted.events.order.size)
        val first = interrupted.events.rows[interrupted.events.order[0]]!!
        val second = interrupted.events.rows[interrupted.events.order[1]]!!
        assertEquals("First part", first.source.text)
        assertEquals("第一段", interrupted.events.translation(first).text)
        assertFalse(first.source.done)
        assertFalse(interrupted.events.translation(first).done)
        assertTrue(second.source.done && interrupted.events.translation(second).done)
        assertEquals("Second part.", second.source.text)
        assertEquals("第二段。", interrupted.events.translation(second).text)
    }

    @Test
    fun interruptedAndUnacknowledgedTurnsStayDraftsAndDoNotBlockLaterSpeech() {
        for (interrupted in listOf(true, false)) {
            val decoder = GeminiLiveTurnDecoder(audioOutput = true)
            val transcripts = LiveTranslateEvents()
            val delayed = LiveTranslatePlaybackQueue(PlaybackTiming.AFTER_FINAL)
            val inbox = DialogueSpeechInbox()
            val played = mutableListOf<ByteArray>()
            val spoken = mutableListOf<ByteArray>()
            fun feed(events: List<LiveSessionEvent>) {
                for (event in events) {
                    transcripts.apply(event)
                    played += delayed.consume(event, transcripts)
                    when (event) {
                        is LiveSessionEvent.Audio -> inbox.audio(event)
                        is LiveSessionEvent.Link -> inbox.link(event.output, event.source)
                        else -> Unit
                    }
                    inbox.release({ true }) { _, pcm -> spoken += pcm }
                }
            }
            val partial = JSONObject("""{
                "inputTranscription":{"text":"Incomplete"},
                "outputTranscription":{"text":"草稿"},
                "modelTurn":{"parts":[{"inlineData":{"mimeType":"audio/pcm","data":"AQI="}}]}
            }""")
            feed(decoder.decode(partial, 10).events)
            assertTrue(delayed.hasPendingAudio)
            feed(if (interrupted) decoder.decode(JSONObject().put("interrupted", true), 100).events
                 else decoder.discardOpenTurn(100))
            val row = transcripts.rows.values.single()
            assertEquals(LiveTranslateEvents.Part("Incomplete"), row.source)
            assertEquals(LiveTranslateEvents.Part("草稿"), transcripts.translation(row))
            assertFalse(delayed.hasPendingAudio)
            assertTrue(played.isEmpty())
            assertTrue(spoken.isEmpty())
            assertEquals(0, decoder.completedTurns)

            feed(decoder.decode(partial.put("turnComplete", true), 200).events)
            assertEquals(1, decoder.completedTurns)
            assertArrayEquals(byteArrayOf(1, 2), played.single())
            assertArrayEquals(byteArrayOf(1, 2), spoken.single())
        }
    }

    @Test
    fun malformedAudioAndUnsupportedSampleRateWarnWithoutStoppingSubtitles() {
        assertTrue(GeminiLiveAdapter.isSupportedOutputAudioPcmMimeType("audio/pcm"))
        assertTrue(GeminiLiveAdapter.isSupportedOutputAudioPcmMimeType("audio/pcm;rate=24000"))
        assertTrue(GeminiLiveAdapter.isSupportedOutputAudioPcmMimeType("AUDIO/PCM; rate = 24000 ; endian=little"))
        assertFalse(GeminiLiveAdapter.isSupportedOutputAudioPcmMimeType("audio/pcm;rate=16000"))
        assertFalse(GeminiLiveAdapter.isSupportedOutputAudioPcmMimeType("audio/pcm;rate=abc"))
        assertFalse(GeminiLiveAdapter.isSupportedOutputAudioPcmMimeType("audio/wav;rate=24000"))

        for (route in listOf("/bad-audio", "/wrong-audio-rate")) {
            val probe = Probe()
            probe.connect(route, audio = true)
            probe.waitFor { probe.ready }
            assertEquals(AppendResult.SENT, probe.client.append(ByteArray(640)))
            probe.client.finish()
            probe.waitFor { probe.ended }
            assertNull("clean session end ($route)", probe.error)
            assertEquals("invalid audio warning ($route)", LiveMessage.AudioInvalidFormat, probe.audioError)
            assertEquals("no invalid audio played ($route)", 0, probe.audioBytes)
            val row = probe.events.rows.values.single()
            assertEquals("Hello world.", row.source.text)
            assertEquals("你好，世界🌏。", probe.events.translation(row).text)
        }
    }

    @Test
    fun postTurnFinishDistinguishesShortTrailingSilenceFromNewUtterance() {
        // <= 32,000 bytes (<= 1 s) after a completed turn finishes cleanly without false timeout error.
        val shortSilence = Probe(timeoutMs = 150)
        shortSilence.connect("/post-turn-hang")
        shortSilence.waitFor { shortSilence.ready }
        assertEquals(AppendResult.SENT, shortSilence.client.append(ByteArray(640)))
        shortSilence.waitFor { shortSilence.events.rows.values.any { it.source.done } }
        assertEquals(AppendResult.SENT, shortSilence.client.append(ByteArray(32_000)))
        shortSilence.client.finish()
        shortSilence.waitFor { shortSilence.ended }
        assertNull("short trailing silence ends cleanly", shortSilence.error)

        // > 32,000 bytes (> 1 s) after a completed turn uses full finish timeout and reports FinishTimeout.
        val newUtterance = Probe(timeoutMs = 150)
        newUtterance.connect("/post-turn-hang")
        newUtterance.waitFor { newUtterance.ready }
        assertEquals(AppendResult.SENT, newUtterance.client.append(ByteArray(640)))
        newUtterance.waitFor { newUtterance.events.rows.values.any { it.source.done } }
        assertEquals(AppendResult.SENT, newUtterance.client.append(ByteArray(32_640)))
        newUtterance.client.finish()
        newUtterance.waitFor { newUtterance.ended }
        assertEquals(LiveMessage.FinishTimeout, newUtterance.cause.errorMessage)
        assertEquals("你好，世界🌏。", newUtterance.events.translation(newUtterance.events.rows.values.single()).text)
    }

    @Test
    fun failuresAndRateLimitsAreClassifiedSafely() {
        val cases = mapOf(
            "/unauthorized" to Triple(false, EndCause.Kind.OTHER, LiveMessage.AuthError),
            "/forbidden" to Triple(false, EndCause.Kind.OTHER, LiveMessage.AuthError),
            "/http-429" to Triple(true, EndCause.Kind.RATE_LIMITED, LiveMessage.RateLimited),
            "/redirect" to Triple(false, EndCause.Kind.OTHER, LiveMessage.ConnectionLost),
            "/rate-limited" to Triple(true, EndCause.Kind.RATE_LIMITED, LiveMessage.RateLimited),
            "/json-error-auth" to Triple(false, EndCause.Kind.OTHER, LiveMessage.AuthError),
            "/json-error-rate" to Triple(true, EndCause.Kind.RATE_LIMITED, LiveMessage.RateLimited),
            "/close-1007" to Triple(false, EndCause.Kind.OTHER, LiveMessage.ServiceFailed),
            "/timeout" to Triple(false, EndCause.Kind.OTHER, LiveMessage.FinishTimeout),
        )
        for ((route, expected) in cases) {
            val probe = Probe(timeoutMs = 150)
            probe.connect(route)
            probe.waitFor { probe.ready || probe.ended }
            if (probe.ready) {
                probe.client.append(ByteArray(640))
                probe.client.finish()
            }
            probe.waitFor { probe.ended }
            assertNotNull("failure surfaced: $route", probe.error)
            assertFalse("never leaks API key: $route -> ${probe.error}", probe.error!!.contains("mock-gemini"))
            assertFalse("never leaks API key in cause: $route -> ${probe.cause.detail}", probe.cause.detail.contains("mock-gemini"))
            assertEquals("recoverable ($route)", expected.first, probe.recoverable)
            assertEquals("kind ($route)", expected.second, probe.cause.kind)
            assertEquals("error message ($route)", expected.third, probe.cause.errorMessage)
        }
    }

    @Test
    fun liveSessionReconnectsOnDropAndGoAwayUsingProfileTransport() {
        val thread = Executors.newSingleThreadScheduledExecutor()
        val snapshotRef = java.util.concurrent.atomic.AtomicReference(SessionSnapshot())
        val onChunkRef = java.util.concurrent.atomic.AtomicReference<((ByteArray) -> Unit)?>(null)
        val platform = object : SessionPlatform {
            override fun post(block: () -> Unit) = thread.execute(block)
            override fun schedule(delayMs: Long, block: () -> Unit): Cancellable {
                val future = thread.schedule(block, delayMs, TimeUnit.MILLISECONDS)
                return Cancellable { future.cancel(false) }
            }
            override fun transport(configuration: LiveTranslateConfig, listener: LiveTransport.Listener): LiveTransport =
                configuration.profile.transport(listener, thread, allowLocalhost = true)
            override fun startCapture(onChunk: (ByteArray) -> Unit, onError: (String) -> Unit) { onChunkRef.set(onChunk) }
            override fun stopCapture() { onChunkRef.set(null) }
            override fun speech() = object : SpeechOutput {
                override fun start(volume: Float) = Unit
                override fun append(pcm: ByteArray): Boolean = true
                override fun finish(done: () -> Unit) = done()
                override fun stop() = Unit
            }
            override fun sessionActive(active: Boolean) = Unit
        }
        val session = LiveSession(platform) { snapshotRef.set(it) }
        fun waitFor(what: String, condition: (SessionSnapshot) -> Boolean) {
            repeat(1000) {
                if (condition(snapshotRef.get())) return
                Thread.sleep(10)
            }
            error("timed out waiting for $what: ${snapshotRef.get()}")
        }

        val config = LiveTranslateConfig(
            catalog = LiveServiceCatalog(geminiProfile(endpoint = "$base/drop-once/gemini-${System.nanoTime()}")),
        )
        platform.post { session.start(config, "mock-gemini") }
        waitFor("initial ready") { it.state == SessionState.RECORDING }
        onChunkRef.get()!!(ByteArray(640))
        waitFor("reconnect after drop") { it.state == SessionState.RECORDING && it.rows.any { row -> row.marker.isNotEmpty() } }
        onChunkRef.get()!!(ByteArray(640))
        waitFor("second connection partial") { it.rows.any { row -> row.source.contains("Hello") } }
        platform.post { session.stop() }
        waitFor("session idle") { it.state == SessionState.IDLE }
        val finalSnapshot = snapshotRef.get()
        assertEquals("", finalSnapshot.error)
        assertEquals(listOf("Before the break", "", "Hello world."), finalSnapshot.rows.map { it.source })
        assertEquals("你好，世界🌏。", finalSnapshot.rows[2].translation)
        assertTrue(finalSnapshot.rows[2].sourceDone && finalSnapshot.rows[2].translationDone)

        // Verify goAway is reported as recoverable.
        val goAwayProbe = Probe()
        goAwayProbe.connect("/go-away")
        goAwayProbe.waitFor { goAwayProbe.ready }
        goAwayProbe.client.append(ByteArray(640))
        goAwayProbe.waitFor { goAwayProbe.ended }
        assertTrue("goAway should be recoverable", goAwayProbe.recoverable)
        val goAwayRow = goAwayProbe.events.rows.values.single()
        assertEquals("Hello world.", goAwayRow.source.text)
        assertEquals("你好，世界🌏。", goAwayProbe.events.translation(goAwayRow).text)
    }

    @Test
    fun boundedQueueAndSilentCancel() {
        val probe = Probe()
        probe.connect("/ok")
        probe.waitFor { probe.ready }
        assertEquals(AppendResult.FULL, probe.client.append(ByteArray(320_001)))
        assertEquals(AppendResult.SENT, probe.client.append(ByteArray(640)))
        probe.client.cancel()
        Thread.sleep(100)
        val count = probe.callbackCount
        Thread.sleep(200)
        assertEquals(count, probe.callbackCount)
        assertFalse(probe.ended)
        assertEquals(AppendResult.CLOSED, probe.client.append(ByteArray(2)))
    }
}
