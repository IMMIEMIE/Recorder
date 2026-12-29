package com.localrecorder.live

import org.junit.Assert.*
import org.junit.Test

class DialogueTurnsTest {
    @Test
    fun pairsNearbyStartsWithoutStealingTheNextTurnAndKeepsTheSurvivingLane() {
        val left = listOf(
            DialogueUtterance(930, "短句", "短句", "zh"),
            DialogueUtterance(1000, "你好", "你好", "zh"),
            DialogueUtterance(5000, "42", "四十二", null),
        )
        val right = listOf(
            DialogueUtterance(4020, "こんにちは", "こんにちは", "ja"),
            DialogueUtterance(1010, "您好", "こんにちは", "zh"),
            DialogueUtterance(5050, "42", "四十二", null),
        )
        val turns = DialogueTurns.align(left, right, "zh", "ja")
        assertEquals(listOf(930L, 1000L, 4020L, 5000L), turns.map { it.startMs })
        assertEquals(listOf("A", "A", "B", "unknown"), turns.map { it.speaker })
        // #86: unknown preserves both translations and uses A as primary perspective when non-empty.
        assertEquals(listOf("", "こんにちは", "", "四十二"), turns.map { it.translation })
        assertEquals(listOf("zh", "zh", "ja", null), turns.map { it.sourceLanguage })
        assertEquals(listOf("ja", "ja", "zh", "zh"), turns.map { it.targetLanguage })
        assertEquals("四十二", turns.last().translationA)
        assertEquals("四十二", turns.last().translationB)
        assertTrue(turns.last().translationADone)
        assertTrue(turns.last().translationBDone)
        assertEquals(listOf("短句", "你好", "こんにちは", "42"), turns.map { it.source })

        val disputed = DialogueTurns.align(left.take(1), listOf(right[1].copy(sourceLanguage = "ja")), "zh", "ja").single()
        assertEquals("unknown", disputed.speaker)
        assertNull(disputed.sourceLanguage)
        assertEquals("短句", disputed.translationA)
        assertEquals("こんにちは", disputed.translationB)
        assertEquals("短句", disputed.translation)
        assertEquals("zh", disputed.targetLanguage)

        val swapped = DialogueTurns.align(right, left, "ja", "zh")
        assertEquals(listOf("B", "B", "A", "unknown"), swapped.map { it.speaker })
        assertEquals(turns.map { it.translation }, swapped.map { it.translation })
    }

