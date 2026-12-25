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
        let turns = DialogueTurns(("zh", "en"), identify: { ($0 == "你好" ? "zh" : "en", 0.9) })
        var a = LiveRow(id: "A1", startMs: 10, source: "你好", translation: "自译", sourceDone: true)
        var b = LiveRow(id: "B3", startMs: 205, source: "你好", translation: "Hello", sourceDone: true)
        let first = turns.observe(a, side: 0)
        XCTAssertTrue(turns.store(Data([1]), for: a.id))
        XCTAssertEqual(turns.release(healthy: [true, true]), [])
        let paired = turns.observe(b, side: 1)
        XCTAssertEqual(first.id, paired.id)
        XCTAssertEqual(paired.speaker, "A")
        XCTAssertEqual(paired.translation, "Hello")
        XCTAssertTrue(turns.store(Data([2]), for: b.id))
        XCTAssertEqual(turns.release(healthy: [true, true]), [Data([2])])
        XCTAssertEqual(turns.release(healthy: [true, true]), [])
        a.id = "A2"; a.startMs = 5000
        b.id = "B4"; b.startMs = 5000; b.source = "Hello"
        _ = turns.observe(a, side: 0)
        let ambiguous = turns.observe(b, side: 1)
        XCTAssertEqual(ambiguous.speaker, "unknown")
        XCTAssertTrue(ambiguous.translation.isEmpty)
        XCTAssertTrue(turns.store(Data([3]), for: b.id))
        XCTAssertTrue(turns.release(healthy: [true, true]).isEmpty)
    }

    func testWeakShortUtteranceNeedsUnambiguousScriptAgreement() {
        func speaker(_ pair: (String, String), hint: String) -> String? {
            let turns = DialogueTurns(pair, identify: { _ in (hint, 0.308) })
            let greeting = LiveRow(id: "1", startMs: 0, source: "Hello world.", sourceDone: true)
            return turns.observe(greeting, side: 0).speaker
        }
        XCTAssertEqual(speaker(("en", "zh"), hint: "en"), "A")
        XCTAssertEqual(speaker(("en", "fr"), hint: "en"), "unknown")
        XCTAssertEqual(speaker(("en", "zh"), hint: "fr"), "unknown")
        XCTAssertEqual(speaker(("en", "zh"), hint: "zh"), "unknown")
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
