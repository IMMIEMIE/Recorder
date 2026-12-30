package com.localrecorder.live

import org.junit.Assert.*
import org.junit.Test

class ConversationSessionTest {
    private class Connection(val listener: LiveTransport.Listener) : LiveTransport {
        lateinit var config: LiveTranslateConfig
        val chunks = mutableListOf<ByteArray>()
        var finishing = false
        override fun connect(configuration: LiveTranslateConfig, key: String) { config = configuration }
        override fun append(pcm: ByteArray): AppendResult { chunks += pcm; return AppendResult.SENT }
        override val queuedAudioBytes = 0
        override fun finish() { finishing = true }
        override fun cancel() {}
        fun words(id: String, start: Int, source: String, translation: String) {
            listener.onEvent(LiveSessionEvent.SpeechStart(id, start, null))
            listener.onEvent(LiveSessionEvent.Link(id, "$id-out", null))
            listener.onEvent(LiveSessionEvent.Text(id, source, true, true, null))
            listener.onEvent(LiveSessionEvent.Text("$id-out", translation, false, true, null))
            listener.onEvent(LiveSessionEvent.SpeechEnd(start + 200, null))
        }
        fun partial(id: String, start: Int, source: String, translation: String = "") {
            listener.onEvent(LiveSessionEvent.SpeechStart(id, start, null))
            listener.onEvent(LiveSessionEvent.Link(id, "$id-out", null))
            listener.onEvent(LiveSessionEvent.Text(id, source, true, false, null))
            if (translation.isNotEmpty()) {
                listener.onEvent(LiveSessionEvent.Text("$id-out", translation, false, false, null))
            }
        }
        fun sourceOnly(id: String, start: Int, source: String) {
            listener.onEvent(LiveSessionEvent.SpeechStart(id, start, null))
            listener.onEvent(LiveSessionEvent.Link(id, "$id-out", null))
            listener.onEvent(LiveSessionEvent.Text(id, source, true, true, null))
        }
        fun finalTranslation(id: String, translation: String, end: Int) {
            listener.onEvent(LiveSessionEvent.Text("$id-out", translation, false, true, null))
            listener.onEvent(LiveSessionEvent.SpeechEnd(end, null))
        }
        fun sound(id: String, value: Byte) {
            listener.onEvent(LiveSessionEvent.Audio("$id-out", byteArrayOf(value, value), false, null))
            listener.onEvent(LiveSessionEvent.Audio("$id-out", null, true, null))
        }
    }

    private class Device(
        val loudspeaker: Boolean = true,
        val classifier: (String, String, String, (Map<String, Double>) -> Unit) -> Unit = { _, _, _, done -> done(emptyMap()) },
    ) : SessionPlatform {
        private data class Timer(val at: Long, val task: () -> Unit)
        private val timers = mutableListOf<Timer>()
        private var now = 0L
        val sockets = mutableListOf<Connection>()
        val played = mutableListOf<Byte>()
        val service = mutableListOf<Boolean>()
        var hardwareGate: Boolean? = null
        var onDrained: (() -> Unit)? = null
        var writeFailed: (() -> Unit)? = null
        var capture: ((ByteArray) -> Unit)? = null
        var starts = 0
        var stops = 0
        val engine = ConversationSession(this, classifier, { loudspeaker }) {}
        override fun elapsedMs() = now
        override fun post(block: () -> Unit) = block()
        override fun schedule(delayMs: Long, block: () -> Unit): Cancellable {
            val timer = Timer(now + delayMs, block)
            timers += timer
            return Cancellable { timers.remove(timer) }
        }
        fun advance(ms: Long) {
            val end = now + ms
            while (true) {
                val timer = timers.filter { it.at <= end }.minByOrNull { it.at } ?: break
                timers.remove(timer)
                now = timer.at
                timer.task()
            }
            now = end
        }
        override fun transport(configuration: LiveTranslateConfig, listener: LiveTransport.Listener): LiveTransport =
            Connection(listener).also(sockets::add)
        override fun startCapture(onChunk: (ByteArray) -> Unit, onError: (String) -> Unit) { starts++; capture = onChunk }
        override fun stopCapture() { stops++; capture = null }
        override fun speech() = object : SpeechOutput {
            override val microphoneMayHearPlayback get() = hardwareGate
            override fun start(volume: Float) {}
            override fun append(pcm: ByteArray): Boolean { played += pcm.first(); return true }
            override fun finish(done: () -> Unit) { onDrained = done }
            override fun setWriteFailureListener(failed: () -> Unit) { writeFailed = failed }
            override fun stop() {}
        }
        override fun sessionActive(active: Boolean) { service += active }
        fun begin(
            voice: Boolean = false,
            dialogue: Boolean = true,
            languageA: String = "zh",
            languageB: String = "en",
            baseConfig: LiveTranslateConfig = LiveTranslateConfig(language = languageB, audioOutput = voice),
        ) {
            engine.configure(dialogue, languageA, languageB, languageB)
            engine.start(baseConfig.copy(audioOutput = voice), "mock-only")
            sockets.forEach { it.listener.onReady() }
            speak()
        }
        fun speak() { capture!!(ByteArray(3200) { 7 }) }
    }

