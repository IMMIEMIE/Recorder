import XCTest
@testable import Shengjian

final class FakeLiveSession: LiveTranslationSession {
    var queuedAudioBytes = 0
    var endKind = LiveCloudEndKind.other
    var endDiagnostics = LiveEndDiagnostics()
    var onReady: (() -> Void)?
    var onEvent: ((LiveTranslationSessionEvent) -> Void)?
    var onEnd: ((String?) -> Void)?
    var config: LiveTranslateConfiguration?
    var checkCredential: ((String) -> Void)?
    var languageRequest: String?
    var acknowledge: ((Bool) -> Void)?
    var received = Data()
    var finishing = false
    var cancelled = false

    func start(configuration: LiveTranslateConfiguration, key: String, sessionID: String) throws {
        config = configuration
        checkCredential?(key)
    }
    func updateLanguage(_ configuration: LiveTranslateConfiguration, completion: @escaping (Bool) -> Void) -> Bool {
        languageRequest = configuration.language
        acknowledge = completion
        return true
    }
    func append(_ pcm: Data) -> Bool {
        received.append(pcm)
        return true
    }
    func finish() { finishing = true }
    func cancel() { cancelled = true }
    func text(_ id: String, _ source: String, _ translation: String = "", final: Bool = true) {
        onEvent?(.update(.init(segmentID: id, startSample: received.count / 2, endSample: received.count / 2,
                              source: source, translation: translation, revision: 1,
                              sourceDone: final, translationDone: final, committed: final)))
    }
}

private final class Fixture {
    var now: Int64 = 0
    var sessions: [FakeLiveSession] = []
    @MainActor lazy var engine = TranslationEngine(monitorNetwork: false, uptime: { [unowned self] in self.now }) {
        [unowned self] _ in
        let result = FakeLiveSession()
        self.sessions.append(result)
        return result
    }

    @MainActor func advance(_ ms: Int64) {
        now += ms
        engine.tick()
    }
}

final class TranslationEngineTests: XCTestCase {
    func testCatalogAndEndpointIsolation() throws {
        var config = LiveTranslateConfiguration(endpoint: " wss://TEST.invalid:443/v1/ws?model=old ")
        var profile = config.profile
        profile.modelID = "new+v2"
        config.catalog.use(profile)
        XCTAssertEqual(try config.normalized().keyAccount, "livetranslate:wss://test.invalid/v1/ws")
        XCTAssertEqual(try config.url().query, "model=new%2Bv2")
        XCTAssertEqual(config.catalog.profiles.count, 4)
        config.catalog.select(id: LiveServiceProfile.sonioxDefaultID)
        config.audioOutput = true
        XCTAssertFalse(config.withProviderCapabilities().audioOutput)
        XCTAssertTrue(config.audioOutput)
        let json = try JSONEncoder().encode(config)
        XCTAssertEqual(try JSONDecoder().decode(LiveTranslateConfiguration.self, from: json), config)
        for endpoint in ["wss://key@host/ws", "ws://host/ws", "wss://host:0/realtime", "wss://host/ws?key=x",
                         "wss://host/ws#fragment", "wss://host/", "ws://localhost/ws"] {
            XCTAssertThrowsError(try LiveTranslateConfiguration(endpoint: endpoint).url(allowLocalhost: true))
        }
        let local = LiveTranslateConfiguration(endpoint: "ws://127.0.0.1/mock")
        XCTAssertThrowsError(try local.url())
        XCTAssertNoThrow(try local.url(allowLocalhost: true))
    }

    func testQwenOutOfOrderAudioAndLateSource() throws {
        var events = LiveTranslateEvents()
        var queue = LiveTranslatePlaybackQueue(timing: .afterFinal)
        var replay = LiveTranslateReplayCache()
        var clips: [(String, Data)] = []
        func consume(_ event: [String: Any]) throws -> [Data] {
            events.apply(event)
            clips += replay.consume(event, transcripts: events)
            return try queue.consume(event, transcripts: events)
        }
        let first: [String: Any] = ["type": "response.audio.delta", "event_id": "once",
                                    "item_id": "out", "delta": Data([1, 2, 3]).base64EncodedString()]
        for event: [String: Any] in [
            first, first,
            ["type": "response.audio.delta", "item_id": "out", "delta": Data([4]).base64EncodedString()],
            ["type": "response.audio.done", "item_id": "out"],
            ["type": "response.audio_transcript.done", "item_id": "out", "transcript": "你好"],
            ["type": "conversation.item.created", "previous_item_id": "s", "item": ["id": "out", "role": "assistant"]]
        ] {
            XCTAssertTrue(try consume(event).isEmpty)
        }
        XCTAssertTrue(clips.isEmpty)
        let expected = Data([1, 2, 3, 4])
        let final = try consume(["type": "conversation.item.input_audio_transcription.completed",
                                 "item_id": "s", "transcript": "Hello"])
        XCTAssertEqual(final, [expected])
        XCTAssertEqual(clips.map(\.0), ["s"])
        XCTAssertEqual(clips.map(\.1), [expected])
        XCTAssertEqual(events.translation(for: try XCTUnwrap(events.rows["s"])).text, "你好")
    }