    @Test
    fun scriptProfileAndScriptLanguageCoverMatrixAndMixedScriptRules() {
        assertEquals("zh", DialogueTurns.scriptLanguage("下午好", "en", "zh"))
        assertEquals("ja", DialogueTurns.scriptLanguage("今日は雨です。", "zh", "ja"))
        assertEquals("en", DialogueTurns.scriptLanguage("Hello!", "en", "zh"))
        assertNull(DialogueTurns.scriptLanguage("東京", "zh", "ja"))
        assertNull(DialogueTurns.scriptLanguage("Bonjour", "fr", "en"))
        assertNull(DialogueTurns.scriptLanguage("42", "en", "zh"))

        // Han matrix with embedded English terms
        assertEquals("zh", DialogueTurns.scriptLanguage("这个 PR 你 review 了吗？", "zh", "en"))
        assertEquals("zh", DialogueTurns.scriptLanguage("用 Cursor 和 React 改一下这个 API 的 latency", "zh", "en"))
        assertEquals("zh", DialogueTurns.scriptLanguage("API 的 latency 太高了", "zh", "en"))
        assertEquals("zh", DialogueTurns.scriptLanguage("把那个 PDF 发我微信", "zh", "en"))
        assertTrue(DialogueTurns.isNonLatinMatrixScript("用 Cursor 和 React 改一下这个 API 的 latency", "zh", "en"))
        assertFalse(DialogueTurns.isNonLatinMatrixScript("Hello!", "zh", "en"))

        // Modern speech: pure Han in zh <-> ko resolves to zh; Hangul resolves to ko.
        assertEquals("zh", DialogueTurns.scriptLanguage("今天天气很好", "zh", "ko"))
        assertEquals("ko", DialogueTurns.scriptLanguage("이 API 응답이 느려요", "zh", "ko"))
        assertTrue(DialogueTurns.isNonLatinMatrixScript("이 API 응답이 느려요", "zh", "ko"))

        // Kana matrix with prolonged sound mark ー (U+30FC) and English terms
        val jaProfile = DialogueTurns.scriptProfile("React でページを作る")
        assertEquals(0, jaProfile.other)
        assertTrue(jaProfile.isKanaMatrix)
        assertEquals("ja", DialogueTurns.scriptLanguage("React でページを作る", "zh", "ja"))
        assertEquals("ja", DialogueTurns.scriptLanguage("この API のレスポンスが遅い", "zh", "ja"))

        // Cyrillic matrix
        assertEquals("ru", DialogueTurns.scriptLanguage("Привет мир API", "en", "ru"))
        assertTrue(DialogueTurns.isNonLatinMatrixScript("Привет мир API", "en", "ru"))

        // Counter-example: English matrix with minor Chinese words must NOT be Han matrix
        val enWithZh = DialogueTurns.scriptProfile("I went to 北京 yesterday")
        assertFalse(enWithZh.isHanMatrix)
        assertTrue(enWithZh.isLatinMatrix)
        assertEquals("en", DialogueTurns.scriptLanguage("I went to 北京 yesterday", "zh", "en"))
        assertFalse(DialogueTurns.isNonLatinMatrixScript("I went to 北京 yesterday", "zh", "en"))
        assertNull(DialogueTurns.scriptLanguage("I went to 北京 yesterday", "zh", "ja"))
    }

    @Test
    fun normalizeHypothesesMergesSubtagsCapsAtOneAndFiltersUnd() {
        val normalized = DialogueTurns.normalizeHypotheses(
            mapOf("zh-Hans" to 0.65, "zh_Hant" to 0.50, "EN-US" to 0.12, "und" to 0.90, "fr" to -0.1, "de" to Double.NaN),
        )
        assertEquals(1.0, normalized["zh"]!!, 1e-9)
        assertEquals(0.12, normalized["en"]!!, 1e-9)
        assertFalse("und" in normalized)
        assertFalse("fr" in normalized)
        assertFalse("de" in normalized)
    }

    @Test
    fun classifyWithMatrixSliceSupplementsMixedCjkAndNeverSlicesEnglishMatrix() {
        val calls = mutableListOf<String>()
        val resultZh = DialogueTurns.classifyWithMatrixSlice("用 React 写页面") { sample ->
            calls += sample
            if ("React" in sample) mapOf("en" to 0.62, "zh" to 0.33, "ja" to 0.01)
            else mapOf("zh-Hans" to 0.96, "ja" to 0.03)
        }
        assertEquals(listOf("用 React 写页面", "用 写页面"), calls)
        assertEquals(0.96, resultZh["zh"]!!, 1e-9)

        // Low-confidence slice falls back to full distribution
        val lowSlice = DialogueTurns.classifyWithMatrixSlice("用 React 写页面") { sample ->
            if ("React" in sample) mapOf("en" to 0.62, "zh" to 0.33, "ja" to 0.01)
            else mapOf("zh" to 0.45, "ja" to 0.40)
        }
        assertEquals(0.62, lowSlice["en"]!!, 1e-9)

        // English matrix with Chinese noun must NEVER trigger slicing
        val enCalls = mutableListOf<String>()
        val resultEn = DialogueTurns.classifyWithMatrixSlice("I went to 北京 yesterday") { sample ->
            enCalls += sample
            mapOf("en" to 0.99)
        }
        assertEquals(listOf("I went to 北京 yesterday"), enCalls)
        assertEquals(0.99, resultEn["en"]!!, 1e-9)
    }