    @Test fun routesBothDirectionsMergesReversedLaneOrderAndKeepsDualTranslationsForUnknown() {
        val d = Device()
        d.begin()
        val (a, b) = d.sockets
        assertEquals(listOf("zh", "en"), d.sockets.map { it.config.language })
        assertEquals(1, d.starts)
        assertEquals(1, a.chunks.size)
        assertEquals(1, b.chunks.size)
        b.words("b1", 10, "你好", "Hello!")
        val key = d.engine.snapshot.rows.single().key
        a.words("a1", 0, "你好", "你好")
        a.words("a2", 400, "Good evening", "晚上好")
        b.words("b2", 415, "Good evening", "Good evening")
        b.words("b3", 1200, "42", "forty-two")
        a.words("a3", 1202, "42", "四十二")
        val rows = d.engine.snapshot.rows
        assertEquals(key, rows.first().key)
        assertEquals(listOf("A", "B", "unknown"), rows.map { it.speaker })
        assertEquals(listOf("zh", "en", null), rows.map { it.sourceLanguage })
        // #86: unknown retains both translations and uses A as primary perspective when non-empty.
        assertEquals(listOf("en", "zh", "zh"), rows.map { it.targetLanguage })
        assertEquals(listOf("Hello!", "晚上好", "四十二"), rows.map { it.translation })
        assertEquals("四十二", rows.last().translationA)
        assertEquals("forty-two", rows.last().translationB)
        assertTrue(rows.last().translationADone)
        assertTrue(rows.last().translationBDone)

        d.engine.stop()
        assertTrue(d.sockets.all { it.finishing })
        assertEquals(SessionState.FINISHING, d.engine.snapshot.state)
        b.listener.onEnd(null, false)
        assertEquals(SessionState.FINISHING, d.engine.snapshot.state)
        a.listener.onEnd(null, false)
        assertEquals(SessionState.IDLE, d.engine.snapshot.state)
        assertEquals(listOf(true, false), d.service)
        assertEquals(1, d.stops)
        assertEquals(rows, d.engine.snapshot.rows)
    }

    @Test fun quarantinesAudioUntilBothLanesAgreeAndMutesOnlyTheLoudspeakerInterval() {
        for (gate in listOf(true, false)) {
            val d = Device(loudspeaker = gate)
            d.begin(voice = true)
            val (a, b) = d.sockets
            // Out-of-order audio, prior to linking or source-language identification.
            b.sound("b1", 2)
            a.sound("a1", 1)
            b.words("b1", 10, "你好", "Hello")
            assertTrue(d.played.isEmpty())
            a.words("a1", 0, "你好", "你好")
            assertEquals(listOf<Byte>(2), d.played)
            d.speak()
            assertEquals(if (gate) 0 else 7, a.chunks.last().first().toInt())
            d.hardwareGate = !gate
            d.speak()
            assertEquals(if (gate) 7 else 0, b.chunks.last().first().toInt())
            d.onDrained!!.invoke()
            d.speak()
            assertEquals(7, a.chunks.last().first().toInt())
            b.sound("b2", 3)
            a.sound("a2", 4)
            b.words("b2", 800, "好", "Good")
            a.words("a2", 805, "Good", "好")
            // Conflicted turn keeps both translations for #86 display but NEVER plays audio.
            assertEquals(listOf<Byte>(2), d.played)
            val conflicted = d.engine.snapshot.rows.last()
            assertEquals("unknown", conflicted.speaker)
            assertEquals("好", conflicted.translationA)
            assertEquals("Good", conflicted.translationB)
            assertEquals("好", conflicted.translation)
            assertEquals("zh", conflicted.targetLanguage)
        }
    }