    func testLanguageDetectionRoutesOnlyReceivingAudio() {
        let turns = DialogueTurns(("zh", "en"), identifySingle: { ($0 == "你好" ? "zh" : "en", 0.9) })
        var a = LiveRow(id: "A1", startMs: 10, source: "你好", translation: "自译", sourceDone: true, translationDone: true, committed: true)
        var b = LiveRow(id: "B3", startMs: 205, source: "你好", translation: "Hello", sourceDone: true, translationDone: true, committed: true)
        let first = turns.observe(a, side: 0)
        XCTAssertTrue(turns.store(Data([1]), for: a.id))
        XCTAssertEqual(turns.release(healthy: [true, true]), [])
        let paired = turns.observe(b, side: 1)
        XCTAssertEqual(first.id, paired.id)
        XCTAssertEqual(paired.speaker, "A")
        XCTAssertEqual(paired.translation, "Hello")
        XCTAssertEqual(paired.translationA, "自译")
        XCTAssertEqual(paired.translationB, "Hello")
        XCTAssertTrue(turns.store(Data([2]), for: b.id))
        XCTAssertEqual(turns.release(healthy: [true, true]), [Data([2])])
        XCTAssertEqual(turns.release(healthy: [true, true]), [])
        a.id = "A2"; a.startMs = 5000
        b.id = "B4"; b.startMs = 5000; b.source = "Hello"
        _ = turns.observe(a, side: 0)
        let ambiguous = turns.observe(b, side: 1)
        XCTAssertEqual(ambiguous.speaker, "unknown")
        XCTAssertNil(ambiguous.sourceLanguage)
        XCTAssertEqual(ambiguous.translationA, "自译")
        XCTAssertEqual(ambiguous.translationB, "Hello")
        XCTAssertEqual(ambiguous.translation, "自译")
        XCTAssertEqual(ambiguous.targetLanguage, "zh")
        XCTAssertTrue(turns.store(Data([3]), for: b.id))
        XCTAssertTrue(turns.release(healthy: [true, true]).isEmpty)
        XCTAssertTrue(turns.store(Data([4]), for: a.id))
        XCTAssertTrue(turns.release(healthy: [true, true]).isEmpty)
    }

    func testWeakShortUtteranceUsesScriptUnlessAnotherLanguageLeads() {
        func speaker(_ pair: (String, String), hint: String) -> String? {
            let turns = DialogueTurns(pair, identifySingle: { _ in (hint, 0.308) })
            let greeting = LiveRow(id: "1", startMs: 0, source: "Hello world.", sourceDone: true)
            return turns.observe(greeting, side: 0).speaker
        }
        XCTAssertEqual(speaker(("en", "zh"), hint: "en"), "A")
        XCTAssertEqual(speaker(("en", "fr"), hint: "en"), "unknown")
        XCTAssertEqual(speaker(("en", "zh"), hint: "fr"), "unknown")
        XCTAssertEqual(speaker(("en", "zh"), hint: "zh"), "A")
    }

    func testThirdLanguageAndThresholdBoundaries() {
        func check(_ pair: (String, String), _ source: String, _ distribution: [String: Double],
                   _ a: String, _ b: String, _ speaker: String, _ language: String?) {
            let turns = DialogueTurns(pair, identify: { _ in distribution })
            _ = turns.observe(LiveRow(id: "a", startMs: 0, source: source, translation: a,
                                      sourceDone: true, translationDone: true), side: 0)
            let row = turns.observe(LiveRow(id: "b", startMs: 10, source: source, translation: b,
                                           sourceDone: true, translationDone: true), side: 1)
            XCTAssertEqual(row.speaker, speaker, source)
            XCTAssertEqual(row.sourceLanguage, language, source)
            XCTAssertEqual(row.translationA, a)
            XCTAssertEqual(row.translationB, b)
            XCTAssertTrue(turns.store(Data([0]), for: "a"))
            XCTAssertTrue(turns.store(Data([1]), for: "b"))
            XCTAssertEqual(turns.release(healthy: [true, true]), speaker == "A" ? [Data([1])] : [], source)
        }
        check(("zh", "en"), "Hola", ["es": 0.45, "en": 0.10], "你好", "", "unknown", nil)
        check(("zh", "en"), "Hola", ["es": 0.45, "en": 0.10], "你好", "Hola", "unknown", nil)
        check(("zh", "ja"), "Hello", [:], "", "こんにちは", "unknown", nil)
        check(("ja", "en"), "今天天气很好", ["zh": 0.99], "今日はいい天気です", "", "unknown", "zh")
        check(("zh", "en"), "東京", ["ja": 0.99], "东京", "Tokyo", "unknown", "ja")
        check(("en", "fr"), "C++", [:], "C", "langage", "unknown", nil)
        check(("zh", "ja"), "开会", ["zh": 0.42, "ja": 0.34], "", "", "A", "zh")
        check(("zh", "ja"), "开会", ["zh": Double(Float(0.42)), "ja": Double(Float(0.34))], "", "", "A", "zh")

        let turns = DialogueTurns(("zh", "ja"), identify: { _ in ["en": 0.99] })
        _ = turns.observe(LiveRow(id: "a", startMs: 0, source: "  ", translation: " \n", sourceDone: true), side: 0)
        let row = turns.observe(LiveRow(id: "b", startMs: 10, source: "Hello", translation: "こんにちは",
                                       sourceDone: true, translationDone: true), side: 1)
        XCTAssertEqual(row.source, "Hello")
        XCTAssertEqual(row.translation, "こんにちは")
        XCTAssertTrue(row.translationDone)
        XCTAssertEqual(row.targetLanguage, "ja")
    }

    func testInterruptedSourceDiscardsPendingAndLateAudio() {
        for earlyClip in [false, true] {
            let turns = DialogueTurns(("zh", "en"), identify: { _ in ["zh": 0.99] })
            var source = LiveRow(id: "a", startMs: 0, source: "你好")
            _ = turns.observe(source, side: 0)
            _ = turns.observe(LiveRow(id: "b", startMs: 10, source: "你好", translation: "Hello",
                                      sourceDone: true, translationDone: true), side: 1)
            if earlyClip { XCTAssertTrue(turns.store(Data([1]), for: "b")) }
            source.incomplete = true
            _ = turns.observe(source, side: 0)
            XCTAssertTrue(turns.release(healthy: [true, true]).isEmpty)
            source.sourceDone = true
            source.incomplete = false
            _ = turns.observe(source, side: 0)
            XCTAssertTrue(turns.store(Data([2]), for: "b"))
            XCTAssertTrue(turns.release(healthy: [true, true]).isEmpty)
        }
    }