    @Test
    fun sharedMatrixCases1To3PureLanguages() {
        // #1: Pure Chinese (zh <-> en)
        val c1 = alignPair("今天天气很好", "今天天气很好", "The weather is nice today.", mapOf("zh" to 0.99), "zh", "en")
        assertEquals("A", c1.speaker)
        assertEquals("zh", c1.sourceLanguage)
        assertEquals("The weather is nice today.", c1.translation)
        assertEquals("en", c1.targetLanguage)

        // #2: Pure Japanese (zh <-> ja)
        val c2 = alignPair("今日は駅の近くで友達と会う予定です。", "今天打算在车站附近见朋友。", "今日は駅の近くで友達と会う予定です。", mapOf("ja" to 0.99), "zh", "ja")
        assertEquals("B", c2.speaker)
        assertEquals("ja", c2.sourceLanguage)
        assertEquals("今天打算在车站附近见朋友。", c2.translation)
        assertEquals("zh", c2.targetLanguage)

        // #3: Pure English (zh <-> en)
        val c3 = alignPair("The meeting will start tomorrow morning.", "会议将于明天早上开始。", "The meeting will start tomorrow morning.", mapOf("en" to 0.97), "zh", "en")
        assertEquals("B", c3.speaker)
        assertEquals("en", c3.sourceLanguage)
        assertEquals("会议将于明天早上开始。", c3.translation)
        assertEquals("zh", c3.targetLanguage)
    }

    @Test
    fun sharedMatrixCase4ZhEnCodeSwitchingWithHighEnglishShare() {
        val phrases = listOf(
            "这个 PR 你 review 了吗？",
            "用 Cursor 和 React 改一下这个 API 的 latency",
            "API 的 latency 太高了",
            "把那个 PDF 发我微信",
        )
        val distributions = listOf(
            mapOf("zh" to 0.52, "en" to 0.44),
            mapOf("en" to 0.70, "zh" to 0.25),
            mapOf("en" to 0.70),
            emptyMap(), // pre-29 fallback
        )
        for (phrase in phrases) {
            for (dist in distributions) {
                val turn = alignPair(phrase, phrase, "Translated English", dist, "zh", "en")
                assertEquals("Failed for '$phrase' with $dist", "A", turn.speaker)
                assertEquals("Failed for '$phrase' with $dist", "zh", turn.sourceLanguage)
                assertEquals("Translated English", turn.translation)
                assertEquals("en", turn.targetLanguage)
            }
        }
    }

    @Test
    fun sharedMatrixCase5And6ZhJaMixedWithEnglishTerms() {
        // #5: Chinese with English nouns in zh <-> ja (both sliced classifier and raw biased distribution)
        for (phrase in listOf("用 React 写页面", "把 PDF 发我")) {
            val slicedDist = DialogueTurns.classifyWithMatrixSlice(phrase) { sample ->
                if ("React" in sample || "PDF" in sample) mapOf("en" to 0.62, "zh" to 0.33, "ja" to 0.01)
                else mapOf("zh" to 0.95)
            }
            val slicedTurn = alignPair(phrase, phrase, "日本語訳", slicedDist, "zh", "ja")
            assertEquals("A", slicedTurn.speaker)
            assertEquals("zh", slicedTurn.sourceLanguage)
            assertEquals("日本語訳", slicedTurn.translation)

            val biasedTurn = alignPair(phrase, phrase, "日本語訳", mapOf("en" to 0.62, "zh" to 0.33, "ja" to 0.01), "zh", "ja")
            assertEquals("A", biasedTurn.speaker)
            assertEquals("zh", biasedTurn.sourceLanguage)
            assertEquals("日本語訳", biasedTurn.translation)
        }

        // #6: Japanese with English nouns in zh <-> ja
        for (phrase in listOf("この API のレスポンスが遅い", "React でページを作る")) {
            val turn = alignPair(phrase, "中文翻译", phrase, mapOf("en" to 0.58, "ja" to 0.38), "zh", "ja")
            assertEquals("B", turn.speaker)
            assertEquals("ja", turn.sourceLanguage)
            assertEquals("中文翻译", turn.translation)
            assertEquals("zh", turn.targetLanguage)
        }
    }