    @Test fun thirdLanguageRetainsDualTranslationsAndNeverPlaysAudio() {
        val d = Device(
            classifier = { text, _, _, done ->
                done(
                    when {
                        "meeting" in text || "北京" in text -> mapOf("en" to 0.98)
                        else -> emptyMap()
                    },
                )
            },
        )
        d.begin(voice = true, languageA = "zh", languageB = "ja")
        val (a, b) = d.sockets

        // Case #13: Pure English in zh <-> ja
        a.sound("a1", 11)
        b.sound("b1", 12)
        a.words("a1", 100, "The meeting will start tomorrow morning.", "会议将于明天早上开始。")
        b.words("b1", 110, "The meeting will start tomorrow morning.", "会議は明日の朝始まります。")

        // Case #8: English matrix with minor Chinese words in zh <-> ja
        a.sound("a2", 21)
        b.sound("b2", 22)
        a.words("a2", 600, "I went to 北京 yesterday", "我昨天去了北京")
        b.words("b2", 610, "I went to 北京 yesterday", "昨日北京に行きました")

        assertTrue("Third-language utterances must never play TTS", d.played.isEmpty())
        val rows = d.engine.snapshot.rows
        assertEquals(2, rows.size)

        assertEquals("unknown", rows[0].speaker)
        assertEquals("en", rows[0].sourceLanguage)
        assertEquals("会议将于明天早上开始。", rows[0].translationA)
        assertEquals("会議は明日の朝始まります。", rows[0].translationB)
        assertEquals("会议将于明天早上开始。", rows[0].translation)
        assertEquals("zh", rows[0].targetLanguage)

        assertEquals("unknown", rows[1].speaker)
        assertEquals("en", rows[1].sourceLanguage)
        assertEquals("我昨天去了北京", rows[1].translationA)
        assertEquals("昨日北京に行きました", rows[1].translationB)
        assertEquals("我昨天去了北京", rows[1].translation)
        assertEquals("zh", rows[1].targetLanguage)
    }

    @Test fun tieBreakerQuarantinesAudioUntilBothTranslationsFinalizeAndPlaysOnlyWinningLane() {
        val d = Device(
            classifier = { text, _, _, done ->
                done(
                    when (text) {
                        "今天开会" -> mapOf("zh" to 0.48, "ja" to 0.46)
                        "大丈夫" -> mapOf("zh" to 0.46, "ja" to 0.44)
                        else -> emptyMap()
                    },
                )
            },
        )
        d.begin(voice = true, languageA = "zh", languageB = "ja")
        val (a, b) = d.sockets

        // Case #12 (T1 Gemini no-echo): audio arrives before final translation text
        a.sound("a1", 31)
        b.sound("b1", 32)
        a.sourceOnly("a1", 100, "今天开会")
        b.sourceOnly("b1", 105, "今天开会")
        assertTrue("Must defer audio until T1 translations finalize", d.played.isEmpty())
        a.finalTranslation("a1", "", 300)
        assertTrue("Must wait for both lanes' translations", d.played.isEmpty())
        b.finalTranslation("b1", "今日は会議があります", 300)
        assertEquals(listOf<Byte>(32), d.played)
        d.onDrained!!.invoke()

        // Case #9c (T2 echo vs rewrite): audio arrives before final translation text
        a.sound("a2", 41)
        b.sound("b2", 42)
        a.sourceOnly("a2", 800, "大丈夫")
        b.sourceOnly("b2", 810, "大丈夫")
        assertEquals(listOf<Byte>(32), d.played)
        a.finalTranslation("a2", "没关系", 1000)
        b.finalTranslation("b2", "大丈夫", 1000)
        assertEquals(listOf<Byte>(32, 41), d.played)

        val rows = d.engine.snapshot.rows
        assertEquals(listOf("A", "B"), rows.map { it.speaker })
        assertEquals(listOf("zh", "ja"), rows.map { it.sourceLanguage })
        assertEquals(listOf("今日は会議があります", "没关系"), rows.map { it.translation })
    }