    func testDirectedConfigurationPreservesZhenOnlyForChineseEnglishPair() {
        var config = LiveTranslateConfiguration(language: "ja")
        config.catalog.use(.seedLiveInterpret(sourceLanguage: "zhen"))

        let enToZh = config.directed(from: "en", to: "zh")
        XCTAssertEqual(enToZh.language, "zh")
        XCTAssertEqual(enToZh.profile.sourceLanguage, "zhen")

        let zhToEn = config.directed(from: "zh", to: "en")
        XCTAssertEqual(zhToEn.language, "en")
        XCTAssertEqual(zhToEn.profile.sourceLanguage, "zhen")

        let jaToZh = config.directed(from: "ja", to: "zh")
        XCTAssertEqual(jaToZh.language, "zh")
        XCTAssertEqual(jaToZh.profile.sourceLanguage, "ja")

        let zhToJa = config.directed(from: "zh", to: "ja")
        XCTAssertEqual(zhToJa.language, "ja")
        XCTAssertEqual(zhToJa.profile.sourceLanguage, "zh")

        // Original one-way configuration remains untouched.
        XCTAssertEqual(config.language, "ja")
        XCTAssertEqual(config.profile.sourceLanguage, "zhen")

        var autoSeed = LiveTranslateConfiguration(language: "zh")
        autoSeed.catalog.use(.seedLiveInterpret(sourceLanguage: ""))
        let directedAuto = autoSeed.directed(from: "en", to: "zh")
        XCTAssertEqual(directedAuto.language, "zh")
        XCTAssertEqual(directedAuto.profile.sourceLanguage, "en")

        var qwen = LiveTranslateConfiguration(language: "zh")
        qwen.catalog.use(.qwenDefault())
        let directedQwen = qwen.directed(from: "en", to: "ja")
        XCTAssertEqual(directedQwen.language, "ja")
        XCTAssertEqual(directedQwen.profile.sourceLanguage, "")
    }

    func testScriptProfileAndNonLatinSlice() {
        let zhCodeSwitch = ScriptProfile("用 Cursor 和 React 改一下这个 API 的 latency")
        XCTAssertEqual(zhCodeSwitch.han, 8)
        XCTAssertEqual(zhCodeSwitch.latinWords, 4)
        XCTAssertTrue(zhCodeSwitch.isHanMatrix)
        XCTAssertFalse(zhCodeSwitch.isLatinMatrix)
        XCTAssertEqual(DialogueTurns.scriptLanguage("用 Cursor 和 React 改一下这个 API 的 latency", languageA: "zh", languageB: "en"), "zh")
        XCTAssertTrue(DialogueTurns.isNonLatinMatrixScript("用 Cursor 和 React 改一下这个 API 的 latency", languageA: "zh", languageB: "en"))
        XCTAssertNil(DialogueTurns.scriptLanguage("用 React 写页面", languageA: "zh", languageB: "ja"))

        let enWithHan = ScriptProfile("I went to 北京 yesterday")
        XCTAssertEqual(enWithHan.han, 2)
        XCTAssertEqual(enWithHan.latinWords, 4)
        XCTAssertFalse(enWithHan.isHanMatrix)
        XCTAssertTrue(enWithHan.isLatinMatrix)
        XCTAssertEqual(DialogueTurns.scriptLanguage("I went to 北京 yesterday", languageA: "zh", languageB: "en"), "en")
        XCTAssertFalse(DialogueTurns.isNonLatinMatrixScript("I went to 北京 yesterday", languageA: "zh", languageB: "en"))
        XCTAssertNil(DialogueTurns.scriptLanguage("I went to 北京 yesterday", languageA: "zh", languageB: "ja"))

        let jaCodeSwitch = ScriptProfile("React でページを作る")
        XCTAssertTrue(jaCodeSwitch.isKanaMatrix)
        XCTAssertEqual(DialogueTurns.scriptLanguage("React でページを作る", languageA: "zh", languageB: "ja"), "ja")
        XCTAssertTrue(DialogueTurns.isNonLatinMatrixScript("React でページを作る", languageA: "zh", languageB: "ja"))
        XCTAssertNil(DialogueTurns.scriptLanguage("React でページを作る", languageA: "zh", languageB: "en"))

        XCTAssertEqual(DialogueTurns.nonLatinSlice("用 React 写页面"), "用  写页面")
        let merged = DialogueTurns.normalizeDistribution(["zh-Hans": 0.56, "zh-Hant": 0.52, "und": 0.4, "EN_US": 0.1])
        XCTAssertEqual(merged["zh"], 1.0)
        XCTAssertEqual(merged["en"], 0.1)
        XCTAssertNil(merged["und"])
    }