    @Test
    fun sharedMatrixCase7And8EnglishMatrixWithChineseWordsCounterExample() {
        // #7: zh <-> en must route to B ("en"), never misclassify as zh
        for (phrase in listOf("I went to 北京 yesterday", "I'm flying to 北京 tomorrow")) {
            val turn = alignPair(phrase, "我昨天去了北京", phrase, mapOf("en" to 0.99), "zh", "en")
            assertEquals("B", turn.speaker)
            assertEquals("en", turn.sourceLanguage)
            assertEquals("我昨天去了北京", turn.translation)
            assertEquals("zh", turn.targetLanguage)
        }

        // #8: zh <-> ja must route to unknown with sourceLanguage = "en" and retain both translations
        val turn8 = alignPair(
            "I went to 北京 yesterday",
            "我昨天去了北京",
            "昨日北京に行きました",
            mapOf("en" to 0.99),
            "zh",
            "ja",
        )
        assertEquals("unknown", turn8.speaker)
        assertEquals("en", turn8.sourceLanguage)
        assertEquals("我昨天去了北京", turn8.translationA)
        assertEquals("昨日北京に行きました", turn8.translationB)
        assertEquals("我昨天去了北京", turn8.translation)
        assertEquals("zh", turn8.targetLanguage)
    }

    @Test
    fun sharedMatrixCase9ZhJaPureHanDistinguishableTieBreakerAndDisputed() {
        val pureZh = alignPair("今天天气很好", "今天天气很好", "今日はいい天気です", mapOf("zh" to 0.99), "zh", "ja")
        assertEquals("A", pureZh.speaker)
        assertEquals("zh", pureZh.sourceLanguage)

        val pureJa = alignPair("東京", "东京", "東京", mapOf("ja" to 0.91, "zh" to 0.09), "zh", "ja")
        assertEquals("B", pureJa.speaker)
        assertEquals("ja", pureJa.sourceLanguage)

        // D4 T2: source-side echo vs target-side rewrite
        val tieBreak = alignPair("大丈夫", "没关系", "大丈夫", mapOf("zh" to 0.46, "ja" to 0.44), "zh", "ja")
        assertEquals("B", tieBreak.speaker)
        assertEquals("ja", tieBreak.sourceLanguage)
        assertEquals("没关系", tieBreak.translation)
        assertEquals("zh", tieBreak.targetLanguage)

        // D0: high-confidence conflict across lanes
        val disputed = DialogueTurns.align(
            listOf(DialogueUtterance(1000, "短句", "短句", hypotheses = mapOf("zh" to 0.95))),
            listOf(DialogueUtterance(1020, "こんにちは", "こんにちは", hypotheses = mapOf("ja" to 0.95))),
            "zh",
            "ja",
        ).single()
        assertEquals("unknown", disputed.speaker)
        assertNull(disputed.sourceLanguage)
        assertEquals("短句", disputed.translationA)
        assertEquals("こんにちは", disputed.translationB)
    }