    @Test fun streamingCodeSwitchingAndDualLaneFusionAvoidUnknownFlicker() {
        val d = Device(
            classifier = { text, _, _, done ->
                done(
                    when (text) {
                        "这个PR你review了吗" -> mapOf("zh" to 0.54, "en" to 0.43)
                        "这个 PR 你 review 了 吗" -> mapOf("en" to 0.51, "zh" to 0.46)
                        else -> emptyMap()
                    },
                )
            },
        )
        d.begin(voice = true, languageA = "zh", languageB = "en")
        val (a, b) = d.sockets

        // Partial mixed-script Chinese immediately resolves as A without unknown flicker
        a.partial("a1", 100, "这个 PR 你", "")
        assertEquals("A", d.engine.snapshot.rows.single().speaker)
        assertEquals("zh", d.engine.snapshot.rows.single().sourceLanguage)

        // Finalize with minor ASR difference across lanes (Case #10)
        a.sound("a1", 51)
        b.sound("b1", 52)
        a.words("a1", 100, "这个PR你review了吗", "这个PR你review了吗")
        b.words("b1", 115, "这个 PR 你 review 了 吗", "Have you reviewed this PR?")
        val row = d.engine.snapshot.rows.single()
        assertEquals("A", row.speaker)
        assertEquals("zh", row.sourceLanguage)
        assertEquals("Have you reviewed this PR?", row.translation)
        assertEquals(listOf<Byte>(52), d.played)
    }

    @Test fun classifierTimeoutCannotReleaseThirdLanguageAudio() {
        val callbacks = mutableListOf<(Map<String, Double>) -> Unit>()
        val d = Device(classifier = { _, _, _, done -> callbacks += done })
        d.begin(voice = true, languageA = "zh", languageB = "en")
        val (a, b) = d.sockets
        a.sound("a1", 61)
        b.sound("b1", 62)
        a.words("a1", 100, "Bonjour", "你好")
        b.words("b1", 110, "Bonjour", "Hello")
        d.engine.stop()
        a.listener.onEnd(null, false)
        b.listener.onEnd(null, false)
        d.advance(2_000)
        callbacks.forEach { it(mapOf("fr" to 0.99)) }
        assertTrue(d.played.isEmpty())
    }

    @Test fun slowClassifierTimeoutSettlesWithUpgradedScriptRules() {
        val pending = mutableListOf<(Map<String, Double>) -> Unit>()
        val d = Device(classifier = { _, _, _, done -> pending += done })
        d.begin(voice = false, languageA = "zh", languageB = "en")
        val (a, b) = d.sockets
        a.words("a1", 100, "API 的 latency 太高了", "API 的 latency 太高了")
        b.words("b1", 110, "API 的 latency 太高了", "The API latency is too high")
        d.engine.stop()
        a.listener.onEnd(null, false)
        b.listener.onEnd(null, false)
        assertEquals(SessionState.FINISHING, d.engine.snapshot.state)
        d.advance(2_000)
        assertEquals(SessionState.IDLE, d.engine.snapshot.state)
        val row = d.engine.snapshot.rows.single()
        assertEquals("A", row.speaker)
        assertEquals("zh", row.sourceLanguage)
        assertEquals("The API latency is too high", row.translation)
    }