    func testDialogueSharedCorpusMatrix1To7() {
        func runPair(
            _ pair: (String, String),
            source0: String, trans0: String,
            source1: String, trans1: String,
            identify: @escaping (String) -> DialogueTurns.Distribution = DialogueTurns.detectLanguages
        ) -> (row: LiveRow, released: [Data]) {
            let turns = DialogueTurns(pair, identify: identify)
            let r0 = LiveRow(id: "L0", startMs: 100, source: source0, translation: trans0,
                             sourceDone: true, translationDone: true, committed: true)
            let r1 = LiveRow(id: "L1", startMs: 120, source: source1, translation: trans1,
                             sourceDone: true, translationDone: true, committed: true)
            _ = turns.observe(r0, side: 0)
            let row = turns.observe(r1, side: 1)
            XCTAssertTrue(turns.store(Data([0xA0]), for: "L0"))
            XCTAssertTrue(turns.store(Data([0xB1]), for: "L1"))
            return (row, turns.release(healthy: [true, true]))
        }

        // #1 Pure Chinese (zh <-> en)
        for identify in [{ (_: String) in ["zh": 0.99] }, DialogueTurns.detectLanguages] {
            let res = runPair(("zh", "en"), source0: "今天天气很好", trans0: "今天天气很好",
                              source1: "今天天气很好", trans1: "The weather is great today.", identify: identify)
            XCTAssertEqual(res.row.speaker, "A")
            XCTAssertEqual(res.row.sourceLanguage, "zh")
            XCTAssertEqual(res.row.translation, "The weather is great today.")
            XCTAssertEqual(res.row.targetLanguage, "en")
            XCTAssertEqual(res.released, [Data([0xB1])])
        }

        // #2 Pure Japanese (zh <-> ja)
        for identify in [{ (_: String) in ["ja": 0.99] }, DialogueTurns.detectLanguages] {
            let res = runPair(("zh", "ja"), source0: "今日は駅の近くで友達と会う予定です。", trans0: "今天计划在车站附近和朋友见面。",
                              source1: "今日は駅の近くで友達と会う予定です。", trans1: "今日は駅の近くで友達と会う予定です。", identify: identify)
            XCTAssertEqual(res.row.speaker, "B")
            XCTAssertEqual(res.row.sourceLanguage, "ja")
            XCTAssertEqual(res.row.translation, "今天计划在车站附近和朋友见面。")
            XCTAssertEqual(res.row.targetLanguage, "zh")
            XCTAssertEqual(res.released, [Data([0xA0])])
        }

        // #3 Pure English (zh <-> en)
        for identify in [{ (_: String) in ["en": 0.97] }, DialogueTurns.detectLanguages] {
            let res = runPair(("zh", "en"), source0: "The meeting will start tomorrow morning.", trans0: "会议将于明天早上开始。",
                              source1: "The meeting will start tomorrow morning.", trans1: "The meeting will start tomorrow morning.", identify: identify)
            XCTAssertEqual(res.row.speaker, "B")
            XCTAssertEqual(res.row.sourceLanguage, "en")
            XCTAssertEqual(res.row.translation, "会议将于明天早上开始。")
            XCTAssertEqual(res.row.targetLanguage, "zh")
            XCTAssertEqual(res.released, [Data([0xA0])])
        }

        // #4 zh <-> en code-switching (high English ratio)
        let codeSwitchSentences = [
            "这个 PR 你 review 了吗？",
            "用 Cursor 和 React 改一下这个 API 的 latency",
            "API 的 latency 太高了",
            "把那个 PDF 发我微信",
        ]
        for sentence in codeSwitchSentences {
            for identify in [DialogueTurns.detectLanguages,
                             { (_: String) in ["zh": 0.52, "en": 0.44] },
                             { (_: String) in ["en": 0.70] }] {
                let res = runPair(("zh", "en"), source0: sentence, trans0: sentence,
                                  source1: sentence, trans1: "English translation", identify: identify)
                XCTAssertEqual(res.row.speaker, "A", "Failed on \(sentence)")
                XCTAssertEqual(res.row.sourceLanguage, "zh", "Failed on \(sentence)")
                XCTAssertEqual(res.row.translation, "English translation")
                XCTAssertEqual(res.released, [Data([0xB1])])
            }
        }

        // #5 zh <-> ja Chinese with English nouns (real slice + raw biased distribution)
        for sentence in ["用 React 写页面", "把 PDF 发我"] {
            for identify in [DialogueTurns.detectLanguages,
                             { (_: String) in ["en": 0.62, "zh": 0.33, "ja": 0.01] }] {
                let res = runPair(("zh", "ja"), source0: sentence, trans0: sentence,
                                  source1: sentence, trans1: "日本語の翻訳", identify: identify)
                XCTAssertEqual(res.row.speaker, "A", "Failed on \(sentence)")
                XCTAssertEqual(res.row.sourceLanguage, "zh", "Failed on \(sentence)")
                XCTAssertEqual(res.row.translation, "日本語の翻訳")
                XCTAssertEqual(res.released, [Data([0xB1])])
            }
        }

        // #6 zh <-> ja Japanese with English nouns
        for sentence in ["この API のレスポンスが遅い", "React でページを作る"] {
            for identify in [DialogueTurns.detectLanguages,
                             { (_: String) in ["en": 0.65, "ja": 0.30] }] {
                let res = runPair(("zh", "ja"), source0: sentence, trans0: "中文译文",
                                  source1: sentence, trans1: sentence, identify: identify)
                XCTAssertEqual(res.row.speaker, "B", "Failed on \(sentence)")
                XCTAssertEqual(res.row.sourceLanguage, "ja", "Failed on \(sentence)")
                XCTAssertEqual(res.row.translation, "中文译文")
                XCTAssertEqual(res.released, [Data([0xA0])])
            }
        }

        // #7 English matrix with Chinese words counterexample (zh <-> en)
        for sentence in ["I went to 北京 yesterday", "I'm flying to 北京 tomorrow"] {
            for identify in [{ (_: String) in ["en": 0.99] }, DialogueTurns.detectLanguages] {
                let res = runPair(("zh", "en"), source0: sentence, trans0: "我昨天去了北京",
                                  source1: sentence, trans1: sentence, identify: identify)
                XCTAssertEqual(res.row.speaker, "B", "Failed on \(sentence)")
                XCTAssertEqual(res.row.sourceLanguage, "en", "Failed on \(sentence)")
                XCTAssertEqual(res.row.translation, "我昨天去了北京")
                XCTAssertEqual(res.released, [Data([0xA0])])
            }
        }
    }