    @Test
    fun sharedMatrixCase10To14FusionSameScriptGeminiThirdLangAndShortFallback() {
        // #10: Minor ASR discrepancy across lanes in zh <-> en
        val fused = DialogueTurns.align(
            listOf(DialogueUtterance(1000, "这个PR你review了吗", "这个PR你review了吗", hypotheses = mapOf("zh" to 0.54, "en" to 0.43))),
            listOf(DialogueUtterance(1015, "这个 PR 你 review 了 吗", "Have you reviewed this PR?", hypotheses = mapOf("en" to 0.51, "zh" to 0.46))),
            "zh",
            "en",
        ).single()
        assertEquals("A", fused.speaker)
        assertEquals("zh", fused.sourceLanguage)
        assertEquals("Have you reviewed this PR?", fused.translation)

        // #11: Same-script relative advantage (en <-> fr)
        val sameScript = alignPair(
            "Bonjour, comment allez-vous?",
            "Hello, how are you?",
            "Bonjour, comment allez-vous?",
            mapOf("fr" to 0.55, "en" to 0.05),
            "en",
            "fr",
        )
        assertEquals("B", sameScript.speaker)
        assertEquals("fr", sameScript.sourceLanguage)
        assertEquals("Hello, how are you?", sameScript.translation)

        // #12: Gemini no-echo (D4 T1)
        val gemini = alignPair(
            "今天开会",
            "",
            "今日は会議があります",
            mapOf("zh" to 0.48, "ja" to 0.46),
            "zh",
            "ja",
        )
        assertEquals("A", gemini.speaker)
        assertEquals("zh", gemini.sourceLanguage)
        assertEquals("今日は会議があります", gemini.translation)
        assertEquals("ja", gemini.targetLanguage)

        // #13: Pure third language dual-sided translation
        val thirdLang = alignPair(
            "The meeting will start tomorrow morning.",
            "会议将于明天早上开始。",
            "会議は明日の朝始まります。",
            mapOf("en" to 0.97),
            "zh",
            "ja",
        )
        assertEquals("unknown", thirdLang.speaker)
        assertEquals("en", thirdLang.sourceLanguage)
        assertEquals("会议将于明天早上开始。", thirdLang.translationA)
        assertEquals("会議は明日の朝始まります。", thirdLang.translationB)
        assertEquals("会议将于明天早上开始。", thirdLang.translation)
        assertEquals("zh", thirdLang.targetLanguage)

        // #14a: Digits fallback
        val digits = alignPair("42", "四十二", "forty-two", emptyMap(), "zh", "en")
        assertEquals("unknown", digits.speaker)
        assertNull(digits.sourceLanguage)
        assertEquals("四十二", digits.translationA)
        assertEquals("forty-two", digits.translationB)
        assertEquals("四十二", digits.translation)
        assertEquals("zh", digits.targetLanguage)

        // #14b: Short English utterance with low-confidence top-1
        val hello = alignPair("Hello", "你好", "Hello", mapOf("en" to 0.133, "nl" to 0.107), "zh", "en")
        assertEquals("B", hello.speaker)
        assertEquals("en", hello.sourceLanguage)

        // #14c: Short Spanish utterance in zh <-> en must NOT misclassify as en
        val hola = alignPair("Hola", "你好", "Hello", mapOf("es" to 0.45, "en" to 0.10), "zh", "en")
        assertEquals("unknown", hola.speaker)
        assertNull(hola.sourceLanguage)
        assertEquals("你好", hola.translationA)
        assertEquals("Hello", hola.translationB)
    }

    @Test
    fun thirdLanguageAndThresholdBoundaries() {
        fun check(a: String, b: String, source: String, distribution: Map<String, Double>,
                  transA: String, transB: String, speaker: String, language: String?) {
            val turns = DialogueTranscript(a, b, { _, _, _, done -> done(distribution) }, { 0L }, {})
            turns.observe(0, SubtitleRow("a", source, true, transA, true))
            turns.observe(1, SubtitleRow("b", source, true, transB, true))
            val row = turns.rows().single()
            assertEquals(source, speaker, row.speaker)
            assertEquals(source, language, row.sourceLanguage)
            assertEquals(transA, row.translationA)
            assertEquals(transB, row.translationB)
            assertEquals(source, false, turns.shouldPlay(0, "a", true))
            assertEquals(source, speaker == "A", turns.shouldPlay(1, "b", true))
        }
        check("zh", "en", "Hola", mapOf("es" to 0.45, "en" to 0.10), "你好", "", "unknown", null)
        check("zh", "en", "Hola", mapOf("es" to 0.45, "en" to 0.10), "你好", "Hola", "unknown", null)
        check("zh", "ja", "Hello", emptyMap(), "", "こんにちは", "unknown", null)
        check("ja", "en", "今天天气很好", mapOf("zh" to 0.99), "今日はいい天気です", "", "unknown", "zh")
        check("zh", "en", "東京", mapOf("ja" to 0.99), "东京", "Tokyo", "unknown", "ja")
        check("en", "fr", "C++", emptyMap(), "C", "langage", "unknown", null)
        assertEquals("c++", DialogueTurns.normalizeForCompare(" C++！ "))
        check("zh", "ja", "开会", mapOf("zh" to 0.42, "ja" to 0.34), "", "", "A", "zh")
        check("zh", "ja", "开会", mapOf("zh" to 0.42f.toDouble(), "ja" to 0.34f.toDouble()), "", "", "A", "zh")
        check("en", "zh", "Hello world.", mapOf("zh" to 0.308), "", "", "A", "en")
        check("en", "zh", "Hello world.", mapOf("fr" to 0.308), "", "", "unknown", null)
    }