    @Test fun volcAstDialogueSetsDirectedSourceLanguageAndPreservesExplicitZhenForZhEn() {
        // Auto sourceLanguage on zh <-> ja -> directed from/to
        val d1 = Device()
        val volcAuto = LiveTranslateConfig(catalog = LiveServiceCatalog(LiveServiceProfile.seedLiveInterpret(sourceLanguage = "")), language = "ja")
        d1.begin(voice = false, dialogue = true, languageA = "zh", languageB = "ja", baseConfig = volcAuto)
        assertEquals(listOf("zh", "ja"), d1.sockets.map { it.config.language })
        assertEquals(listOf("ja", "zh"), d1.sockets.map { it.config.profile.sourceLanguage })
        // Updating local preferences (volume) preserves directed sourceLanguage without replacing sockets
        d1.engine.updatePreferences(volcAuto.copy(volume = 0.5f), true)
        assertEquals(2, d1.sockets.size)
        assertEquals(listOf("ja", "zh"), d1.sockets.map { it.config.profile.sourceLanguage })

        // Explicit zhen on zh <-> en -> preserved on both lanes
        val d2 = Device()
        val volcZhen = LiveTranslateConfig(catalog = LiveServiceCatalog(LiveServiceProfile.seedLiveInterpret(sourceLanguage = "zhen")), language = "en")
        d2.begin(voice = false, dialogue = true, languageA = "zh", languageB = "en", baseConfig = volcZhen)
        assertEquals(listOf("zh", "en"), d2.sockets.map { it.config.language })
        assertEquals(listOf("zhen", "zhen"), d2.sockets.map { it.config.profile.sourceLanguage })
    }

    @Test fun secondLaneInitialRateLimitRetriesWithoutStoppingHealthyPeer() {
        val d = Device()
        d.engine.configure(true, "zh", "en", "en")
        d.engine.start(LiveTranslateConfig(language = "en"), "mock-only")
        val (a, b) = d.sockets
        a.listener.onReady()
        b.listener.onEnd("限流", true, EndCause(EndCause.Kind.RATE_LIMITED, "1007"))
        d.speak()
        a.words("live", 0, "Hello", "你好")
        assertEquals(SessionState.RECORDING, d.engine.snapshot.state)
        assertEquals("你好", d.engine.snapshot.rows.single { it.speaker == "B" }.translation)
        d.advance(19_999)
        assertEquals(2, d.sockets.size)
        d.advance(1)
        assertEquals(3, d.sockets.size)
        assertEquals("en", d.sockets.last().config.language)
        assertFalse(a.finishing)
        assertEquals(1, d.starts)
    }

    @Test fun changedDialogueLanguageMarksOnlyFirstAffectedTranslation() {
        val d = Device()
        d.begin()
        d.engine.configure(true, "zh", "ja", "en")
        d.advance(1000)
        val (a, b) = d.sockets.takeLast(2)
        a.listener.onReady()
        b.listener.onReady()
        d.sockets.take(2).forEach { it.listener.onEnd(null, false) }
        d.speak()
        a.words("a0", 0, "こんにちは", "你好")
        b.words("b0", 0, "こんにちは", "こんにちは")
        a.words("a1", 1000, "你说中文", "你说中文")
        b.words("b1", 1000, "你说中文", "中国語")
        assertNull(d.engine.snapshot.rows.first { it.source == "こんにちは" }.languageSwitch)
        d.engine.configure(true, "en", "ja", "en")
        d.advance(1000)
        val (other, jp) = d.sockets.takeLast(2)
        other.listener.onReady()
        jp.listener.onReady()
        a.listener.onEnd(null, false)
        b.listener.onEnd(null, false)
        d.speak()
        repeat(2) { i ->
            other.words("e$i", i * 500, "こんにちは", "hello")
            jp.words("j$i", i * 500, "こんにちは", "こんにちは")
        }
        val final = d.engine.snapshot.rows.filter { it.translation == "hello" }
        assertEquals(listOf("English", null), final.map { it.languageSwitch })
        assertEquals(1, d.starts)
    }

    @Test fun oneLaneRecoveringLeavesOtherUsableAndModeSwitchKeepsMicAndOldTail() {
        val d = Device()
        d.begin()
        val (a, b) = d.sockets
        b.listener.onEnd("限流", true, EndCause(EndCause.Kind.RATE_LIMITED, "1007"))
        assertEquals(SessionState.RECORDING, d.engine.snapshot.state)
        a.words("alone", 100, "Good", "好")
        assertEquals("好", d.engine.snapshot.rows.first { it.speaker == "B" }.translation)
        d.engine.configure(false, "zh", "en", "ja")
        d.engine.configure(false, "zh", "en", "fr")
        d.advance(999)
        assertEquals(2, d.sockets.size)
        // The shared rate limit delays the new lane. The old lane drains instead of dropping its final text.
        d.advance(1)
        a.words("tail", 900, "Bye", "再见")
        a.listener.onEnd(null, false)
        d.advance(20_000)
        assertEquals(3, d.sockets.size)
        val normal = d.sockets.last()
        normal.listener.onReady()
        normal.words("n", 100, "Bonjour", "Salut")
        assertEquals("fr", normal.config.language)
        assertEquals(1, d.starts)
        assertEquals(0, d.stops)
        assertEquals(listOf(true), d.service)
        assertTrue(d.engine.snapshot.rows.any { it.translation == "再见" && it.targetLanguage == "zh" })
        assertTrue(d.engine.snapshot.rows.any { it.translation == "Salut" && it.targetLanguage == "fr" })
    }