    func testDialogueSharedCorpusMatrix8To14() {
        func runPair(
            _ pair: (String, String),
            source0: String, trans0: String,
            source1: String, trans1: String,
            identify: @escaping (String) -> DialogueTurns.Distribution = DialogueTurns.detectLanguages
        ) -> (row: LiveRow, released: [Data]) {
            let turns = DialogueTurns(pair, identify: identify)
            let r0 = LiveRow(id: "L0", startMs: 100, source: source0, translation: trans0,
                             sourceDone: true, translationDone: true, committed: true)
            let r1 = LiveRow(id: "L1", startMs: 120, source: source1, translation: trans1,
                             sourceDone: true, translationDone: true, committed: true)
            _ = turns.observe(r0, side: 0)
            let row = turns.observe(r1, side: 1)
            XCTAssertTrue(turns.store(Data([0xA0]), for: "L0"))
            XCTAssertTrue(turns.store(Data([0xB1]), for: "L1"))
            let released = turns.release(healthy: [true, true])
            // Second release must never leak audio again.
            XCTAssertTrue(turns.release(healthy: [true, true]).isEmpty)
            return (row, released)
        }

        // #8 English matrix with Chinese words in zh <-> ja -> third-party unknown, dual translations, NO audio
        for identify in [{ (_: String) in ["en": 0.99] }, DialogueTurns.detectLanguages] {
            let res = runPair(("zh", "ja"),
                              source0: "I went to 北京 yesterday", trans0: "我昨天去了北京",
                              source1: "I went to 北京 yesterday", trans1: "昨日北京に行きました",
                              identify: identify)
            XCTAssertEqual(res.row.speaker, "unknown")
            XCTAssertEqual(res.row.sourceLanguage, "en")
            XCTAssertEqual(res.row.translationA, "我昨天去了北京")
            XCTAssertTrue(res.row.translationADone)
            XCTAssertEqual(res.row.translationB, "昨日北京に行きました")
            XCTAssertTrue(res.row.translationBDone)
            XCTAssertEqual(res.row.translation, "我昨天去了北京")
            XCTAssertEqual(res.row.targetLanguage, "zh")
            XCTAssertTrue(res.released.isEmpty)
        }

        // #9 zh <-> ja pure Han: separable / T2 echo tie-breaker / D0 hard conflict
        let hanZh = runPair(("zh", "ja"), source0: "今天天气很好", trans0: "今天天气很好",
                            source1: "今天天气很好", trans1: "今日はいい天気です",
                            identify: { _ in ["zh": 0.99] })
        XCTAssertEqual(hanZh.row.speaker, "A")
        XCTAssertEqual(hanZh.row.sourceLanguage, "zh")
        XCTAssertEqual(hanZh.released, [Data([0xB1])])

        for identify in [{ (_: String) in ["ja": 0.91, "zh": 0.09] }, DialogueTurns.detectLanguages] {
            let tokyo = runPair(("zh", "ja"), source0: "東京", trans0: "东京",
                                source1: "東京", trans1: "東京", identify: identify)
            XCTAssertEqual(tokyo.row.speaker, "B")
            XCTAssertEqual(tokyo.row.sourceLanguage, "ja")
            XCTAssertEqual(tokyo.released, [Data([0xA0])])
        }

        // T2 echo vs rewrite + deferred audio release waiting for translationDone
        let tieTurns = DialogueTurns(("zh", "ja"), identify: { _ in ["zh": 0.46, "ja": 0.44] })
        _ = tieTurns.observe(LiveRow(id: "T0", startMs: 100, source: "大丈夫", translation: "", sourceDone: true, translationDone: false), side: 0)
        _ = tieTurns.observe(LiveRow(id: "T1", startMs: 110, source: "大丈夫", translation: "", sourceDone: true, translationDone: false), side: 1)
        XCTAssertTrue(tieTurns.store(Data([0xA0]), for: "T0"))
        XCTAssertTrue(tieTurns.store(Data([0xB1]), for: "T1"))
        // Must wait for translations to finish before discarding or releasing audio.
        XCTAssertTrue(tieTurns.release(healthy: [true, true]).isEmpty)
        _ = tieTurns.observe(LiveRow(id: "T0", startMs: 100, source: "大丈夫", translation: "没关系", sourceDone: true, translationDone: true, committed: true), side: 0)
        let daijoubu = tieTurns.observe(LiveRow(id: "T1", startMs: 110, source: "大丈夫", translation: "大丈夫", sourceDone: true, translationDone: true, committed: true), side: 1)
        XCTAssertEqual(daijoubu.speaker, "B")
        XCTAssertEqual(daijoubu.sourceLanguage, "ja")
        XCTAssertEqual(daijoubu.translation, "没关系")
        XCTAssertEqual(tieTurns.release(healthy: [true, true]), [Data([0xA0])])

        let conflict = runPair(("zh", "ja"), source0: "短句", trans0: "译A",
                               source1: "こんにちは", trans1: "译B",
                               identify: { $0 == "短句" ? ["zh": 0.95] : ["ja": 0.95] })
        XCTAssertEqual(conflict.row.speaker, "unknown")
        XCTAssertNil(conflict.row.sourceLanguage)
        XCTAssertEqual(conflict.row.translationA, "译A")
        XCTAssertEqual(conflict.row.translationB, "译B")
        XCTAssertTrue(conflict.released.isEmpty)

        // #10 Two-lane slight ASR mismatch fusion
        let mismatch = runPair(("zh", "en"),
                               source0: "这个PR你review了吗", trans0: "这个PR你review了吗",
                               source1: "这个 PR 你 review 了 吗", trans1: "Have you reviewed this PR?",
                               identify: { text in
                                   text.contains("PR 你") ? ["en": 0.51, "zh": 0.46] : ["zh": 0.54, "en": 0.43]
                               })
        XCTAssertEqual(mismatch.row.speaker, "A")
        XCTAssertEqual(mismatch.row.sourceLanguage, "zh")
        XCTAssertEqual(mismatch.row.translation, "Have you reviewed this PR?")
        XCTAssertEqual(mismatch.released, [Data([0xB1])])

        // #11 Same-script relative advantage (en <-> fr)
        for identify in [{ (_: String) in ["fr": 0.55, "en": 0.05] }, DialogueTurns.detectLanguages] {
            let french = runPair(("en", "fr"),
                                 source0: "Bonjour, comment allez-vous?", trans0: "Hello, how are you?",
                                 source1: "Bonjour, comment allez-vous?", trans1: "Bonjour, comment allez-vous?",
                                 identify: identify)
            XCTAssertEqual(french.row.speaker, "B")
            XCTAssertEqual(french.row.sourceLanguage, "fr")
            XCTAssertEqual(french.row.translation, "Hello, how are you?")
            XCTAssertEqual(french.released, [Data([0xA0])])
        }

        // #12 Gemini no-echo (echoTargetLanguage: false) -> T1 tie-breaker
        let gemini = runPair(("zh", "ja"),
                             source0: "今天开会", trans0: "",
                             source1: "今天开会", trans1: "今日は会議があります",
                             identify: { _ in ["zh": 0.48, "ja": 0.46] })
        XCTAssertEqual(gemini.row.speaker, "A")
        XCTAssertEqual(gemini.row.sourceLanguage, "zh")
        XCTAssertEqual(gemini.row.translation, "今日は会議があります")
        XCTAssertEqual(gemini.row.targetLanguage, "ja")
        XCTAssertEqual(gemini.released, [Data([0xB1])])

        // #13 Pure third-party language dual-side translation (zh <-> ja, English speech)
        for identify in [{ (_: String) in ["en": 0.97] }, DialogueTurns.detectLanguages] {
            let third = runPair(("zh", "ja"),
                                source0: "The meeting will start tomorrow morning.", trans0: "会议将于明天早上开始。",
                                source1: "The meeting will start tomorrow morning.", trans1: "会議は明日の朝始まります。",
                                identify: identify)
            XCTAssertEqual(third.row.speaker, "unknown")
            XCTAssertEqual(third.row.sourceLanguage, "en")
            XCTAssertEqual(third.row.translationA, "会议将于明天早上开始。")
            XCTAssertEqual(third.row.translationB, "会議は明日の朝始まります。")
            XCTAssertEqual(third.row.translation, "会议将于明天早上开始。")
            XCTAssertEqual(third.row.targetLanguage, "zh")
            XCTAssertTrue(third.released.isEmpty)
        }

        // Primary fallback when translationA is empty and translationB is non-empty on unknown
        let fallbackB = runPair(("zh", "ja"),
                                source0: "The meeting will start tomorrow morning.", trans0: "",
                                source1: "The meeting will start tomorrow morning.", trans1: "会議は明日の朝始まります。",
                                identify: { _ in ["en": 0.97] })
        XCTAssertEqual(fallbackB.row.speaker, "unknown")
        XCTAssertEqual(fallbackB.row.translationA, "")
        XCTAssertEqual(fallbackB.row.translationB, "会議は明日の朝始まります。")
        XCTAssertEqual(fallbackB.row.translation, "会議は明日の朝始まります。")
        XCTAssertEqual(fallbackB.row.targetLanguage, "ja")
        XCTAssertTrue(fallbackB.released.isEmpty)

        // #14 Short utterances and numbers fallback (zh <-> en)
        let number = runPair(("zh", "en"), source0: "42", trans0: "四十二",
                             source1: "42", trans1: "forty-two")
        XCTAssertEqual(number.row.speaker, "unknown")
        XCTAssertNil(number.row.sourceLanguage)
        XCTAssertEqual(number.row.translationA, "四十二")
        XCTAssertEqual(number.row.translationB, "forty-two")
        XCTAssertEqual(number.row.translation, "四十二")
        XCTAssertEqual(number.row.targetLanguage, "zh")
        XCTAssertTrue(number.released.isEmpty)

        for identify in [{ (_: String) in ["en": 0.133, "nl": 0.107] }, DialogueTurns.detectLanguages] {
            let hello = runPair(("zh", "en"), source0: "Hello", trans0: "你好",
                                source1: "Hello", trans1: "Hello", identify: identify)
            XCTAssertEqual(hello.row.speaker, "B")
            XCTAssertEqual(hello.row.sourceLanguage, "en")
            XCTAssertEqual(hello.released, [Data([0xA0])])
        }

        for identify in [{ (_: String) in ["es": 0.45, "en": 0.10] }, DialogueTurns.detectLanguages] {
            let hola = runPair(("zh", "en"), source0: "Hola", trans0: "你好",
                               source1: "Hola", trans1: "Hello", identify: identify)
            XCTAssertEqual(hola.row.speaker, "unknown")
            XCTAssertNil(hola.row.sourceLanguage)
            XCTAssertEqual(hola.row.translationA, "你好")
            XCTAssertEqual(hola.row.translationB, "Hello")
            XCTAssertTrue(hola.released.isEmpty)
        }
    }

