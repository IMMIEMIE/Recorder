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
        engine.stop()
        try await wait("dialogue finalization", engine: engine) { engine.state == .idle }
        try check(engine.rows.map(\.source) == ["Good morning.", "How are you today?"], "dialogue failed to merge the two lanes")
        try check(engine.rows.allSatisfy { $0.speaker == "A" && $0.targetLanguage == "zh" }, "incorrect dialogue speaker")
        try check(engine.rows.map(\.translation) == ["大家早上好。", "你今天怎么样？"] && output.count == 9600,
                  "missing or duplicate dialogue output")
        print("PASS Gemini Live · two-way conversation and single receiver playback")
    }

    static func main() async {
        let providers: [(LiveServiceProfile, String)] = [
            (.qwenDefault(), "mock-only"), (.geminiDefault(), "mock-gemini"),
            (.seedLiveInterpret(), "mock-volc-key"), (.sonioxDefault(), "mock-soniox")
        ]
        let ports = CommandLine.arguments.dropFirst().compactMap { UInt16($0) }
        guard ports.count == providers.count else { exit(2) }
        var failed = false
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