    private fun Device.dialogueTurn(n: Int, start: Int = n * 600, seconds: Int = 0) {
        val (a, b) = sockets
        a.words("a$n", start, "你好$n", "你好$n")
        b.words("b$n", start + 10, "你好$n", "Hello $n")
        if (seconds == 0) b.sound("b$n", n.toByte())
        else {
            val samples = ByteArray(48_000 * seconds) { n.toByte() }
            b.listener.onEvent(LiveSessionEvent.Audio("b$n-out", samples, false, null))
            b.listener.onEvent(LiveSessionEvent.Audio("b$n-out", null, true, null))
        }
    }

    @Test fun newestTwoWaitWhileCurrentFinishesAndStaleAudioNeverStarts() {
        val d = Device()
        d.begin(voice = true)
        repeat(11) { d.dialogueTurn(it + 1, seconds = 3) }
        assertEquals(listOf<Byte>(1), d.played)
        assertEquals(2, d.engine.pendingDialogueSpeechCount)
        assertEquals(11, d.engine.snapshot.rows.count { it.translationDone })
        d.advance(3_000)
        d.onDrained!!.invoke()
        assertEquals(listOf<Byte>(1, 10), d.played)
        d.advance(3_000)
        d.onDrained!!.invoke()
        assertEquals(listOf<Byte>(1, 10), d.played)
        assertEquals(0, d.engine.pendingDialogueSpeechCount)
        d.dialogueTurn(12)
        assertEquals(listOf<Byte>(1, 10, 12), d.played)
    }

    @Test fun lateEarlierAudioIsDiscardedEvenWhenLessThanFiveSecondsOld() {
        val d = Device()
        d.begin(voice = true)
        val (a, b) = d.sockets
        b.words("b1", 10, "你好", "Hello")
        b.sound("b1", 1)
        d.dialogueTurn(2)
        d.onDrained!!.invoke()
        a.words("a1", 0, "你好", "你好")
        b.sound("b1", 1)
        b.sound("b2", 2)
        assertEquals(listOf<Byte>(2), d.played)
        assertEquals(listOf("Hello", "Hello 2"), d.engine.snapshot.rows.map { it.translation })
    }

    @Test fun freshnessUsesCaptureEndAndMissingEndFallsBackToFirstFinal() {
        for (late in listOf(0L, 1L)) {
            val d = Device()
            d.begin(voice = true)
            val (a, b) = d.sockets
            a.partial("a", 0, "你好")
            b.partial("b", 0, "你好")
            d.advance(8_000)
            for ((socket, id) in listOf(a to "a", b to "b")) {
                // First 100 ms chunk was captured at -100, so 8100 maps to 8000.
                socket.listener.onEvent(LiveSessionEvent.SpeechEnd(8_100, null, id))
            }
            d.advance(1_000)
            a.sourceOnly("a", 0, "你好")
            b.sourceOnly("b", 0, "你好")
            d.advance(4_000 + late)
            b.sound("b", 1)
            assertEquals(if (late == 0L) listOf<Byte>(1) else emptyList(), d.played)
        }
        val d = Device()
        d.begin(voice = true)
        val (a, b) = d.sockets
        a.sourceOnly("a", 0, "你好")
        b.sourceOnly("b", 0, "你好")
        d.advance(20_000)
        b.sound("b", 1)
        assertTrue(d.played.isEmpty())
    }