    func testDialogueStreamingAudioGatingEmptyUnknownAndVoteSplit() {
        // Streaming updates never release audio even when script pre-detection identifies speaker.
        let streaming = DialogueTurns(("zh", "en"))
        let draft0 = streaming.observe(LiveRow(id: "S0", startMs: 0, source: "今天天气", translation: "", sourceDone: false), side: 0)
        let draft1 = streaming.observe(LiveRow(id: "S1", startMs: 20, source: "今天天气", translation: "Today's weather", sourceDone: false), side: 1)
        XCTAssertEqual(draft0.speaker, "A")
        XCTAssertEqual(draft1.speaker, "A")
        XCTAssertEqual(draft1.translationB, "Today's weather")
        XCTAssertTrue(streaming.store(Data([0xB1]), for: "S1"))
        XCTAssertTrue(streaming.release(healthy: [true, true]).isEmpty)

        // Unknown row with both translations empty keeps targetLanguage nil and tracks both-sides done state.
        let emptyUnknown = DialogueTurns(("zh", "en"))
        let partialNum = emptyUnknown.observe(LiveRow(id: "N0", startMs: 0, source: "42", translation: "", sourceDone: true, translationDone: false), side: 0)
        XCTAssertEqual(partialNum.speaker, "unknown")
        XCTAssertEqual(partialNum.translation, "")
        XCTAssertFalse(partialNum.translationDone)
        XCTAssertNil(partialNum.targetLanguage)
        let half = emptyUnknown.observe(LiveRow(id: "N0", startMs: 0, source: "42", translation: "", sourceDone: true, translationDone: true, committed: true), side: 0)
        XCTAssertFalse(half.translationDone)
        XCTAssertFalse(half.committed)
        let doneNum = emptyUnknown.observe(LiveRow(id: "N1", startMs: 10, source: "42", translation: "", sourceDone: true, translationDone: true, committed: true), side: 1)
        XCTAssertEqual(doneNum.speaker, "unknown")
        XCTAssertEqual(doneNum.translation, "")
        XCTAssertTrue(doneNum.translationDone)
        XCTAssertTrue(doneNum.committed)
        XCTAssertNil(doneNum.targetLanguage)

        // D3a rule 3 non-matrix vote-split fusion on same-script pair (en <-> fr).
        let split = DialogueTurns(("en", "fr"), identify: { text in
            text.hasPrefix("A:") ? ["en": 0.56, "fr": 0.42] : ["en": 0.48, "fr": 0.34]
        })
        _ = split.observe(LiveRow(id: "F0", startMs: 0, source: "A: cafe menu", translation: "A", sourceDone: true, translationDone: true), side: 0)
        let fused = split.observe(LiveRow(id: "F1", startMs: 20, source: "B: cafe menu", translation: "B", sourceDone: true, translationDone: true), side: 1)
        XCTAssertEqual(fused.speaker, "A")
        XCTAssertEqual(fused.sourceLanguage, "en")
    }

