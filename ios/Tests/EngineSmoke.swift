// A macOS-hosted test of the exact iOS adapters and session state machine. Run via run_engine_tests.py.
// The only endpoints and credentials this executable accepts are the fixtures on loopback.
import Foundation

@main @MainActor
struct EngineSmoke {
    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    static func check(_ condition: Bool, _ label: String) throws {
        if !condition { throw Failure(label) }
    }

    static func wait(_ label: String, engine: TranslationEngine, until ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !ready() {
            try check(engine.error.isEmpty, "\(label): \(engine.error)")
            try check(.now < deadline, "\(label) timeout, state=\(engine.state), rows=\(engine.rows)")
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    static func run(_ profile: LiveServiceProfile, port: UInt16, key: String) async throws {
        var config = LiveTranslateConfiguration()
        config.catalog.use(profile)
        config.endpoint = "ws://127.0.0.1:\(port)/ok"
        let title = profile.name
        let tester = TranslationEngine(monitorNetwork: false)
        try await tester.test(configuration: config, key: key)
        try check(tester.state == .idle && tester.rows.isEmpty, "probe must not begin a recording")
        print("PASS \(title) · connection test")

        for (audio, timing) in [(false, LiveTranslatePlaybackTiming.streaming), (true, .streaming), (true, .afterFinal)] {
            config.audioOutput = audio
            config.playbackTiming = timing
            let engine = TranslationEngine(monitorNetwork: false)
            var output = Data()
            engine.onPCM = { output.append($0) }
            engine.start(configuration: config, key: key, autoReconnect: false)
            try await wait("session ready", engine: engine) { engine.state == .recording }
            // 100 ms of synthetic 16 kHz mono PCM16. A real microphone is never opened.
            engine.append(Data(repeating: 0x10, count: 3200))
            try await wait("partial transcript", engine: engine) {
                engine.rows.contains { $0.source.hasPrefix("Hello") && !$0.translation.isEmpty }
            }
            if timing == .afterFinal || !config.speechOutputActive {
                try check(output.isEmpty, "unexpected playback before finalization")
            } else {
                try await wait("streaming speech", engine: engine) { !output.isEmpty }
            }
            engine.stop()
            try await wait("final transcript", engine: engine) { engine.state == .idle }
            try check(engine.error.isEmpty, "finish failed: \(engine.error)")
            let rows = engine.rows.filter { $0.marker.isEmpty }
            try check(rows.count == (profile.isSoniox ? 2 : 1), "wrong number of rows: \(rows)")
            try check(rows.allSatisfy { $0.sourceDone && $0.translationDone }, "not finalized: \(rows)")
            try check(rows.first?.source == "Hello world." && rows.first?.translation == "你好，世界🌏。",
                      "unexpected transcript: \(rows)")
            if profile.isSoniox {
                try check(rows.last?.source == "Bye." && rows.last?.translation == "再见。", "missing Soniox tail")
            }
            try check(output.count == (config.speechOutputActive ? 4800 : 0), "PCM output: \(output.count) bytes")
            print("PASS \(title) · \(audio ? timing.rawValue : "text") · \(rows.count) finalized · \(output.count) PCM bytes")
        }
        for route in profile.isSoniox ? ["unauthorized"] : ["unauthorized", "redirect"] {
            var rejected = config
            rejected.endpoint = "ws://127.0.0.1:\(port)/\(route)"
            var diagnostic: LiveEndDiagnostics?
            tester.onTestDiagnostic = { _, details, _, _ in diagnostic = details }
            var failure: Error?
            do { try await tester.test(configuration: rejected, key: key) }
            catch { failure = error }
            try check(failure != nil && diagnostic != nil, "\(route) was accepted or failed without diagnostics")
            try check(failure?.localizedDescription.contains(key) == false, "a credential reached the UI")
            if route == "unauthorized" {
                try check(diagnostic?.httpStatus == 401, "missing HTTP status on failed connection")
            }
            print("PASS \(title) · rejected \(route)")
        }
        if profile.protocolID == LiveServiceProfile.qwenProtocolID {
            config.endpoint = "ws://127.0.0.1:\(port)/drop-once/recover"
            try await reconnect(config, key: key)
        } else if profile.isGeminiLive {
            config.endpoint = "ws://127.0.0.1:\(port)/continuous-stream"
            try await dialogue(config, key: key)
        }
    }

    static func reconnect(_ config: LiveTranslateConfiguration, key: String) async throws {
        let engine = TranslationEngine(monitorNetwork: false)
        let input = Data(repeating: 0, count: 3200)
        engine.start(configuration: config, key: key)
        try await wait("initial connection", engine: engine) { engine.state == .recording }
        engine.append(input)
        try await wait("automatic reconnect", engine: engine) {
            engine.state == .recording && engine.rows.contains { !$0.marker.isEmpty }
        }
        engine.append(input)
        try await wait("first translation after reconnect", engine: engine) { engine.rows.last?.source == "Hello" }
        engine.stop()
        try await wait("finalization after reconnect", engine: engine) { engine.state == .idle }
        try check(engine.rows.last?.translation == "你好，世界🌏。", "missing translation after reconnect")
        print("PASS Qwen LiveTranslate · reconnect and finalize")
    }

    static func dialogue(_ config: LiveTranslateConfiguration, key: String) async throws {
        let engine = TranslationEngine(monitorNetwork: false)
        var output = Data()
        engine.onPCM = { output.append($0) }
        engine.start(configuration: config, key: key, autoReconnect: false, dialogue: ("en", "zh"))
        try await wait("dialogue connection", engine: engine) { engine.state == .recording }
        engine.append(Data(repeating: 0, count: 3200))
        try await wait("dialogue captions", engine: engine) {
            engine.rows.count == 2 && engine.rows[1].source.hasPrefix("How are") && !engine.rows[1].translation.isEmpty
                && !output.isEmpty
        }
        try check(output.count == 4800, "dialogue spoke twice or before finalization")
        engine.dialoguePlaybackEnded()
        engine.stop()
        try await wait("dialogue finalization", engine: engine) { engine.state == .idle }
        try check(engine.rows.map(\.source) == ["Good morning.", "How are you today?"], "dialogue failed to merge the two lanes")
        try check(engine.rows.allSatisfy { $0.speaker == "A" && $0.targetLanguage == "zh" }, "incorrect dialogue speaker")
        try check(engine.rows.map(\.translation) == ["大家早上好。", "你今天怎么样？"] && output.count == 9600,
                  "missing or duplicate dialogue output")
        print("PASS Gemini Live · two-way conversation and single receiver playback")
    }

    private final class TestLane: LiveTranslationSession {
        var queuedAudioBytes = 0
        var onReady: (() -> Void)?
        var onEvent: ((LiveTranslationSessionEvent) -> Void)?
        var onEnd: ((String?) -> Void)?
        func start(configuration: LiveTranslateConfiguration, key: String, sessionID: String) throws { onReady?() }
        func append(_ pcm: Data) -> Bool { true }
        func finish() { onEnd?(nil) }
        func cancel() {}
    }

    private static func dialogueTiming() throws {
        var now: Int64 = 0
        var lanes: [TestLane] = []
        var played: [UInt8] = []
        var stops = 0
        var engine: TranslationEngine!
        func start(voice: Bool = true) throws {
            lanes.removeAll()
            played.removeAll()
            now = 0
            engine = TranslationEngine(monitorNetwork: false, uptime: { now }) { _ in
                let lane = TestLane()
                lanes.append(lane)
                return lane
            }
            engine.onPCM = { if let byte = $0.first { played.append(byte) } }
            engine.onStopPlayback = { stops += 1 }
            engine.start(configuration: .init(audioOutput: voice), key: "mock", dialogue: ("zh", "en"))
            stops = 0
            try check(lanes.count == 2 && engine.state == .recording, "dialogue failed to open both test lanes")
        }
        func text(_ n: Int, final: Bool = true, end: Int? = nil) {
            for (index, lane) in lanes.enumerated() {
                lane.onEvent?(.update(.init(segmentID: String(n), startSample: (n - 1) * 6400,
                    endSample: end ?? n * 6400, source: "今天天气很好",
                    translation: index == 0 ? "今天天气很好" : (final ? "Fine weather." : "Fine"),
                    revision: 1, sourceDone: final, translationDone: final, committed: final)))
            }
        }
        func clip(_ n: Int, seconds: Int = 3) {
            lanes[1].onEvent?(.replayClip(segmentID: String(n), pcm: Data(repeating: UInt8(n), count: 48_000 * seconds)))
        }
        try start()
        for n in 1...11 {
            engine.append(Data(count: 12_800))
            now += 400
            text(n)
        }
        for n in 1...11 { clip(n) }
        try check(played == [1] && engine.pendingDialogueSpeechCount == 2, "playback queue exceeded two")
        now += 3_000
        engine.dialoguePlaybackEnded()
        try check(played == [1, 10], "older pending clips were not shed")
        now += 3_000
        engine.dialoguePlaybackEnded()
        try check(played == [1, 10] && engine.rows.count == 11, "expired clip started or a caption was dropped")
        engine.stop()

        try start()
        engine.append(Data(count: 25_600))
        now = 800
        text(1)
        text(2)
        clip(2)
        engine.dialoguePlaybackEnded()
        clip(1)
        clip(2)
        try check(played == [2], "late or duplicate clip released")
        engine.stop()

        for voice in [true, false] {
            try start(voice: voice)
            engine.append(Data(count: 25_600))
            text(1, final: false)
            let first = engine.rows.first?.id
            text(2)
            now = 2_999
            engine.tick()
            try check(engine.rows.first?.dialogueSettled == false, "draft settled early")
            now += 1
            engine.tick()
            try check(engine.rows.first?.dialogueSettled == true && engine.rows.first?.committed == false,
                      "old draft still waiting or persisted")
            text(1)
            try check(engine.rows.first?.id == first && engine.rows.first?.translation == "Fine weather.",
                      "late final created or replaced a different row")
            engine.stop()
        }

        for delay: Int64 in [5_000, 5_001] {
            try start()
            engine.append(Data(count: 8_000 * 32))
            now = 9_000
            text(1, end: 8_000 * 16)
            now = 8_000 + delay
            clip(1)
            try check(played == (delay == 5_000 ? [1] : []), "long turn expiry must use capture end")
            engine.stop()
        }

        try start()
        engine.append(Data(count: 38_400))
        text(1)
        text(2)
        clip(1, seconds: 1)
        clip(2, seconds: 1)
        now = 3_100
        engine.tick()
        try check(stops == 1 && played == [1, 2], "missing playback callback held the output")
        text(3)
        clip(3)
        engine.stop()
        engine.dialoguePlaybackEnded()
        try check(played == [1, 2], "stop replayed the backlog")
        try start()
        engine.append(Data(count: 25_600))
        text(1)
        text(2)
        clip(1)
        clip(2)
        lanes[1].onEnd?("offline")
        engine.dialoguePlaybackEnded()
        try check(played == [1] && engine.pendingDialogueSpeechCount == 0, "disconnect replayed backlog")
        engine.stop()

        try start()
        engine.append(Data(count: 38_400))
        text(1)
        text(2)
        clip(1)
        clip(2)
        engine.dialoguePlaybackCancelled()
        engine.dialoguePlaybackEnded() // stale completion from the previous route
        engine.tick()
        try check(played == [1] && engine.pendingDialogueSpeechCount == 0, "headphone removal leaked queued audio")
        text(3)
        clip(3)
        try check(played == [1, 3], "new speech did not recover after a route change")
        engine.stop()

        try start()
        engine.append(Data(count: 38_400))
        for n in 1...3 { text(n); clip(n) }
        engine.dialoguePlaybackFailed()
        engine.dialoguePlaybackEnded() // teardown must not trigger duplicate advancement
        engine.tick()
        try check(played == [1, 2] && engine.pendingDialogueSpeechCount == 1, "failed playback advanced twice")
        engine.stop()

        let pairs = DialogueTurns(("zh", "en"), identify: { _ in ["zh": 1] })
        let first = pairs.observe(LiveRow(id: "a1", startMs: 100, source: "你好"), side: 0)
        let second = pairs.observe(LiveRow(id: "a2", startMs: 100, source: "再见"), side: 0)
        let b1 = pairs.observe(LiveRow(id: "b1", startMs: 100, source: "你好", translation: "Hello"), side: 1)
        let b2 = pairs.observe(LiveRow(id: "b2", startMs: 100, source: "再见", translation: "Bye"), side: 1)
        try check(first.id == b1.id && second.id == b2.id, "equal capture offsets crossed turn order")

        var events = LiveTranslateEvents()
        var cache = LiveTranslateReplayCache()
        func packet(_ id: String, _ bytes: Data) -> [String: Any] {
            ["type": "response.audio.delta", "item_id": id, "delta": bytes.base64EncodedString()]
        }
        _ = cache.consume(packet("orphan", Data(count: 30 * 48_000)), transcripts: events)
        events.apply(["type": "input_audio_buffer.speech_stopped", "item_id": "s", "audio_end_ms": 800])
        try check(events.rows["s"]?.endSample == 12_800, "lost Qwen sentence end")
        events.apply(["type": "conversation.item.input_audio_transcription.completed", "item_id": "s", "transcript": "Hello"])
        events.apply(["type": "conversation.item.created", "previous_item_id": "s", "item": ["id": "b", "role": "assistant"]])
        events.apply(["type": "response.audio_transcript.done", "item_id": "b", "transcript": "你好"])
        _ = cache.consume(packet("b", Data([9, 9])), transcripts: events)
        let clips = cache.consume(["type": "response.audio.done", "item_id": "b"], transcripts: events)
        try check(clips.first?.1 == Data([9, 9]), "orphaned audio blocked a fresh Qwen turn")
        print("PASS iOS dialogue · burst, reorder, expiry, caption settlement, timeout, reconnect and stop")
    }

    static func main() async {
        let providers: [(LiveServiceProfile, String)] = [
            (.qwenDefault(), "mock-only"), (.geminiDefault(), "mock-gemini"),
            (.seedLiveInterpret(), "mock-volc-key"), (.sonioxDefault(), "mock-soniox")
        ]
        let ports = CommandLine.arguments.dropFirst().compactMap { UInt16($0) }
        guard ports.count == providers.count else { exit(2) }
        var failed = false
        do { try dialogueTiming() }
        catch {
            print("FAIL iOS dialogue timing: \(error)")
            failed = true
        }
        do { try await sessionSmoke() }
        catch {
            print("FAIL iOS sessions: \(error)")
            failed = true
        }
        for ((profile, key), port) in zip(providers, ports) {
            do { try await run(profile, port: port, key: key) }
            catch {
                print("FAIL \(profile.name): \(error)")
                failed = true
            }
        }
        if failed { exit(1) }
    }
}