    @Test fun missingFinalSettlesOnlyInPresentationAndLateFinalUsesSameKey() {
        for (voice in listOf(true, false)) {
            val d = Device()
            d.begin(voice = voice)
            val (a, b) = d.sockets
            a.partial("a", 0, "你好", "你好")
            b.partial("b", 10, "你好", "Hel")
            val key = d.engine.snapshot.rows.single().key
            d.advance(1_000)
            d.dialogueTurn(2)
            d.advance(1_999)
            assertFalse(d.engine.snapshot.rows.first().dialogueSettled)
            d.advance(1)
            val old = d.engine.snapshot.rows.first()
            assertTrue(old.dialogueSettled)
            assertFalse(old.translationDone)
            assertEquals("Hel", old.translation)
            a.words("a", 0, "你好", "你好")
            b.words("b", 10, "你好", "Hello")
            val revised = d.engine.snapshot.rows.first()
            assertEquals(key, revised.key)
            assertEquals("Hello", revised.translation)
            assertTrue(revised.translationDone)
            assertEquals(2, d.engine.snapshot.rows.size)
        }
    }

    @Test fun writerFailureTimeoutAndStopReleasePlaybackWithoutResurrectingOldClips() {
        val d = Device()
        d.begin(voice = true)
        d.dialogueTurn(1)
        val oldDone = d.onDrained!!
        d.dialogueTurn(2)
        d.writeFailed!!.invoke()
        assertEquals(listOf<Byte>(1, 2), d.played)
        oldDone()
        assertTrue(d.engine.snapshot.playing)
        d.advance(2_100)
        assertFalse(d.engine.snapshot.playing)
        d.dialogueTurn(3)
        d.dialogueTurn(4)
        d.engine.stop()
        d.onDrained!!.invoke()
        assertFalse(d.engine.snapshot.playing)
        assertEquals(listOf<Byte>(1, 2, 3), d.played)
    }

    @Test fun oversizedUnlinkedAudioDoesNotStopFutureTurnsOrPlayEvictedSuffix() {
        val d = Device()
        d.begin(voice = true)
        val b = d.sockets[1]
        val packet = LiveSessionEvent.Audio("b1-out", ByteArray(MAX_PENDING_SPEECH_BYTES), false, null)
        b.listener.onEvent(packet)
        b.listener.onEvent(packet.copy(samples = byteArrayOf(9, 9)))
        d.dialogueTurn(1)
        d.dialogueTurn(2)
        assertEquals(listOf<Byte>(2), d.played)
    }

    @Test fun disconnectOrLanguageChangeDoesNotReplayPreviousAudio() {
        for (disconnect in listOf(true, false)) {
            val d = Device()
            d.begin(voice = true)
            d.dialogueTurn(1, seconds = 3)
            d.dialogueTurn(2)
            val oldDone = d.onDrained!!
            if (disconnect) {
                d.sockets[1].listener.onEnd("offline", true)
            } else {
                d.engine.configure(true, "zh", "ja", "ja")
                d.advance(1_000)
            }
            oldDone()
            assertEquals(0, d.engine.pendingDialogueSpeechCount)
            assertEquals(listOf<Byte>(1), d.played)
            assertTrue(d.engine.snapshot.rows.any { it.translation == "Hello 2" })
        }
    }

    @Test fun discardedDraftStopsWaitingEvenWithoutTranslatedAudio() {
        val d = Device()
        d.begin(voice = false)
        val a = d.sockets.first()
        a.partial("draft", 0, "你好", "Hel")
        a.listener.onEvent(LiveSessionEvent.SpeechEnd(100, null, "draft", discarded = true))
        assertTrue(d.engine.snapshot.rows.single().dialogueSettled)
        assertFalse(d.engine.snapshot.rows.single().translationDone)
    }

    @Test fun equalCaptureOffsetsStillPairInLaneOrder() {
        val d = Device()
        d.begin(voice = true)
        val (a, b) = d.sockets
        a.words("a1", 100, "你好", "你好")
        a.words("a2", 100, "再见", "再见")
        b.words("b1", 100, "你好", "Hello")
        b.words("b2", 100, "再见", "Bye")
        b.sound("b1", 1)
        b.sound("b2", 2)
        d.onDrained!!.invoke()
        assertEquals(listOf("你好" to "Hello", "再见" to "Bye"), d.engine.snapshot.rows.map { it.source to it.translation })
        assertEquals(listOf<Byte>(1, 2), d.played)
    }
}