    @MainActor func testDialogueEngineVolcAstZhenAndThirdPartyAudioSuppression() {
        let f = Fixture()
        let engine = f.engine
        var played: [Data] = []
        engine.onPCM = { played.append($0) }

        var config = LiveTranslateConfiguration(audioOutput: true)
        config.catalog.use(.seedLiveInterpret(sourceLanguage: "zhen"))
        engine.start(configuration: config, key: "mock", dialogue: ("zh", "en"))
        XCTAssertEqual(f.sessions.map { $0.config?.language }, ["zh", "en"])
        XCTAssertEqual(f.sessions.map { $0.config?.profile.sourceLanguage }, ["zhen", "zhen"])
        f.sessions.forEach { $0.onReady?() }

        engine.configureDialogue(("zh", "ja"))
        let laneA = f.sessions[2]
        let laneB = f.sessions[3]
        XCTAssertEqual(laneA.config?.language, "zh")
        XCTAssertEqual(laneA.config?.profile.sourceLanguage, "ja")
        XCTAssertEqual(laneB.config?.language, "ja")
        XCTAssertEqual(laneB.config?.profile.sourceLanguage, "zh")
        laneA.onReady?()
        laneB.onReady?()

        // Third-party English speech in zh <-> ja dialogue: keep both translations, suppress audio.
        laneA.text("third-a", "The meeting will start tomorrow morning.", "会议将于明天早上开始。")
        laneB.text("third-b", "The meeting will start tomorrow morning.", "会議は明日の朝始まります。")
        laneA.onEvent?(.replayClip(segmentID: "third-a", pcm: Data([1, 2])))
        laneB.onEvent?(.replayClip(segmentID: "third-b", pcm: Data([3, 4])))
        let lastRow = engine.rows.last
        XCTAssertEqual(lastRow?.speaker, "unknown")
        XCTAssertEqual(lastRow?.sourceLanguage, "en")
        XCTAssertEqual(lastRow?.translationA, "会议将于明天早上开始。")
        XCTAssertEqual(lastRow?.translationB, "会議は明日の朝始まります。")
        XCTAssertEqual(lastRow?.translation, "会议将于明天早上开始。")
        XCTAssertEqual(lastRow?.targetLanguage, "zh")
        XCTAssertTrue(played.isEmpty)

        engine.stop()
        f.sessions.forEach { $0.onEnd?(nil) }
    }

    func testAudioMappingAndRollingConnectionBudget() {
        var clock = AudioTimeline()
        clock.record(bytes: 32_000, at: 3200)
        clock.record(bytes: 3200, at: 64_000)
        XCTAssertEqual(clock.milliseconds(for: 8000, fallback: 0), 600)
        XCTAssertEqual(clock.milliseconds(for: 16_800, fallback: 0), 2050)
        var budget = ConnectionBudget()
        for tick in 0..<8 { budget.record(Int64(tick)) }
        XCTAssertEqual(budget.earliest(now: 200), 60_000)
        budget.limit(until: 61_000)
        XCTAssertEqual(budget.earliest(now: 60_000), 61_000)
    }

    @MainActor func testStopDrainsTailAndRejectsStaleCallbacks() {
        let f = Fixture()
        let engine = f.engine
        engine.start(configuration: .init(), key: "mock")
        let session = f.sessions[0]
        engine.append(Data(repeating: 4, count: 40_000))
        session.onReady?()
        XCTAssertEqual(session.received.count, 32_000)
        session.text("src", "Hi", final: false)
        engine.stop()
        XCTAssertTrue(session.finishing)
        XCTAssertEqual(engine.state, .finishing)
        session.text("src", "Hi.", "你好。")
        session.onEnd?(nil)
        XCTAssertEqual(engine.state, .idle)
        XCTAssertEqual(engine.rows.count, 1)
        XCTAssertEqual(engine.rows.last?.translation, "你好。")
        engine.start(configuration: .init(), key: "mock")
        session.text("stale", "wrong")
        XCTAssertTrue(engine.rows.isEmpty)
        engine.stop()
        XCTAssertTrue(f.sessions[1].cancelled)
        XCTAssertEqual(engine.state, .idle)
    }

    @MainActor func testChangeLanguageWaitsForSpeechEndAndUsesPacedFallback() {
        let f = Fixture()
        let engine = f.engine
        engine.start(configuration: .init(), key: "mock")
        let first = f.sessions[0]
        first.onReady?()
        first.onEvent?(.speech(item: "old", started: true))
        first.text("old", "Goodbye", final: false)
        engine.switchLanguage("ja")
        engine.switchLanguage("en")
        f.advance(1000)
        XCTAssertNil(first.languageRequest)
        first.onEvent?(.speech(item: "old", started: false))
        f.advance(100)
        XCTAssertEqual(first.languageRequest, "en")
        engine.append(Data(repeating: 7, count: 9600))
        first.acknowledge?(false)
        XCTAssertEqual(f.sessions.count, 2)
        XCTAssertTrue(first.finishing)
        first.text("old", "Goodbye", "再见")
        first.onEnd?(nil)
        let next = f.sessions[1]
        next.onReady?()
        XCTAssertEqual(next.received.count, 3200)
        f.advance(79)
        XCTAssertEqual(next.received.count, 3200)
        f.advance(1)
        XCTAssertEqual(next.received.count, 6400)
        next.text("new", "你好", "Hello")
        XCTAssertEqual(engine.rows.map(\.targetLanguage), ["zh", "en"])
        XCTAssertEqual(engine.rows.last?.languageSwitch, "English")
        engine.stop()
        XCTAssertFalse(next.finishing)
        f.advance(80)
        XCTAssertTrue(next.finishing)
        next.onEnd?(nil)
        XCTAssertEqual(engine.state, .idle)
    }