    @Test
    fun unknownPrimaryTranslationFallsBackToBWhenAIsBlankAndNullWhenBothBlank() {
        val onlyB = alignPair("42", "", "forty-two", emptyMap(), "zh", "en")
        assertEquals("unknown", onlyB.speaker)
        assertEquals("", onlyB.translationA)
        assertEquals("forty-two", onlyB.translationB)
        assertEquals("forty-two", onlyB.translation)
        assertEquals("en", onlyB.targetLanguage)

        val bothEmpty = alignPair("42", "", "", emptyMap(), "zh", "en")
        assertEquals("unknown", bothEmpty.speaker)
        assertEquals("", bothEmpty.translation)
        assertNull(bothEmpty.targetLanguage)
    }

    @Test
    fun volcAstDirectedConfigPreservesZhenOnlyForZhEnAndNeverMutatesOriginal() {
        val volcAuto = LiveTranslateConfig(catalog = LiveServiceCatalog(LiveServiceProfile.seedLiveInterpret(sourceLanguage = "")), language = "en")
        val lane0ZhJa = volcAuto.directed(from = "ja", to = "zh")
        val lane1ZhJa = volcAuto.directed(from = "zh", to = "ja")
        assertEquals("zh", lane0ZhJa.language)
        assertEquals("ja", lane0ZhJa.profile.sourceLanguage)
        assertEquals("ja", lane1ZhJa.language)
        assertEquals("zh", lane1ZhJa.profile.sourceLanguage)
        assertEquals("", volcAuto.profile.sourceLanguage)
        assertEquals("en", volcAuto.language)

        val volcZhen = LiveTranslateConfig(catalog = LiveServiceCatalog(LiveServiceProfile.seedLiveInterpret(sourceLanguage = "zhen")), language = "en")
        val zhenLane0 = volcZhen.directed(from = "en", to = "zh")
        val zhenLane1 = volcZhen.directed(from = "zh", to = "en")
        assertEquals("zh", zhenLane0.language)
        assertEquals("zhen", zhenLane0.profile.sourceLanguage)
        assertEquals("en", zhenLane1.language)
        assertEquals("zhen", zhenLane1.profile.sourceLanguage)

        // Non-zh/en pair must override zhen with directed from
        val zhenOnZhJa = volcZhen.directed(from = "ja", to = "zh")
        assertEquals("zh", zhenOnZhJa.language)
        assertEquals("ja", zhenOnZhJa.profile.sourceLanguage)

        // Non-volc-ast only updates target language
        val qwen = LiveTranslateConfig(language = "zh")
        val qwenDirected = qwen.directed(from = "zh", to = "en")
        assertEquals("en", qwenDirected.language)
        assertEquals("", qwenDirected.profile.sourceLanguage)
    }

    private fun alignPair(
        source: String,
        transA: String,
        transB: String,
        hypotheses: Map<String, Double>,
        languageA: String,
        languageB: String,
    ): DialogueTurn = DialogueTurns.align(
        listOf(DialogueUtterance(1000, source, transA, hypotheses = hypotheses)),
        listOf(DialogueUtterance(1010, source, transB, hypotheses = hypotheses)),
        languageA,
        languageB,
    ).single()
}