    @MainActor func testRateLimitAndSilentRenewal() {
        let f = Fixture()
        let engine = f.engine
        engine.start(configuration: .init(), key: "mock")
        let first = f.sessions[0]
        first.onReady?()
        first.endKind = .noResult
        first.onEnd?("silence")
        f.advance(1)
        XCTAssertTrue(engine.rows.isEmpty)
        XCTAssertEqual(f.sessions.count, 2)
        let second = f.sessions[1]
        second.onReady?()
        second.endKind = .rateLimited
        second.onEnd?("rate")
        XCTAssertEqual(engine.state, .reconnecting)
        XCTAssertEqual(engine.rows.count, 1)
        f.advance(19_999)
        XCTAssertEqual(f.sessions.count, 2)
        f.advance(1)
        XCTAssertEqual(f.sessions.count, 3)
        engine.stop()
        XCTAssertEqual(engine.state, .idle)
    }

    @MainActor func testConfirmedLanguageChangeDoesNotRelabelLateOldText() {
        let f = Fixture()
        let engine = f.engine
        engine.start(configuration: .init(), key: "mock")
        let session = f.sessions[0]
        session.onReady?()
        session.onEvent?(.speech(item: "old", started: true))
        session.onEvent?(.speech(item: "old", started: false))
        engine.switchLanguage("ja")
        f.advance(1000)
        session.acknowledge?(true)
        session.text("old", "Hello", "你好")
        session.text("new", "Welcome", "ようこそ")
        XCTAssertEqual(engine.rows.map(\.targetLanguage), ["zh", "ja"])
        XCTAssertEqual(engine.rows.map(\.languageSwitch), [nil, "日本語"])
        XCTAssertEqual(f.sessions.count, 1)
        engine.stop()
        session.onEnd?(nil)
    }

    @MainActor func testStopCannotHangOnStalledLanguageHandoff() {
        let f = Fixture()
        let engine = f.engine
        engine.start(configuration: .init(), key: "mock")
        let session = f.sessions[0]
        session.onReady?()
        engine.switchLanguage("en")
        f.advance(1000)
        engine.append(Data(repeating: 0, count: 3200))
        session.queuedAudioBytes = 50_000
        engine.stop()
        session.acknowledge?(true)
        XCTAssertEqual(engine.state, .finishing)
        f.advance(8000)
        XCTAssertEqual(engine.state, .idle)
        XCTAssertTrue(session.cancelled)
        XCTAssertFalse(engine.error.isEmpty)
    }

    @MainActor func testProfileSwitchAndDisabledReconnect() {
        let f = Fixture()
        let engine = f.engine
        var settings = LiveTranslateConfiguration(audioOutput: true)
        var output = Data()
        engine.onPCM = { output.append($0) }
        engine.start(configuration: settings, key: "first")
        let old = f.sessions[0]
        old.onReady?()
        old.text("s", "Good morning")
        settings.catalog.select(id: LiveServiceProfile.sonioxDefaultID)
        engine.updatePreferences(configuration: settings, key: "second", autoReconnect: false)
        let next = f.sessions[1]
        XCTAssertTrue(old.finishing)
        XCTAssertTrue(engine.rows.last?.serviceChange == true)
        XCTAssertEqual(next.config?.audioOutput, false)
        old.onEvent?(.audio(Data([1, 2])))
        XCTAssertTrue(output.isEmpty)
        old.onEnd?(nil)
        next.onReady?()
        next.onEnd?("disconnected")
        f.advance(90_000)
        XCTAssertEqual(engine.state, .idle)
        XCTAssertEqual(f.sessions.count, 2)
        XCTAssertEqual(engine.error, "disconnected")
    }

    func testLongQwenConnectionRetiresOldRowsAndIgnoresLateDeltas() {
        var events = LiveTranslateEvents()
        for index in 0..<201 {
            events.apply(["type": "conversation.item.input_audio_transcription.completed",
                          "item_id": String(index), "transcript": "hello"])
        }
        events.apply(["type": "conversation.item.input_audio_transcription.delta", "item_id": "0", "delta": "late"])
        XCTAssertEqual(events.rows.count, 200)
        XCTAssertNil(events.rows["0"])
    }

    @MainActor func testIndependentDialogueRecoveryAndBoundedHistory() {
        let f = Fixture()
        let engine = f.engine
        engine.start(configuration: .init(), key: "mock", dialogue: ("zh", "en"))
        XCTAssertEqual(f.sessions.map { $0.config?.language }, ["zh", "en"])
        f.sessions.forEach { $0.onReady?() }
        f.sessions[0].onEnd?("lost")
        XCTAssertEqual(engine.state, .recording)
        let frame = Data(repeating: 9, count: 3200)
        engine.append(frame)
        f.advance(500)
        f.sessions[2].onReady?()
        XCTAssertEqual(f.sessions[2].received, frame)
        XCTAssertEqual(f.sessions[1].received, frame)
        engine.configureDialogue(nil)
        f.sessions[1].onEnd?(nil)
        f.sessions[2].onEnd?(nil)
        let oneWay = f.sessions[3]
        oneWay.onReady?()
        for index in 0...1000 { oneWay.text(String(index), String(index)) }
        XCTAssertEqual(engine.rows.count, 1000)
        XCTAssertTrue(engine.trimmed)
        XCTAssertEqual(engine.rows.first?.source, "1")
        engine.stop()
        oneWay.onEnd?(nil)
        XCTAssertEqual(engine.state, .idle)
    }

    @MainActor func testCongestionDropsSpeechThenRecoversAndStallReconnects() {
        let f = Fixture()
        let engine = f.engine
        let frame = Data(repeating: 12, count: 3200)
        engine.start(configuration: .init(), key: "mock")
        let socket = f.sessions[0]
        socket.onReady?()
        socket.queuedAudioBytes = 48_001
        for _ in 0..<10 { engine.append(frame) }
        XCTAssertTrue(engine.slowNetwork)
        XCTAssertTrue(socket.received.isEmpty)
        socket.queuedAudioBytes = 9599
        engine.append(frame)
        XCTAssertFalse(engine.slowNetwork)
        XCTAssertEqual(socket.received, frame)
        XCTAssertEqual(engine.rows.first?.marker, tr("marker_congestion", 1))
        socket.queuedAudioBytes = 50_000
        engine.append(frame)
        f.advance(8000)
        engine.append(frame)
        XCTAssertEqual(engine.state, .reconnecting)
        XCTAssertTrue(socket.cancelled)
        engine.stop()
    }
}
