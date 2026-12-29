import Foundation
import AVFoundation

struct LiveTestError: Error { let message: String }
func check(_ value: @autoclosure () throws -> Bool, _ message: String) throws {
    if try !value() { throw LiveTestError(message: message) }
}

@MainActor final class Probe {
    var ready = false
    var ended = false
    var error: String?
    var events = LiveTranslateEvents()
    var bytes = 0
    var audioBytes = 0
    var audioDecoder = LiveTranslateAudioDecoder()
    var callbacks = 0
    let client: LiveTranslateClient
    init(timeout: TimeInterval = 30, uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        client = LiveTranslateClient(finishTimeout: timeout, uptime: uptime)
        client.onReady = { [weak self] in self?.ready = true; self?.callbacks += 1 }
        client.onEvent = { [weak self] event in
            self?.callbacks += 1
            self?.events.apply(event)
            if let pcm = try? self?.audioDecoder.consume(event) { self?.audioBytes += pcm.count }
            if event["type"] as? String == "fixture.audio_bytes" { self?.bytes = event["count"] as? Int ?? 0 }
        }
        client.onEnd = { [weak self] error in self?.ended = true; self?.error = error; self?.callbacks += 1 }
    }
    func connect(_ url: String, audio: Bool = false) throws {
        try client.connect(configuration: .init(endpoint: url, audioOutput: audio), key: "mock-only", allowLocalhost: true)
    }
    func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<600 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        throw LiveTestError(message: "Timed out waiting for websocket fixture")
    }
}

@main struct LiveTranslateTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        // API keys go to a temporary file store, never the real data root or the login Keychain.
        let keyDirectory = ProcessInfo.processInfo.environment["RECORDER_TEST_KEY_DIR"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("live-keys-\(UUID().uuidString)")
        APIKeyStore.shared = APIKeyFileStore(directory: keyDirectory)
        if CommandLine.arguments.count == 5, CommandLine.arguments[1] == "--read-profile" {
            let suite = UserDefaults(suiteName: CommandLine.arguments[2])!
            let saved = LiveTranslateConfiguration.load(defaults: suite)
            try check(saved.profile.id == CommandLine.arguments[3] && saved.catalog.profiles.count == 4, "selection in new process")
            try check(try APIKeyStore.read(endpoint: saved.keyAccount) == CommandLine.arguments[4],
                      "credential in new process")
            return
        }
        defer { try? FileManager.default.removeItem(at: keyDirectory) }
        let suite = "recorder.live.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let legacy = Data(#"{"enabled":true,"endpoint":"wss://example.com/realtime","language":"en"}"#.utf8)
        let migrated = try JSONDecoder().decode(LiveTranslateConfiguration.self, from: legacy)
        try check(migrated.enabled && !migrated.audioOutput && migrated.volume == 0.8, "existing configuration preserved without enabling sound")
        try check(migrated.playbackTiming == .streaming, "old settings keep immediate playback")
        let audioConfig = LiveTranslateConfiguration(audioOutput: true, volume: 0.35, playbackTiming: .afterFinal)
        try audioConfig.save(defaults: defaults)
        try check(LiveTranslateConfiguration.load(defaults: defaults) == audioConfig, "audio settings survive reload")
        var decoder = LiveTranslateAudioDecoder()
        func audioEvent(_ id: String, _ data: Data) -> [String: Any] {
            ["type": "response.audio.delta", "event_id": id, "item_id": "a", "delta": data.base64EncodedString()]
        }
        try check(try decoder.consume(audioEvent("one", Data([0]))) == nil, "partial PCM sample buffered")
        let pcm = try decoder.consume(audioEvent("two", Data([64, 0, 128, 255, 127])))!
        let decoded = try LiveTranslateAudioDecoder.buffer(pcm)
        try check(decoded.frameLength == 3 && decoded.floatChannelData![0][0] == 0.5 && decoded.floatChannelData![0][1] == -1, "PCM16 little endian conversion")
        try check(try decoder.consume(audioEvent("two", Data([0, 0]))) == nil, "duplicate audio never replays")
        _ = try decoder.consume(["type": "response.audio.done", "item_id": "a"])
        try check(try decoder.consume(audioEvent("late", Data([0, 0]))) == nil, "late audio ignored after done")
        var corrupt = LiveTranslateAudioDecoder()
        var rejected = false
        do { _ = try corrupt.consume(["type": "response.audio.delta", "item_id": "a", "delta": "bad base64!"]) } catch { rejected = true }
        try check(rejected, "invalid audio rejected")
        _ = try corrupt.consume(audioEvent("odd", Data([0])))
        rejected = false
        do { _ = try corrupt.consume(["type": "response.audio.done", "item_id": "a"]) } catch { rejected = true }
        try check(rejected, "incomplete final PCM sample rejected")
        var textEvents = LiveTranslateEvents()
        var delayed = LiveTranslatePlaybackQueue(timing: .afterFinal)
        func sourceFinal(_ id: String) -> [String: Any] {
            ["type": "conversation.item.input_audio_transcription.completed", "item_id": id, "transcript": "source"]
        }
        func mapping(_ source: String, _ output: String) -> [String: Any] {
            ["type": "conversation.item.created", "previous_item_id": source, "item": ["id": output, "role": "assistant"]]
        }
        func textFinal(_ output: String) -> [String: Any] {
            ["type": "response.audio_transcript.done", "item_id": output, "transcript": "译文"]
        }
        func doneAudio(_ output: String) -> [String: Any] { ["type": "response.audio.done", "item_id": output] }
        func feed(_ event: [String: Any]) throws -> [Data] {
            textEvents.apply(event)
            return try delayed.consume(event, transcripts: textEvents)
        }
        let chunk = audioEvent("buffered", Data([0, 64]))
        try check(try feed(chunk).isEmpty && delayed.hasPendingAudio, "audio arriving before association is buffered")
        try check(try feed(mapping("s", "a")).isEmpty, "association alone cannot start playback")
        try check(try feed(doneAudio("a")).isEmpty, "complete audio waits for source and translation")
        try check(try feed(textFinal("a")).isEmpty, "final translation waits for final source")
        try check(try feed(sourceFinal("s")) == [Data([0, 64])], "late source final releases whole utterance")
        try check(try feed(sourceFinal("s")).isEmpty && !delayed.hasPendingAudio, "duplicate final does not replay")
        delayed = LiveTranslatePlaybackQueue(timing: .afterFinal); textEvents = LiveTranslateEvents()
        _ = try feed(mapping("first", "a")); _ = try feed(mapping("second", "b"))
        _ = try feed(sourceFinal("second")); _ = try feed(textFinal("b"))
        var secondChunk = audioEvent("second", Data([1, 64])); secondChunk["item_id"] = "b"
        _ = try feed(secondChunk)
        try check(try feed(doneAudio("b")).isEmpty, "later utterance cannot overtake pending first sentence")
        _ = try feed(chunk); _ = try feed(sourceFinal("first")); _ = try feed(textFinal("a"))
        try check(try feed(doneAudio("a")) == [Data([0, 64]), Data([1, 64])], "completed sentences released in order")
        var immediate = LiveTranslatePlaybackQueue(timing: .streaming)
        try check(try immediate.consume(chunk, transcripts: LiveTranslateEvents()) == [Data([0, 64])], "streaming mode plays before any final")
        delayed = LiveTranslatePlaybackQueue(timing: .afterFinal); textEvents = LiveTranslateEvents()
        rejected = false
        do { _ = try feed(audioEvent("large", Data(repeating: 0, count: 1_440_002))) } catch { rejected = true }
        try check(rejected, "waiting audio memory is bounded")
        delayed = LiveTranslatePlaybackQueue(timing: .afterFinal)
        try check(!delayed.hasPendingAudio, "new session clears waiting audio")
        print("PASS: selectable playback timing, late finals, ordered sentences, duplicates and bounded buffering")
        var replayCache = LiveTranslateReplayCache(capacity: 8)
        var replayText = LiveTranslateEvents()
        func captureReplay(_ event: [String: Any], session: String = "one") {
            replayText.apply(event); replayCache.consume(event, transcripts: replayText, session: session)
        }
        captureReplay(chunk)
        captureReplay(mapping("s", "a"))
        captureReplay(sourceFinal("s")); captureReplay(textFinal("a"))
        try check(replayCache.audio(for: "one:live:s") == nil, "replay waits for complete audio")
        captureReplay(doneAudio("a"))
        try check(replayCache.audio(for: "one:live:s") == Data([0, 64]), "replay retains exact audio by transcript ID")
        let cacheRevision = replayCache.revision
        captureReplay(doneAudio("a")); captureReplay(sourceFinal("s"))
        try check(replayCache.revision == cacheRevision, "duplicate finals never append duplicate clips")
        try check(replayCache.audio(for: "one:live:s") == replayCache.audio(for: "one:live:s"), "reading replay is nondestructive")
        replayCache.beginSession(); replayText = LiveTranslateEvents()
        try check(replayCache.audio(for: "one:live:s") != nil, "previous recording remains replayable")
        captureReplay(mapping("s", "a"), session: "two")
        captureReplay(audioEvent("new-session", Data(repeating: 1, count: 8)), session: "two")
        captureReplay(sourceFinal("s"), session: "two"); captureReplay(textFinal("a"), session: "two")
        captureReplay(doneAudio("a"), session: "two")
        try check(replayCache.audio(for: "one:live:s") == nil && replayCache.audio(for: "two:live:s")?.count == 8, "bounded cache evicts oldest clip without mixing session IDs")
        replayCache.clear()
        try check(replayCache.audio(for: "two:live:s") == nil, "clear releases retained audio")
        print("PASS: replay cache association, completion, duplicates, repeated reads, session isolation and eviction")
        var config = LiveTranslateConfiguration(enabled: true, endpoint: "wss://EXAMPLE.com:443/api-ws/v1/realtime?model=old", language: "ja")
        config = try config.normalized()
        try check(config.endpoint == "wss://example.com/api-ws/v1/realtime", "normalized endpoint")
        try check(config.keyAccount == "livetranslate:" + config.endpoint, "dedicated key namespace")
        try check(config.keyAccount != "asr:" + config.endpoint, "ASR credentials isolated")
        try config.save(defaults: defaults)
        try check(LiveTranslateConfiguration.load(defaults: defaults) == config, "configuration persists")
        try check(try config.url().query == "model=qwen3.8-livetranslate-flash-realtime", "fixed model query")
        for address in ["https://example.com/realtime", "ws://example.com/realtime", "wss://user:secret@example.com/realtime", "wss://example.com/realtime?key=secret", "wss://example.com/realtime#secret"] {
            var rejected = false
            do { _ = try LiveTranslateConfiguration(endpoint: address).url() } catch { rejected = true }
            try check(rejected, "unsafe URL rejected")
        }
        var unknown = config
        var unsupported = config.profile; unsupported.version = "3.5"
        unknown.catalog.use(unsupported)
        try check((try? unknown.url()) == nil, "unsupported protocol version rejected before connection")
        let model = AppModel(defaults: defaults, integrateSystem: false)
        defer { model.shutdown() }
        try check(model.liveEnabled && model.canStart, "Live mode starts without local models")
        model.load(); model.loadTranslator()
        try check(model.state == "ready", "local model load routes disabled")
        let liveMenu = TranslationMenu(model: model)
        model.partial = "live partial"
        try check(liveMenu == TranslationMenu(model: model), "LiveTranslate transcription keeps the menu stable")
        let target = model.translationTarget
        model.setTranslation(enabled: true); model.setTranslationTarget("English")
        try check(!model.translationEnabled && model.translationTarget == target, "other translation route disabled")
        model.state = "recording"
        model.setLiveEnabled(false)
        try check(model.liveEnabled, "cannot switch during recording")
        model.state = "finalizing"
        try check(!model.saveLiveSettings(enabled: false), "cannot switch during finalization")
        model.state = "ready"
        model.liveEndpoint = "invalid draft"
        model.setLiveEnabled(false)
        try check(!model.liveEnabled && !LiveTranslateConfiguration.load(defaults: defaults).enabled, "can leave mode with invalid draft")
        try check(model.translationTarget == target, "previous translation preference preserved")

        let menu = TranslationMenu(model: model)
        try check(menu != liveMenu, "leaving LiveTranslate reveals ordinary translation controls")
        model.level = 0.5
        model.partial = "in progress"
        model.translationTick += 1
        try check(menu == TranslationMenu(model: model), "transcript updates leave the open translation menu alone")
        model.setTranslationTarget("日本語")
        try check(menu != TranslationMenu(model: model), "a new target updates the checkmark even with translation off")
        model.setTranslationTarget(target)
        model.translatorState = "warming"
        let warmingMenu = TranslationMenu(model: model)
        try check(menu != warmingMenu, "warming disables the ordinary translation toggle")
        model.translatorState = "downloading"
        try check(warmingMenu == TranslationMenu(model: model), "a tooltip-only change leaves the open menu alone")
        model.translatorState = "idle"

        var events = LiveTranslateEvents()
        let delta: [String: Any] = ["event_id": "same", "type": "response.text.delta", "item_id": "t", "delta": "译文"]
        events.apply(delta); events.apply(delta)
        events.apply(["type": "response.text.done", "item_id": "t", "text": "完整译文"])
        events.apply(["type": "response.text.delta", "item_id": "t", "delta": "忽略迟到内容"])
        try check(events.hasUnmatchedOutput, "unmatched translation buffered")
        events.apply(["type": "conversation.item.created", "previous_item_id": "s", "item": ["id": "t", "role": "assistant"]])
        events.apply(["type": "conversation.item.created", "previous_item_id": "s", "item": ["id": "t", "role": "assistant"]])
        events.apply(["type": "conversation.item.input_audio_transcription.completed", "item_id": "s", "transcript": "完整原文"])
        events.apply(["type": "conversation.item.input_audio_transcription.delta", "item_id": "s", "delta": "忽略迟到内容"])
        try check(events.rows.count == 1 && events.rows["s"]!.source.text == "完整原文", "one source row, final authoritative")
        try check(events.translation(for: events.rows["s"]!).text == "完整译文", "out-of-order translation associated once")
        try check(!events.hasUnmatchedOutput, "pending association resolved")
        events.apply(["type": "conversation.item.input_audio_transcription.completed", "item_id": "s2", "transcript": "完整原文"])
        try check(events.rows.count == 2, "repeated speech is never deduplicated by text")

        guard let base = ProcessInfo.processInfo.environment["RECORDER_LIVE_MOCK"] else { throw LiveTestError(message: "Use scripts/test_livetranslate.sh") }
        for _ in 0..<2 {
            let probe = Probe()
            try check(!probe.client.append(Data([0, 0])), "audio blocked before ready")
            try probe.connect(base + "/ok")
            try await probe.wait { probe.ready || probe.ended }
            try check(probe.ready, "configuration acknowledged")
            for _ in 0..<30 { try check(probe.client.append(Data(repeating: 0, count: 640)), "audio accepted") }
            probe.client.finish()
            try await probe.wait { probe.ended }
            try check(probe.error == nil && probe.bytes == 30 * 640, "finish follows all queued audio")
            let row = probe.events.rows["source"]!
            try check(row.source.text == "Hello world." && row.source.done, "source tail collected")
            let translated = probe.events.translation(for: row)
            try check(translated.text == "你好，世界🌏。" && translated.done, "translation tail collected")
            try check(row.seconds == 1.2, "audio timestamp mapping")
            try check(!probe.client.append(Data([0, 0])), "closed session rejects audio")
        }
        // Exercise the app's real file-input -> websocket -> rows -> export path, without any models.
        let audioURL = FileManager.default.temporaryDirectory.appendingPathComponent("live-test-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: audioURL) }
        let format = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
        do {
            let file = try AVAudioFile(forWriting: audioURL, settings: format.settings)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 3200)!
            buffer.frameLength = 3200
            for i in 0..<3200 { buffer.floatChannelData![0][i] = Float(sin(Double(i) * 0.1) * 0.1) }
            try file.write(from: buffer)
        }
        // Upgrade a legacy address into the fixed 3 built-in slots, then verify per-service keys, cross-process restore, slow switch, and draft isolation.
        guard let volcBase = ProcessInfo.processInfo.environment["RECORDER_VOLC_AST_MOCK"],
              let geminiBase = ProcessInfo.processInfo.environment["RECORDER_GEMINI_MOCK"] else {
            throw LiveTestError(message: "Use scripts/test_livetranslate.sh (mock env missing)")
        }
        let profileDefaults = UserDefaults(suiteName: suite + "-profiles")!
        defer { profileDefaults.removePersistentDomain(forName: suite + "-profiles") }
        let ab = base + "/profiles/ab", other = base + "/profiles/c"
        let volcEndpoint = volcBase + "/ok"
        let geminiEndpoint = geminiBase + "/ok"
        let legacyProfile = try JSONSerialization.data(withJSONObject: ["enabled": true, "endpoint": ab, "language": "zh"])
        profileDefaults.set(legacyProfile, forKey: "livetranslate.configuration.v1")
        // Keys per address in the temporary key store; the restarted process reads them back.
        for (address, value) in [(ab, "mock-only"), (other, "mock-c"), (volcEndpoint, "mock-volc-key"), (geminiEndpoint, "mock-gemini")] {
            let account = "livetranslate:" + address
            try check(try APIKeyStore.read(endpoint: account) == nil, "fixture needs an unused key account")
            try APIKeyStore.save(value, endpoint: account)
        }
        var profileClients = [LiveTranslateClient]()
        let profileApp = AppModel(defaults: profileDefaults, integrateSystem: false, liveAllowLocalhost: true,
            liveClientFactory: {
                let client = LiveTranslateClient(allowLocalhost: true)
                profileClients.append(client)
                return client
            },
            liveKeyReader: { try APIKeyStore.read(endpoint: $0) })
        defer { profileApp.shutdown() }
        try check(profileApp.liveConfiguration.catalog.profiles.map(\.id) == [
            LiveServiceProfile.qwenDefaultID,
            LiveServiceProfile.geminiDefaultID,
            LiveServiceProfile.volcAstDefaultID,
            LiveServiceProfile.sonioxDefaultID,
        ], "legacy single-endpoint config migrates into fixed 4 built-in slots")
        var qwenSlot = profileApp.liveProfile
        qwenSlot.modelID = "model-a"; qwenSlot.threshold = 0.4; qwenSlot.silenceMS = 600
        var geminiSlot = LiveServiceProfile.geminiDefault()
        geminiSlot.endpoint = geminiEndpoint
        let volcSlot = LiveServiceProfile.seedLiveInterpret(endpoint: volcEndpoint, sourceLanguage: "en")
        for profile in [qwenSlot, geminiSlot, volcSlot] {
            profileApp.liveProfile = profile
            try check(profileApp.saveLiveSettings(), "save built-in service profile")
        }
        profileApp.audioSource = "file"; profileApp.audioFileURL = URL(fileURLWithPath: "tests/fixtures/livetranslate-16k.wav")
        let profileWait = Probe()
        let cycle: [(LiveServiceProfile, String)] = [
            (qwenSlot, "mock-only"),
            (volcSlot, "mock-volc-key"),
            (qwenSlot, "mock-only"),
        ]
        for (index, (profile, expectedKey)) in cycle.enumerated() {
            profileApp.selectLiveProfile(profile.id)
            let reopen = Process()
            reopen.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
            reopen.arguments = ["--read-profile", suite + "-profiles", profile.id, expectedKey]
            reopen.environment = ProcessInfo.processInfo.environment.merging(["RECORDER_TEST_KEY_DIR": keyDirectory.path]) { $1 }
            try reopen.run(); reopen.waitUntilExit()
            try check(reopen.terminationStatus == 0, "restarted process restored selected profile")
            let restored = LiveTranslateConfiguration.load(defaults: profileDefaults)
            try check(restored.catalog.profiles == [qwenSlot, geminiSlot, volcSlot, LiveServiceProfile.sonioxDefault()] && restored.profile == profile, "restore exact selection")
            profileApp.testLiveConnection()
            try await profileWait.wait { !profileApp.liveTesting }
            try check(profileApp.liveMessage.contains("连接成功") && profileApp.finalText.count == index, "silent profile probe")
            profileApp.start()
            try await profileWait.wait { profileApp.finalText.count == index + 1 && profileApp.state == "ready" }
            try check(profileApp.finalText.last?.translation == "你好，世界🌏。", "profile recording drains tail")
        }
        let recordingOwner = profileApp.activeSessionID
        var browsed = profileApp.sessionLibrary.load(id: recordingOwner)!
        browsed.id = SessionFile.newID()
        try profileApp.sessionLibrary.save(browsed)
        profileApp.start()
        try await profileWait.wait { profileApp.state == "recording" && profileApp.finalText.count > 3 }
        profileApp.selectSession(browsed.id)
        try check(profileApp.viewedSession?.id == browsed.id, "can browse another conversation while recording")
        profileClients.last?.onSlowService?(true)
        profileApp.switchRecordingProfile(volcSlot)
        try await profileWait.wait { profileApp.liveConfiguration.profile.id == volcSlot.id && profileApp.state == "ready" }
        try check(profileApp.activeSessionID == recordingOwner && profileApp.viewedSession?.id == browsed.id,
                  "automatic restart after switching service keeps recording in the original conversation")
        try check(profileApp.sessionLibrary.load(id: browsed.id) == browsed && profileApp.finalText.count == 5,
                  "read-only history is unchanged and both segments are saved to their owner")
        try check(profileApp.finalText.suffix(2).allSatisfy { $0.sourceDone && !$0.incomplete }, "switch drains both segments into history")
        profileApp.selectLiveProfile(qwenSlot.id)
        profileApp.liveKeyInput = "mock-only"
        profileApp.liveProfile.endpoint = other
        try check(profileApp.liveKeyInput.isEmpty, "changing address synchronously clears draft key")
        profileApp.liveProfile.modelID = "missing"
        profileApp.testLiveConnection()
        try await profileWait.wait { !profileApp.liveTesting }
        try check(!profileApp.liveMessage.contains("成功") && !profileApp.liveMessage.contains("mock-"), "model failure is safe")
        try check(LiveTranslateConfiguration.load(defaults: profileDefaults).profile == qwenSlot, "failed test preserves saved model")
        print("PASS: per-address API key files, read back by a restarted process")
        print("PASS: migrated credential account, 4-slot built-in selection, shared handshake, recording and failed draft isolation")
        let mockConfig = LiveTranslateConfiguration(enabled: true, endpoint: base + "/ok")
        defaults.set(try JSONEncoder().encode(mockConfig), forKey: "livetranslate.configuration.v1")
        var clients: [LiveTranslateClient] = []
        let sessionDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("live-sessions-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: sessionDirectory) }
        let sessionStore = SessionStore(directory: sessionDirectory)
        let app = AppModel(defaults: defaults, integrateSystem: false, liveClientFactory: {
            let client = LiveTranslateClient(allowLocalhost: true); clients.append(client); return client
        }, liveKeyReader: { account in
            try check(account == mockConfig.keyAccount, "app requests only dedicated credential")
            return "mock-only"
        }, sessionStore: sessionStore)
        defer { app.shutdown() }
        app.audioSource = "file"; app.audioFileURL = audioURL
        let waiter = Probe()
        for count in 1...2 {
            app.start()
            try await waiter.wait { app.finalText.count == count && app.state == "ready" }
            try check(app.finalText.last!.text == "Hello world.", "file input reaches source row")
            try check(app.finalText.last!.translation == "你好，世界🌏。", "file EOF drains translation tail")
            try check(!app.finalText.last!.incomplete && app.finalText.last!.sourceDone, "both sides finalized")
            try check(app.exportText.contains("Hello world.\n你好，世界🌏。"), "bilingual export")
            try check(app.joinedText.components(separatedBy: "\n").count == count, "restarts create distinct row IDs")
        }
        let previousRows = app.exportText
        clients[0].onEvent?(["type": "conversation.item.input_audio_transcription.completed", "item_id": "stale", "transcript": "MUST NOT APPEAR"])
        clients[0].onEnd?("MUST NOT APPEAR")
        try check(app.exportText == previousRows && app.error.isEmpty, "stale session callbacks ignored")
        app.start(); app.stop()
        try await Task.sleep(nanoseconds: 100_000_000)
        try check(app.state == "ready" && app.exportText == previousRows, "stop during handshake does not start capture")
        // Both recordings went into one conversation session, finalized rows only, segments closed.
        let stored = sessionStore.list()
        try check(stored.count == 1 && stored[0].segments.count == 2 && stored[0].rows.map(\.segment) == [0, 1], "one session, one segment per recording")
        try check(stored[0].rows.allSatisfy { $0.kind == .text && $0.source == "Hello world." && $0.translation == "你好，世界🌏。" }, "finalized rows saved")
        try check(stored[0].segments.allSatisfy { $0.endedAtMs != nil && $0.mode == "live_translate" && $0.targetLanguage == "zh" }, "segments closed with mode and language")
        try check(stored[0].rows.allSatisfy { $0.languages.target == "zh" }, "live rows store their own target")
        try check(stored[0].title.hasSuffix(" Hello world.") && !stored[0].titleEdited, "default title")
        try check(app.sessionSummaries.map(\.id) == [stored[0].id] && app.recordingSessionID == nil && app.continuesSession, "listed, not recording")
        app.clear()
        try check(app.finalText.isEmpty && app.exportText.isEmpty, "clear removes both languages")
        try check(app.activeSessionID != stored[0].id && sessionStore.list().count == 1 && !app.continuesSession, "clear starts a new session and keeps the old one")
        // Selecting a past session while idle makes it the one the next recording continues.
        app.selectSession(stored[0].id)
        try check(app.activeSessionID == stored[0].id && app.finalText.count == 2 && app.exportText == previousRows, "past session reopened")
        app.start()
        try await waiter.wait { app.finalText.count == 3 && app.state == "ready" }
        let continued = sessionStore.load(id: stored[0].id)!
        try check(continued.segments.count == 3 && continued.rows.map(\.segment) == [0, 1, 2] && continued.createdAtMs == stored[0].createdAtMs, "continue recording appends a segment")
        try check(SessionExport.render(continued, format: .txt, content: .bilingual).contains("【继续录制 "), "export marks the continued recording")
        // Persistence off: nothing new is written, but the session stays listed for this run; deleting still works.
        app.persistSessions = false
        let recordedBytes = sessionStore.totalAudioBytes()
        try check(!app.effectiveSaveAudio, "persistence off overrides the raw recording switch")
        try check(defaults.object(forKey: AppModel.persistSessionsKey) as? Bool == false, "switch persisted")
        app.clear(); app.start()
        try await waiter.wait { app.finalText.count == 1 && app.state == "ready" }
        try check(sessionStore.list().map(\.id) == [stored[0].id] && app.sessionSummaries.count == 2, "no writes while persistence is off")
        try check(sessionStore.totalAudioBytes() == recordedBytes, "persistence off leaves no audio or orphan streams")
        app.renameSession(stored[0].id, to: "  改名  ")
        try check(sessionStore.load(id: stored[0].id)?.title == continued.title && app.sessionSummaries.contains { $0.title == "改名" }, "rename stays in memory")
        app.deleteSession(stored[0].id)
        try check(sessionStore.list().isEmpty && app.sessionSummaries.count == 1, "delete removes the file even with persistence off")
        app.persistSessions = true
        try check(sessionStore.list().map(\.id) == [app.activeSessionID], "turning persistence back on saves the active session")
        app.deleteAllSessions()
        try check(sessionStore.list().isEmpty && app.sessionSummaries.isEmpty && app.finalText.isEmpty, "delete all")

        print("PASS: previous text-only and app file-input regressions")
        let spoken = Probe()
        try spoken.connect(base + "/ok", audio: true)
        try await spoken.wait { spoken.ready || spoken.ended }
        try check(spoken.ready, "audio format acknowledged")
        _ = spoken.client.append(Data(repeating: 0, count: 640))
        spoken.client.finish()
        try await spoken.wait { spoken.ended }
        try check(spoken.error == nil && spoken.audioBytes == 4800, "audio output received once despite duplicates")
        try check(spoken.events.translation(for: spoken.events.rows["source"]!).text == "你好，世界🌏。", "spoken translation still yields subtitles")
        let badFormat = Probe()
        try badFormat.connect(base + "/wrong-audio-format", audio: true)
        try await badFormat.wait { badFormat.ended }
        try check(badFormat.error != nil && !badFormat.ready, "unexpected audio sample rate rejected before capture")
        print("PASS: audio websocket events and output format verification")
        // Offline engine exercises scheduled playback and volume without playing sound on the user's speakers.
        let engine = AVAudioEngine()
        let offlineFormat = AVAudioFormat(standardFormatWithSampleRate: 24000, channels: 1)!
        try engine.enableManualRenderingMode(.offline, format: offlineFormat, maximumFrameCount: 1024)
        let player = LiveTranslateAudioPlayer(engineFactory: { engine })
        try player.start(volume: 0.5)
        try player.append(Data([[UInt8]](repeating: [0, 64], count: 2400).flatMap { $0 }))
        let rendered = AVAudioPCMBuffer(pcmFormat: offlineFormat, frameCapacity: 1024)!
        var peak: Float = 0
        for _ in 0..<8 {
            _ = try engine.renderOffline(1024, to: rendered)
            for i in 0..<Int(rendered.frameLength) { peak = max(peak, abs(rendered.floatChannelData![0][i])) }
        }
        try check(peak > 0.15 && peak < 0.3, "volume applied in offline audio render")
        var drained = false
        player.finish { drained = true }
        for _ in 0..<4 { _ = try engine.renderOffline(1024, to: rendered) }
        try await waiter.wait { drained }
        player.stop()
        print("PASS: offline playback, volume and drain")

        let empty = Probe()
        try empty.connect(base + "/ok")
        try await empty.wait { empty.ready }
        empty.client.finish()
        try await empty.wait { empty.ended }
        try check(empty.error == nil && empty.bytes == 0 && empty.events.rows.isEmpty, "connection test sends no audio")
        for route in ["/unauthorized", "/redirect", "/error", "/wrong-language", "/model-error", "/wrong-mode", "/disconnect", "/timeout"] {
            let probe = Probe(timeout: 0.1)
            try probe.connect(base + route)
            try await probe.wait { probe.ready || probe.ended }
            if probe.ready {
                if route == "/disconnect" { _ = probe.client.append(Data([0, 0])) }
                else { probe.client.finish() }
            }
            try await probe.wait { probe.ended }
            try check(probe.error != nil, "failure surfaced: \(route)")
            try check(!probe.error!.contains("mock-only"), "provider payload never leaks credentials")
        }
        var virtualTime: TimeInterval = 0
        let slowReader = Probe(uptime: { virtualTime += 16; return virtualTime })
        var speedChanges: [Bool] = []
        slowReader.client.onSlowService = { speedChanges.append($0) }
        try slowReader.connect(base + "/slow-reader")
        try await slowReader.wait { slowReader.ready }
        _ = slowReader.client.append(Data([0, 0]))
        try await slowReader.wait { speedChanges == [true, false] }
        slowReader.client.finish()
        try await slowReader.wait { slowReader.ended }
        for (route, kind) in [("/rate-limited", LiveCloudEndKind.rateLimited), ("/no-semantic", .noResult), ("/no-semantic-close", .noResult)] {
            let probe = Probe()
            try probe.connect(base + route)
            try await probe.wait { probe.ready || probe.ended }
            if probe.ready { _ = probe.client.append(Data([0, 0])) }
            try await probe.wait { probe.ended }
            try check(probe.client.endKind == kind && probe.error == kind.message, "classified service end: " + route)
        }
        let cancel = Probe()
        try cancel.connect(base + "/ok")
        try await cancel.wait { cancel.ready }
        try check(!cancel.client.append(Data(repeating: 0, count: 320_001)), "bounded audio queue")
        cancel.client.cancel()
        try await Task.sleep(nanoseconds: 100_000_000)
        let callbacks = cancel.callbacks
        try await Task.sleep(nanoseconds: 200_000_000)
        try check(cancel.callbacks == callbacks && !cancel.ended, "cancel suppresses subsequent transport callbacks")

        // AppModel audio source persistence, idle-only switching lock, echo hint and permission gating.
        let audioSuite = "test.appmodel.audiosource.\(UUID().uuidString)"
        let audioDefaults = UserDefaults(suiteName: audioSuite)!
        defer { audioDefaults.removePersistentDomain(forName: audioSuite) }
        var screenGranted = false
        var micGranted = false
        let audioApp = AppModel(
            defaults: audioDefaults,
            integrateSystem: false,
            liveAllowLocalhost: true,
            screenCaptureAuthorized: { screenGranted },
            requestMicrophoneAccess: { $0(micGranted) }
        )
        defer { audioApp.shutdown() }
        try check(audioApp.audioSource == "microphone", "fresh AppModel defaults to microphone")
        try check(!audioApp.screenCaptureAuthorized && audioApp.screenCapturePermission == "未允许", "screen capture preflight reflects unauthorized")
        // Verify connecting state locks switching, then ready state allows switching.
        audioApp.shutdown()
        audioApp.state = "connecting"
        audioApp.setAudioSource("system_mix")
        try check(audioApp.audioSource == "microphone", "audioSource must stay locked while connecting")
        audioApp.state = "ready"
        audioApp.setAudioSource("system_mix")
        try check(audioApp.audioSource == "system_mix", "idle switch to system_mix succeeds")
        try check(audioApp.shouldShowEchoHint, "system_mix without headphones shows non-blocking echo hint")

        // Persistence across relaunch.
        let restoredAudioApp = AppModel(
            defaults: audioDefaults,
            integrateSystem: false,
            liveAllowLocalhost: true,
            screenCaptureAuthorized: { true },
            requestMicrophoneAccess: { $0(true) }
        )
        defer { restoredAudioApp.shutdown() }
        restoredAudioApp.shutdown()
        try check(restoredAudioApp.audioSource == "system_mix", "AppModel restores saved system_mix mode")
        try check(restoredAudioApp.screenCaptureAuthorized && restoredAudioApp.screenCapturePermission == "已允许", "screen capture preflight reflects authorized")

        // Idle-only switching lock.
        restoredAudioApp.state = "recording"
        restoredAudioApp.setAudioSource("microphone")
        try check(restoredAudioApp.audioSource == "system_mix", "audioSource must stay locked while recording")
        restoredAudioApp.state = "ready"
        restoredAudioApp.setAudioSource("system")
        try check(restoredAudioApp.audioSource == "system", "audioSource unlocks when idle/ready")

        // Permission gates in system and system_mix modes:
        // - CGPreflightScreenCaptureAccess() == false must NOT hard-block start() (SCShareableContent/SCStream is authoritative).
        // - Microphone permission IS strictly gated in system_mix mode.
        func waitCondition(_ condition: () -> Bool) async throws {
            for _ in 0..<200 {
                if condition() { return }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            throw LiveTestError(message: "Timed out waiting for audio permission check")
        }
        audioApp.state = "ready"
        audioApp.setAudioSource("system")
        screenGranted = false
        audioApp.start()
        try check(audioApp.error.isEmpty && audioApp.canStop, "system mode must not hard-block start() when CGPreflightScreenCaptureAccess() is false: \(audioApp.error)")
        audioApp.stop()

        audioApp.state = "ready"
        audioApp.setAudioSource("system_mix")
        micGranted = false; screenGranted = false
        audioApp.start()
        try await waitCondition { !audioApp.error.isEmpty }
        try check(audioApp.error.contains("麦克风权限"), "system_mix missing mic permission must block with mic guidance: \(audioApp.error)")

        audioApp.error = ""
        audioApp.state = "ready"
        micGranted = true; screenGranted = false
        audioApp.start()
        try await waitCondition { audioApp.canStop }
        try check(audioApp.error.isEmpty, "system_mix with mic granted must not hard-block on CGPreflightScreenCaptureAccess(): \(audioApp.error)")
        audioApp.stop()

        print("PASS: configuration, credential namespace, independent startup, model bypass, mode locks and restoration")
        print("PASS: WebSocket handshake, PCM ordering, association, duplicate events, Unicode, tail drain, empty session, cancellation, repeated sessions, errors and timeouts")
        print("PASS: audio source persistence, idle-only switching lock, echo hint and system/mix permission gates")

        // MARK: - Built-in 3-slot migration & reset tests
        try runBuiltInServiceMigrationTests()

        // MARK: - Gemini Live API tests
        try await runGeminiLiveTests(audioURL: audioURL)
        try await runSeedLiveInterpretTests(qwenBase: base, audioURL: audioURL)
        try await runSonioxTests(qwenBase: base, audioURL: audioURL)
        try await runErrorLogTests(qwenBase: base, audioURL: audioURL)
        try runSubtitleLinkageTests()
        try await runSessionAudioAppModelTests(base: base, audioURL: audioURL)
    }

    @MainActor static func runBuiltInServiceMigrationTests() throws {
        // 1. Default catalog always provides the fixed 3 built-in slots.
        let defaultCatalog = LiveServiceCatalog()
        try check(defaultCatalog.profiles.map(\.id) == [
            LiveServiceProfile.qwenDefaultID,
            LiveServiceProfile.geminiDefaultID,
            LiveServiceProfile.volcAstDefaultID,
            LiveServiceProfile.sonioxDefaultID,
        ], "default catalog has fixed 4 built-in slots")
        try check(defaultCatalog.selectedID == LiveServiceProfile.qwenDefaultID, "Qwen is selected by default")
        try check(defaultCatalog.profile(id: LiveServiceProfile.geminiDefaultID)?.modelID == GeminiLiveProtocol.defaultModelID,
                  "Gemini default model references GeminiLiveProtocol.defaultModelID")

        // 2. Lossless migration from v0.9.0 multi-profile JSON with dirty/custom entries.
        let legacyProfiles: [[String: Any]] = [
            [
                "id": "qwen-default",
                "name": "Qwen LiveTranslate",
                "endpoint": LiveServiceProfile.qwenDefaultEndpoint,
                "modelID": LiveServiceProfile.qwenDefaultModelID,
                "protocolID": LiveServiceProfile.qwenProtocolID,
                "version": LiveServiceProfile.qwenVersion,
            ],
            [
                "id": "qwen2",
                "name": "国内专属",
                "endpoint": "wss://ws-cn-shanghai.aliyuncs.com/api-ws/v1/realtime",
                "modelID": "qwen3.8-custom",
                "protocolID": LiveServiceProfile.qwenProtocolID,
                "version": LiveServiceProfile.qwenVersion,
                "turnDetection": "speaker_detection",
                "threshold": 0.7,
                "silenceMS": 1400,
            ],
            [
                "id": "dirty-broken",
                "name": "新配置",
                "endpoint": "wss://broken.example.com/ws",
                "modelID": "",
                "protocolID": LiveServiceProfile.volcAstProtocolID,
                "version": LiveServiceProfile.volcAstVersion,
            ],
            [
                "id": "volc-custom",
                "name": "火山海外",
                "endpoint": "wss://openspeech.byteplusapi.com/api/v4/ast/v2/translate",
                "modelID": "volc.service_type.99999",
                "protocolID": LiveServiceProfile.volcAstProtocolID,
                "version": LiveServiceProfile.volcAstVersion,
                "sourceLanguage": "zhen",
                "appKey": "legacy-app-123",
            ],
            [
                "id": "gemini-old",
                "name": "旧 Gemini",
                "endpoint": LiveServiceProfile.geminiDefaultEndpoint,
                "modelID": LiveServiceProfile.legacyGeminiDefaultModelID,
                "protocolID": LiveServiceProfile.geminiProtocolID,
                "version": LiveServiceProfile.geminiVersion,
            ],
        ]
        let legacyConfigData = try JSONSerialization.data(withJSONObject: [
            "enabled": true,
            "language": "zh",
            "catalog": [
                "selectedID": "qwen2",
                "profiles": legacyProfiles,
            ],
        ])
        let migratedConfig = try JSONDecoder().decode(LiveTranslateConfiguration.self, from: legacyConfigData)
        try check(migratedConfig.catalog.profiles.map(\.id) == [
            LiveServiceProfile.qwenDefaultID,
            LiveServiceProfile.geminiDefaultID,
            LiveServiceProfile.volcAstDefaultID,
            LiveServiceProfile.sonioxDefaultID,
        ], "migrated catalog converges to fixed 4 built-in slots; Soniox gets its defaults")
        try check(migratedConfig.catalog.selectedID == LiveServiceProfile.qwenDefaultID, "selected qwen2 maps to qwen-default")
        try check(migratedConfig.profile.name == LiveServiceProfile.qwenDisplayName, "canonical Qwen display name restored")
        try check(migratedConfig.profile.endpoint == "wss://ws-cn-shanghai.aliyuncs.com/api-ws/v1/realtime"
                  && migratedConfig.profile.modelID == "qwen3.8-custom"
                  && migratedConfig.profile.turnDetection == "speaker_detection"
                  && migratedConfig.profile.silenceMS == 1400, "selected Qwen custom endpoint, model, and VAD preserved")
        try check(migratedConfig.keyAccount == "livetranslate:wss://ws-cn-shanghai.aliyuncs.com/api-ws/v1/realtime",
                  "keyAccount preserved verbatim after migration")
        let migratedVolc = migratedConfig.catalog.profile(id: LiveServiceProfile.volcAstDefaultID)!
        try check(migratedVolc.endpoint == "wss://openspeech.byteplusapi.com/api/v4/ast/v2/translate"
                  && migratedVolc.modelID == "volc.service_type.99999"
                  && migratedVolc.sourceLanguage == "zhen",
                  "valid customized volc-ast preserved over dirty broken entry")
        // The legacy volc-ast appKey (dual-credential auth, issue #67) is dropped and never written again,
        // so the saved configuration and the copied probe configuration carry no credential field.
        let reencodedConfig = String(decoding: try JSONEncoder().encode(migratedConfig), as: UTF8.self)
        try check(!reencodedConfig.contains("appKey") && !reencodedConfig.contains("legacy-app-123"),
                  "legacy appKey dropped from re-encoded configuration")

        // 3. Legacy Gemini default models (v0.9.0 2.5-flash & v0.9.1/0.9.2 3.5-live-translate) auto-upgrade on the default endpoint
        //    while custom endpoints, custom models, and multi-candidate customized entries stay untouched.
        let futureGeminiDefault = "models/gemini-4.5-live-translate"
        for legacyModel in [
            LiveServiceProfile.legacyGeminiDefaultModelID,
            LiveServiceProfile.legacyGemini35DefaultModelID,
            "  " + LiveServiceProfile.legacyGemini35DefaultModelID + " ",
        ] {
            let oldGeminiProfile = LiveServiceProfile(
                id: "g-old", name: "Old Gemini",
                endpoint: LiveServiceProfile.geminiDefaultEndpoint,
                modelID: legacyModel,
                protocolID: LiveServiceProfile.geminiProtocolID,
                version: LiveServiceProfile.geminiVersion
            )
            let upgradedCatalog = LiveServiceCatalog.migrate(
                profiles: [oldGeminiProfile],
                selectedID: "g-old",
                currentGeminiDefaultModel: futureGeminiDefault
            )
            try check(upgradedCatalog.selectedID == LiveServiceProfile.geminiDefaultID, "legacy Gemini selection maps to gemini-default")
            try check(upgradedCatalog.selected.modelID == futureGeminiDefault, "legacy default Gemini model auto-upgrades to current default: \(legacyModel)")
            try check(!oldGeminiProfile.isCustomizedFromDefault(geminiDefaultModel: futureGeminiDefault), "legacy default Gemini model is not treated as customized: \(legacyModel)")
        }

        // Custom proxy endpoint with a legacy default model ID keeps its pinned model verbatim.
        let proxyGemini = LiveServiceProfile(
            id: "g-proxy", name: "Proxy Gemini",
            endpoint: "wss://gemini-proxy.example.com/ws/BidiGenerateContent",
            modelID: LiveServiceProfile.legacyGemini35DefaultModelID,
            protocolID: LiveServiceProfile.geminiProtocolID,
            version: LiveServiceProfile.geminiVersion
        )
        let proxyMigrated = LiveServiceCatalog.migrate(
            profiles: [proxyGemini],
            selectedID: "g-proxy",
            currentGeminiDefaultModel: futureGeminiDefault
        )
        try check(proxyMigrated.selected.modelID == LiveServiceProfile.legacyGemini35DefaultModelID
                  && proxyMigrated.selected.endpoint == proxyGemini.endpoint,
                  "custom endpoint preserves legacy Gemini model ID without rewriting")

        // Multi-candidate Gemini migration: a customized Gemini entry beats a legacy 3.5 default entry when another protocol is selected.
        let legacy35Candidate = LiveServiceProfile.geminiDefault(modelID: LiveServiceProfile.legacyGemini35DefaultModelID)
        let customGeminiCandidate = LiveServiceProfile(
            id: "g-custom-win", name: "Gemini Custom",
            endpoint: LiveServiceProfile.geminiDefaultEndpoint,
            modelID: "models/gemini-4-live",
            protocolID: LiveServiceProfile.geminiProtocolID,
            version: LiveServiceProfile.geminiVersion
        )
        let competingCatalog = LiveServiceCatalog.migrate(
            profiles: [LiveServiceProfile.qwenDefault(), legacy35Candidate, customGeminiCandidate],
            selectedID: LiveServiceProfile.qwenDefaultID,
            currentGeminiDefaultModel: futureGeminiDefault
        )
        try check(competingCatalog.profile(id: LiveServiceProfile.geminiDefaultID)?.modelID == "models/gemini-4-live",
                  "customized Gemini candidate wins over legacy 3.5 default candidate during migration")

        for customModel in [
            "models/gemini-4-live",
            "models/gemini-3.8-live",
            "projects/my-proj/locations/us-central1/publishers/google/models/gemini-4-live-translate",
            "projects/my-proj/locations/us-central1/publishers/google/models/gemini-live-2.5-flash-native-audio",
        ] {
            let customGemini = LiveServiceProfile(
                id: "g-custom", name: "Vertex Custom",
                endpoint: "wss://us-central1-aiplatform.googleapis.com/ws/google.cloud.aiplatform.v1beta1.LlmBidiService/BidiGenerateContent",
                modelID: customModel,
                protocolID: LiveServiceProfile.geminiProtocolID,
                version: LiveServiceProfile.geminiVersion
            )
            let preserved = LiveServiceCatalog.migrate(
                profiles: [customGemini],
                selectedID: "g-custom",
                currentGeminiDefaultModel: futureGeminiDefault
            )
            try check(preserved.selected.modelID == customModel, "custom Gemini model ID preserved verbatim: \(customModel)")
            try check(preserved.selected.endpoint == customGemini.endpoint, "custom Gemini endpoint preserved verbatim")
        }

        // 4. resetToDefault restores only the active service without deleting API keys or touching other slots.
        let migSuite = "recorder.mig.tests.\(UUID().uuidString)"
        let migDefaults = UserDefaults(suiteName: migSuite)!
        defer { migDefaults.removePersistentDomain(forName: migSuite) }
        try migratedConfig.save(defaults: migDefaults)
        try APIKeyStore.save("secret-qwen-default", endpoint: "livetranslate:" + LiveServiceProfile.qwenDefaultEndpoint)
        try APIKeyStore.save("secret-volc-custom", endpoint: "livetranslate:" + migratedVolc.endpoint)
        let migApp = AppModel(
            defaults: migDefaults,
            integrateSystem: false,
            liveKeyReader: { try APIKeyStore.read(endpoint: $0) }
        )
        defer { migApp.shutdown() }
        // Only Seed 2.0 (migratedVolc) has a saved key besides Qwen; Gemini has no key.
        try check(migApp.configuredAlternativeLiveProfiles.map(\.id) == [LiveServiceProfile.volcAstDefaultID],
                  "slow-service switcher only surfaces other built-in services with saved keys")

        // Recording lock prevents switching or resetting while recording.
        migApp.state = "recording"
        migApp.selectLiveProfile(LiveServiceProfile.volcAstDefaultID)
        migApp.resetLiveProfileToDefault()
        try check(migApp.liveConfiguration.profile.id == LiveServiceProfile.qwenDefaultID
                  && migApp.liveConfiguration.profile.modelID == "qwen3.8-custom",
                  "recording state locks service switching and reset")
        migApp.state = "ready"

        // Reset Qwen slot back to default: Qwen resets, Seed 2.0 stays customized, API keys stay intact.
        migApp.resetLiveProfileToDefault()
        try check(migApp.liveProfile == LiveServiceProfile.qwenDefault(), "resetLiveProfileToDefault restores official Qwen defaults")
        try check(migApp.liveConfiguration.catalog.profile(id: LiveServiceProfile.volcAstDefaultID) == migratedVolc,
                  "resetting Qwen leaves Seed-LiveInterpret 2.0 untouched")
        try check(try APIKeyStore.read(endpoint: "livetranslate:" + LiveServiceProfile.qwenDefaultEndpoint) == "secret-qwen-default",
                  "resetting does not delete saved API key")
        try check(migApp.hasLiveKey(for: LiveServiceProfile.qwenDefault()), "hasLiveKey reflects saved key on restored default endpoint")
        try check(!migApp.hasLiveKey(for: LiveServiceProfile.geminiDefault()), "unconfigured Gemini reports no key")
        print("PASS: fixed 4-slot catalog migration, legacy Gemini model upgrade, resetToDefault isolation and configured-key filtering")
    }

    @MainActor static func runGeminiLiveTests(audioURL: URL) async throws {
        // 1. Protocol switching, default model, model classification, URL validation, and backward-compatible decoding.
        try check(GeminiLiveProtocol.defaultModelID == "models/gemini-4-live-translate",
                  "Gemini default model upgraded to Gemini 4 Live Translate")
        try check(LiveServiceProfile.geminiDefaultModelID == "models/gemini-4-live-translate",
                  "LiveServiceProfile inherits Gemini 4 default live-translate model")

        let qwenDefault = LiveServiceProfile()
        let switchedToGemini = qwenDefault.switchingProtocol(to: LiveServiceProfile.geminiProtocolID)
        try check(switchedToGemini.protocolID == "gemini-live" && switchedToGemini.version == "1.0", "switch to Gemini Live")
        try check(switchedToGemini.endpoint == GeminiLiveProtocol.defaultEndpoint, "Gemini default endpoint populated")
        try check(switchedToGemini.modelID == GeminiLiveProtocol.defaultModelID, "Gemini default model populated")
        let switchedBack = switchedToGemini.switchingProtocol(to: LiveServiceProfile.qwenProtocolID)
        try check(switchedBack.endpoint == LiveServiceProfile.qwenDefaultEndpoint && switchedBack.modelID == LiveServiceProfile.qwenDefaultModelID, "switch back to Qwen defaults")
        let switchedFromLegacy35 = LiveServiceProfile.geminiDefault(modelID: LiveServiceProfile.legacyGemini35DefaultModelID)
            .switchingProtocol(to: LiveServiceProfile.qwenProtocolID)
        try check(switchedFromLegacy35.endpoint == LiveServiceProfile.qwenDefaultEndpoint
                  && switchedFromLegacy35.modelID == LiveServiceProfile.qwenDefaultModelID,
                  "switchingProtocol replaces legacy 3.5 Gemini default model with target protocol default")

        var custom = qwenDefault
        custom.endpoint = "wss://proxy.example.com/live"
        custom.modelID = "custom-model"
        let customGemini = custom.switchingProtocol(to: LiveServiceProfile.geminiProtocolID)
        try check(customGemini.endpoint == "wss://proxy.example.com/live" && customGemini.modelID == "custom-model", "custom values preserved across protocol switch")

        try check(GeminiLiveProtocol.normalizedModelName("gemini-4-live-translate") == "models/gemini-4-live-translate", "auto-prefix models/ for Gemini 4 live-translate")
        try check(GeminiLiveProtocol.normalizedModelName("gemini-3.5-live-translate-preview") == "models/gemini-3.5-live-translate-preview", "auto-prefix models/ for legacy live-translate")
        try check(GeminiLiveProtocol.normalizedModelName("gemini-2.5-flash-native-audio-preview-12-2025") == "models/gemini-2.5-flash-native-audio-preview-12-2025", "auto-prefix models/")
        try check(GeminiLiveProtocol.normalizedModelName("models/gemini-2.0-flash-exp") == "models/gemini-2.0-flash-exp", "keep models/ prefix")
        let vertexModel = "projects/p/locations/us-central1/publishers/google/models/gemini-live-2.5-flash-native-audio"
        let vertexTranslateModel = "projects/p/locations/us-central1/publishers/google/models/gemini-4-live-translate"
        let vertex4LiveModel = "projects/p/locations/us-central1/publishers/google/models/gemini-4-live"
        let vertex38LiveModel = "projects/p/locations/us-central1/publishers/google/models/gemini-3.8-live"
        try check(GeminiLiveProtocol.normalizedModelName(vertexModel) == vertexModel, "preserve Vertex AI model path")
        try check(GeminiLiveProtocol.normalizedModelName(vertexTranslateModel) == vertexTranslateModel, "preserve Vertex AI live-translate model path")

        // Model classification across bare, models/, and Vertex AI paths.
        for dedicated in [
            "gemini-4-live-translate",
            "models/gemini-4-live-translate",
            "gemini-3.5-live-translate-preview",
            "models/gemini-3.5-live-translate-preview",
            vertexTranslateModel,
        ] {
            try check(GeminiLiveProtocol.isDedicatedTranslateModel(modelID: dedicated), "dedicated translate model recognized: \(dedicated)")
            try check(GeminiLiveProtocol.requiresAudioModality(modelID: dedicated), "dedicated translate model requires AUDIO modality: \(dedicated)")
        }
        for audioOnlyGeneral in [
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
            vertexModel
        ] {
            try check(!GeminiLiveProtocol.isDedicatedTranslateModel(modelID: audioOnlyGeneral), "general Live model not classified as dedicated translate: \(audioOnlyGeneral)")
            try check(GeminiLiveProtocol.requiresAudioModality(modelID: audioOnlyGeneral), "audio-only general Live model requires AUDIO modality: \(audioOnlyGeneral)")
        }
        for textCapable in [
            "models/gemini-2.0-flash-exp",
            "models/gemini-2.4-live",
            "models/gemini-2.0-flash-2024-live",
            "models/gemini-40-live",
            "projects/my-4-live-app/locations/us-central1/publishers/google/models/gemini-2.0-flash-exp",
            "projects/my-live-translate-app/locations/us-central1/publishers/google/models/gemini-2.0-flash-exp",
        ] {
            try check(!GeminiLiveProtocol.isDedicatedTranslateModel(modelID: textCapable), "text-capable model not dedicated translate: \(textCapable)")
            try check(!GeminiLiveProtocol.requiresAudioModality(modelID: textCapable), "text-capable model supports TEXT modality: \(textCapable)")
        }

        // BCP-47 targetLanguageCode mapping for all app target languages.
        for (appLang, expectedBCP47) in [
            ("zh", "zh-Hans"), ("zh-CN", "zh-Hans"), ("zh-TW", "zh-Hant"),
            ("en", "en"), ("ja", "ja"), ("ko", "ko"),
            ("fr", "fr"), ("de", "de"), ("es", "es"), ("ru", "ru")
        ] {
            try check(GeminiLiveProtocol.targetLanguageCode(for: appLang) == expectedBCP47,
                      "targetLanguageCode(\(appLang)) == \(expectedBCP47)")
        }

        let minimalGeminiJSON = Data(#"{"id":"g1","name":"Gemini","endpoint":"wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent","modelID":"gemini-2.5-flash-native-audio-preview-12-2025","protocolID":"gemini-live","version":"1.0"}"#.utf8)
        let decodedGemini = try JSONDecoder().decode(LiveServiceProfile.self, from: minimalGeminiJSON)
        try check(decodedGemini.isGeminiLive && decodedGemini.inputFormat == "pcm", "minimal Gemini profile decodes cleanly")
        try decodedGemini.validate()

        var aiStudioConfig = LiveTranslateConfiguration()
        aiStudioConfig.catalog.use(LiveServiceProfile(
            id: "g-ai", name: "Gemini AI Studio",
            endpoint: "wss://GENERATIVELANGUAGE.GOOGLEAPIS.COM:443/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent",
            modelID: GeminiLiveProtocol.defaultModelID,
            protocolID: LiveServiceProfile.geminiProtocolID, version: LiveServiceProfile.geminiVersion
        ))
        let normAI = try aiStudioConfig.normalized()
        try check(normAI.endpoint == GeminiLiveProtocol.defaultEndpoint, "Gemini AI Studio endpoint normalized")
        try check(try normAI.url().absoluteString == GeminiLiveProtocol.defaultEndpoint, "Gemini URL has no ?model= query")
        try check(!GeminiLiveProtocol.usesBearerAuth(url: try normAI.url(), key: "AIzaMock"), "AI Studio uses x-goog-api-key")
        try check(GeminiLiveProtocol.usesBearerAuth(url: try normAI.url(), key: "ya29.mock"), "OAuth2 token uses Bearer")

        let vertexEndpoint = "wss://us-central1-aiplatform.googleapis.com/ws/google.cloud.aiplatform.v1beta1.LlmBidiService/BidiGenerateContent"
        var vertexConfig = LiveTranslateConfiguration()
        vertexConfig.catalog.use(LiveServiceProfile(
            id: "g-vx", name: "Vertex AI", endpoint: vertexEndpoint, modelID: vertexModel,
            protocolID: LiveServiceProfile.geminiProtocolID, version: LiveServiceProfile.geminiVersion
        ))
        try check(try vertexConfig.url().absoluteString == vertexEndpoint, "Vertex AI URL accepted")
        try check(GeminiLiveProtocol.usesBearerAuth(url: try vertexConfig.url(), key: "oauth-token"), "Vertex AI uses Bearer auth")

        for bad in [
            GeminiLiveProtocol.defaultEndpoint + "?key=secret",
            GeminiLiveProtocol.defaultEndpoint + "?model=x",
            "https://generativelanguage.googleapis.com/ws/foo",
            "wss://user:secret@generativelanguage.googleapis.com/ws/foo",
            "wss://generativelanguage.googleapis.com/"
        ] {
            var badCfg = LiveTranslateConfiguration()
            badCfg.catalog.use(LiveServiceProfile(
                id: "bad", name: "Bad", endpoint: bad, modelID: GeminiLiveProtocol.defaultModelID,
                protocolID: LiveServiceProfile.geminiProtocolID, version: LiveServiceProfile.geminiVersion
            ))
            try check((try? badCfg.url()) == nil, "unsafe Gemini URL rejected: \(bad)")
        }

        // Verify setup payload structure for dedicated translate vs general Live models.
        let dedicatedSetup = (GeminiLiveProtocol.setupPayload(configuration: normAI)["setup"] as! [String: Any])
        let dedicatedGen = (dedicatedSetup["generationConfig"] as! [String: Any])
        let dedicatedModalities = (dedicatedGen["responseModalities"] as! [String])
        let dedicatedTC = (dedicatedGen["translationConfig"] as? [String: Any])
        try check(dedicatedSetup["model"] as? String == "models/gemini-4-live-translate",
                  "dedicated setup uses default Gemini 4 live-translate model")
        try check(dedicatedModalities == ["AUDIO"] && dedicatedSetup["outputAudioTranscription"] != nil && dedicatedSetup["inputAudioTranscription"] != nil,
                  "dedicated live-translate model requests AUDIO + input/outputAudioTranscription even when audioOutput is false")
        try check(dedicatedSetup["translationConfig"] == nil && dedicatedSetup["systemInstruction"] == nil,
                  "dedicated live-translate places translationConfig inside generationConfig and omits systemInstruction")
        try check(dedicatedTC?["targetLanguageCode"] as? String == "zh-Hans" && (dedicatedTC?["echoTargetLanguage"] as? Bool) == false,
                  "dedicated live-translate sets targetLanguageCode=zh-Hans and echoTargetLanguage=false")

        for generalModel in [
            "models/gemini-4-live",
            "models/gemini-3.8-live",
            "models/gemini-3.1-flash-live-preview",
            "models/gemini-2.5-flash-native-audio-preview-12-2025",
            vertexModel
        ] {
            var genCfg = normAI
            genCfg.language = "ja"
            var genProfile = normAI.profile; genProfile.modelID = generalModel
            genCfg.catalog.use(genProfile)
            let genSetup = (GeminiLiveProtocol.setupPayload(configuration: genCfg)["setup"] as! [String: Any])
            let genConfig = (genSetup["generationConfig"] as! [String: Any])
            let genModalities = (genConfig["responseModalities"] as! [String])
            let sysParts = ((genSetup["systemInstruction"] as? [String: Any])?["parts"] as? [[String: Any]])
            try check(genModalities == ["AUDIO"] && genSetup["outputAudioTranscription"] != nil && genSetup["inputAudioTranscription"] != nil,
                      "general audio-only model requests AUDIO + outputAudioTranscription: \(generalModel)")
            try check(genConfig["translationConfig"] == nil && genSetup["translationConfig"] == nil,
                      "general Live model omits translationConfig: \(generalModel)")
            try check((sysParts?.first?["text"] as? String)?.contains("Japanese") == true,
                      "general Live model retains strict interpreter systemInstruction: \(generalModel)")
        }

        var textOnlyConfig = normAI
        var textProfile = normAI.profile; textProfile.modelID = "gemini-2.0-flash-exp"
        textOnlyConfig.catalog.use(textProfile)
        let textSetup = (GeminiLiveProtocol.setupPayload(configuration: textOnlyConfig)["setup"] as! [String: Any])
        let textGen = (textSetup["generationConfig"] as! [String: Any])
        let textModalities = (textGen["responseModalities"] as! [String])
        try check(textModalities == ["TEXT"] && textSetup["outputAudioTranscription"] == nil && textGen["translationConfig"] == nil && textSetup["systemInstruction"] != nil,
                  "non-audio-only general model uses TEXT modality + systemInstruction without translationConfig when audioOutput is false")

        // Verify output audio PCM MIME type and sample rate validation.
        try check(GeminiLiveProtocol.isSupportedOutputAudioPCMMimeType("audio/pcm"), "omitted rate defaults to 24 kHz")
        try check(GeminiLiveProtocol.isSupportedOutputAudioPCMMimeType("audio/pcm;rate=24000"), "explicit 24 kHz rate accepted")
        try check(GeminiLiveProtocol.isSupportedOutputAudioPCMMimeType("AUDIO/PCM; rate = 24000 ; endian=little"), "parameter spacing & case accepted")
        try check(!GeminiLiveProtocol.isSupportedOutputAudioPCMMimeType("audio/pcm;rate=16000"), "16 kHz output audio rejected")
        try check(!GeminiLiveProtocol.isSupportedOutputAudioPCMMimeType("audio/pcm;rate=bad"), "non-numeric rate rejected")
        try check(!GeminiLiveProtocol.isSupportedOutputAudioPCMMimeType("audio/wav;rate=24000"), "non-PCM MIME rejected")

        guard let geminiBase = ProcessInfo.processInfo.environment["RECORDER_GEMINI_MOCK"] else {
            throw LiveTestError(message: "Use scripts/test_livetranslate.sh (RECORDER_GEMINI_MOCK missing)")
        }

        func makeGeminiConfig(route: String, audio: Bool = false, timing: LiveTranslatePlaybackTiming = .streaming,
                              modelID: String = GeminiLiveProtocol.defaultModelID,
                              language: String = "zh") -> LiveTranslateConfiguration {
            var cfg = LiveTranslateConfiguration(enabled: true, language: language, audioOutput: audio, playbackTiming: timing)
            cfg.catalog.use(LiveServiceProfile(
                id: "gemini-test", name: "Gemini Live", endpoint: geminiBase + route, modelID: modelID,
                protocolID: LiveServiceProfile.geminiProtocolID, version: LiveServiceProfile.geminiVersion
            ))
            return cfg
        }

        func wait(_ condition: () -> Bool) async throws {
            for _ in 0..<600 {
                if condition() { return }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            throw LiveTestError(message: "Timed out waiting for Gemini mock fixture")
        }

        // 2. Connection test (0 audio) finishes immediately and cleanly.
        do {
            let session = GeminiLiveSession(allowLocalhost: true)
            var ready = false, ended = false, endError: String? = nil
            var updates: [LiveTranslationUpdate] = []
            session.onReady = { ready = true; session.finish() }
            session.onEvent = { if case .update(let u) = $0 { updates.append(u) } }
            session.onEnd = { endError = $0; ended = true }
            try session.start(configuration: makeGeminiConfig(route: "/ok"), key: "mock-gemini", sessionID: "t1")
            try await wait { ended }
            try check(ready && endError == nil && updates.isEmpty, "Gemini connection test succeeds without audio")
        }

        // 3. TEXT modality (non-native-audio model), native-audio silent mode, and AUDIO playback (.streaming & .afterFinal).
        do {
            let session = GeminiLiveSession(allowLocalhost: true)
            var ready = false, ended = false, endError: String? = nil
            var lastUpdate: LiveTranslationUpdate?
            var audioBytes = 0
            session.onReady = { ready = true }
            session.onEvent = {
                switch $0 {
                case .update(let u): lastUpdate = u
                case .audio(let d): audioBytes += d.count
                default: break
                }
            }
            session.onEnd = { endError = $0; ended = true }
            try session.start(configuration: makeGeminiConfig(route: "/ok", audio: false, modelID: "gemini-2.0-flash-exp"), key: "mock-gemini", sessionID: "t2")
            try await wait { ready || ended }
            try check(ready, "TEXT modality ready")
            try check(session.append(Data(repeating: 0, count: 640)), "append audio accepted")
            session.finish()
            try await wait { ended }
            try check(endError == nil && audioBytes == 0, "TEXT modality completed cleanly")
            try check(lastUpdate?.source == "Hello world." && lastUpdate?.translation == "你好，世界🌏。" && lastUpdate?.committed == true,
                      "TEXT modality source and translation finalized without thought leak")
        }

        do {
            let session = GeminiLiveSession(allowLocalhost: true)
            var ready = false, ended = false, endError: String? = nil
            var audioBytes = 0
            var lastUpdate: LiveTranslationUpdate?
            session.onReady = { ready = true }
            session.onEvent = {
                switch $0 {
                case .update(let u): lastUpdate = u
                case .audio(let d): audioBytes += d.count
                default: break
                }
            }
            session.onEnd = { endError = $0; ended = true }
            try session.start(configuration: makeGeminiConfig(route: "/ok", audio: false), key: "mock-gemini", sessionID: "t3")
            try await wait { ready || ended }
            try check(ready && session.append(Data(repeating: 0, count: 640)), "native-audio silent ready")
            session.finish()
            try await wait { ended }
            try check(endError == nil && audioBytes == 0 && lastUpdate?.translation == "你好，世界🌏。",
                      "native-audio with audioOutput=false discards audio and preserves subtitles")
        }

        for timing in [LiveTranslatePlaybackTiming.streaming, .afterFinal] {
            let session = GeminiLiveSession(allowLocalhost: true)
            var ready = false, ended = false, endError: String? = nil
            var audioBytes = 0
            var replayBytes = 0
            session.onReady = { ready = true }
            session.onEvent = {
                switch $0 {
                case .audio(let d): audioBytes += d.count
                case .replayClip(_, let pcm): replayBytes += pcm.count
                default: break
                }
            }
            session.onEnd = { endError = $0; ended = true }
            try session.start(configuration: makeGeminiConfig(route: "/ok", audio: true, timing: timing), key: "mock-gemini", sessionID: "t4-\(timing)")
            try await wait { ready || ended }
            try check(ready && session.append(Data(repeating: 0, count: 640)), "audio mode ready")
            session.finish()
            try await wait { ended }
            try check(endError == nil && audioBytes == 4800 && replayBytes == 4800,
                      "Gemini 24 kHz PCM odd-byte reassembly and replay clip (\(timing))")
        }

        // 3b. Dedicated live-translate targetLanguageCode wire verification, general Live model fallback, and continuous multi-fragment streaming.
        for (appLang, expectedBCP47) in [("zh", "zh-Hans"), ("en", "en"), ("ja", "ja"), ("ko", "ko"), ("fr", "fr"), ("de", "de"), ("es", "es"), ("ru", "ru")] {
            let session = GeminiLiveSession(allowLocalhost: true)
            var ready = false, ended = false, endError: String? = nil
            session.onReady = { ready = true; session.finish() }
            session.onEnd = { endError = $0; ended = true }
            try session.start(configuration: makeGeminiConfig(route: "/expect-lang/\(expectedBCP47)", audio: false, language: appLang),
                              key: "mock-gemini", sessionID: "lang-\(appLang)")
            try await wait { ended }
            try check(ready && endError == nil, "live-translate wire targetLanguageCode verified: \(appLang) -> \(expectedBCP47)")
        }

        for compatModel in [
            "models/gemini-4-live",
            "models/gemini-3.8-live",
            "models/gemini-3.1-flash-live-preview",
            "models/gemini-2.5-flash-native-audio-preview-12-2025",
            vertexModel
        ] {
            let session = GeminiLiveSession(allowLocalhost: true)
            var ready = false, ended = false, endError: String? = nil
            var audioBytes = 0
            var lastUpdate: LiveTranslationUpdate?
            session.onReady = { ready = true }
            session.onEvent = {
                switch $0 {
                case .update(let u): lastUpdate = u
                case .audio(let d): audioBytes += d.count
                default: break
                }
            }
            session.onEnd = { endError = $0; ended = true }
            try session.start(configuration: makeGeminiConfig(route: "/ok", audio: false, modelID: compatModel),
                              key: "mock-gemini", sessionID: "compat-\(compatModel)")
            try await wait { ready || ended }
            try check(ready && session.append(Data(repeating: 0, count: 640)), "general Live model ready without 1007: \(compatModel)")
            session.finish()
            try await wait { ended }
            try check(endError == nil && audioBytes == 0 && lastUpdate?.translation == "你好，世界🌏。",
                      "general Live model sends systemInstruction without translationConfig and discards audio in subtitle-only mode: \(compatModel)")
        }

        // Continuous multi-turn streaming on dedicated live-translate model: silent mode (zero audio) and playback mode (24 kHz PCM).
        for audioMode in [false, true] {
            let session = GeminiLiveSession(allowLocalhost: true)
            var ready = false, ended = false, endError: String? = nil
            var audioBytes = 0
            var replayClips = 0
            var committed: [String: LiveTranslationUpdate] = [:]
            var partials = 0
            session.onReady = { ready = true }
            session.onEvent = {
                switch $0 {
                case .update(let u):
                    if u.committed { committed[u.segmentID] = u } else { partials += 1 }
                case .audio(let d): audioBytes += d.count
                case .replayClip: replayClips += 1
                default: break
                }
            }
            session.onEnd = { endError = $0; ended = true }
            try session.start(configuration: makeGeminiConfig(route: "/continuous-stream", audio: audioMode),
                              key: "mock-gemini", sessionID: "stream-\(audioMode)")
            try await wait { ready || ended }
            try check(ready && session.append(Data(repeating: 0, count: 640)), "continuous stream ready (audio=\(audioMode))")
            try await wait { committed["turn-1"] != nil }
            session.finish()
            try await wait { ended }
            try check(endError == nil && partials >= 2 && committed.count == 2,
                      "continuous stream finalized both turns without ghost rows (audio=\(audioMode))")
            try check(committed["turn-1"]?.source == "Good morning." && committed["turn-1"]?.translation == "大家早上好。",
                      "continuous stream turn-1 bilingual text intact (audio=\(audioMode))")
            try check(committed["turn-2"]?.source == "How are you today?" && committed["turn-2"]?.translation == "你今天怎么样？",
                      "continuous stream turn-2 drained cleanly on finish() (audio=\(audioMode))")
            if audioMode {
                try check(audioBytes == 9600 && replayClips == 2, "continuous stream audio playback delivered 2x 4800B 24kHz PCM")
            } else {
                try check(audioBytes == 0 && replayClips == 0, "continuous stream subtitle-only mode has zero audio playback overhead")
            }
        }

        // 4. Bearer auth, interrupted turn preservation, goAway, malformed audio warning, and failure classification.
        do {
            let session = GeminiLiveSession(allowLocalhost: true)
            var ready = false, ended = false, endError: String? = nil
            session.onReady = { ready = true; session.finish() }
            session.onEnd = { endError = $0; ended = true }
            try session.start(configuration: makeGeminiConfig(route: "/bearer"), key: "ya29.mock-token", sessionID: "t5")
            try await wait { ended }
            try check(ready && endError == nil, "Gemini Bearer auth succeeded")
        }

        do {
            let session = GeminiLiveSession(allowLocalhost: true)
            var ready = false, ended = false, endError: String? = nil
            var turns: [String: LiveTranslationUpdate] = [:]
            session.onReady = { ready = true }
            session.onEvent = {
                if case .update(let u) = $0 { turns[u.segmentID] = u }
            }
            session.onEnd = { endError = $0; ended = true }
            try session.start(configuration: makeGeminiConfig(route: "/interrupted"), key: "mock-gemini", sessionID: "t6")
            try await wait { ready }
            try check(session.append(Data(repeating: 0, count: 640)), "append for interrupted test")
            try await wait { turns["turn-1"]?.incomplete == true }
            session.finish()
            try await wait { ended }
            let partial = try checkNotNil(turns["turn-1"], "interrupted turn missing")
            try check(endError == nil && partial.source == "First part" && partial.translation == "第一段",
                      "interrupted turn preserves subtitles")
            try check(!partial.sourceDone && !partial.translationDone && !partial.committed, "interruption cannot commit pending text")
            try check(turns["turn-2"]?.source == "Second part." && turns["turn-2"]?.translation == "第二段。" && turns["turn-2"]?.committed == true,
                      "turn after interruption advances cleanly")
        }

        do {
            let session = GeminiLiveSession(allowLocalhost: true)
            var ready = false, ended = false, endError: String? = nil
            var warning: String?
            var lastUpdate: LiveTranslationUpdate?
            session.onReady = { ready = true }
            session.onEvent = {
                switch $0 {
                case .playbackWarning(let m): warning = m
                case .update(let u): lastUpdate = u
                default: break
                }
            }
            session.onEnd = { endError = $0; ended = true }
            try session.start(configuration: makeGeminiConfig(route: "/bad-audio", audio: true), key: "mock-gemini", sessionID: "t7")
            try await wait { ready }
            _ = session.append(Data(repeating: 0, count: 640))
            session.finish()
            try await wait { ended }
            try check(endError == nil && warning != nil && lastUpdate?.translation == "你好，世界🌏。",
                      "malformed audio emits playback warning without dropping subtitles")
        }

        // Unsupported output audio sample rate (e.g. rate=16000) warns and drops audio while keeping subtitles.
        do {
            let session = GeminiLiveSession(allowLocalhost: true)
            var ready = false, ended = false, endError: String? = nil
            var warning: String?
            var audioBytes = 0
            var lastUpdate: LiveTranslationUpdate?
            session.onReady = { ready = true }
            session.onEvent = {
                switch $0 {
                case .playbackWarning(let m): warning = m
                case .audio(let d): audioBytes += d.count
                case .update(let u): lastUpdate = u
                default: break
                }
            }
            session.onEnd = { endError = $0; ended = true }
            try session.start(configuration: makeGeminiConfig(route: "/wrong-audio-rate", audio: true), key: "mock-gemini", sessionID: "t7-rate")
            try await wait { ready }
            _ = session.append(Data(repeating: 0, count: 640))
            session.finish()
            try await wait { ended }
            try check(endError == nil && warning == "译音数据格式无效，已停止播放" && audioBytes == 0 && lastUpdate?.translation == "你好，世界🌏。",
                      "non-24kHz audio emits playback warning, drops audio, and preserves subtitles")
        }

        // Post-turn finish timeout: <= 32,000 bytes (<= 1 s trailing silence) finishes cleanly;
        // > 32,000 bytes (a new utterance stopped right away) surfaces FinishTimeout.
        do {
            let shortSilence = GeminiLiveSession(finishTimeout: 0.15, allowLocalhost: true)
            var ready = false, turnDone = false, ended = false, endError: String? = nil
            shortSilence.onReady = { ready = true }
            shortSilence.onEvent = { if case .update(let u) = $0, u.committed { turnDone = true } }
            shortSilence.onEnd = { endError = $0; ended = true }
            try shortSilence.start(configuration: makeGeminiConfig(route: "/post-turn-hang"), key: "mock-gemini", sessionID: "t7-silence")
            try await wait { ready }
            _ = shortSilence.append(Data(repeating: 0, count: 640))
            try await wait { turnDone }
            _ = shortSilence.append(Data(repeating: 0, count: 32_000))
            shortSilence.finish()
            try await wait { ended }
            try check(endError == nil, "short trailing silence (<= 1 s) after completed turn finishes cleanly")

            let newUtterance = GeminiLiveSession(finishTimeout: 0.15, allowLocalhost: true)
            ready = false; turnDone = false; ended = false; endError = nil
            var preservedText = ""
            newUtterance.onReady = { ready = true }
            newUtterance.onEvent = {
                if case .update(let u) = $0, u.committed { turnDone = true; preservedText = u.translation }
            }
            newUtterance.onEnd = { endError = $0; ended = true }
            try newUtterance.start(configuration: makeGeminiConfig(route: "/post-turn-hang"), key: "mock-gemini", sessionID: "t7-utterance")
            try await wait { ready }
            _ = newUtterance.append(Data(repeating: 0, count: 640))
            try await wait { turnDone }
            _ = newUtterance.append(Data(repeating: 0, count: 32_640))
            newUtterance.finish()
            try await wait { ended }
            try check(endError == "LiveTranslate 尾句处理超时，已保留收到的文字，末句可能不完整" && preservedText == "你好，世界🌏。",
                      "new utterance (> 1 s) stopped immediately surfaces finish timeout while preserving prior text")
        }

        do {
            let session = GeminiLiveSession(allowLocalhost: true)
            var ready = false, ended = false, endError: String? = nil
            var lastUpdate: LiveTranslationUpdate?
            session.onReady = { ready = true }
            session.onEvent = { if case .update(let u) = $0 { lastUpdate = u } }
            session.onEnd = { endError = $0; ended = true }
            try session.start(configuration: makeGeminiConfig(route: "/go-away"), key: "mock-gemini", sessionID: "t8")
            try await wait { ready }
            _ = session.append(Data(repeating: 0, count: 640))
            try await wait { ended }
            try check(endError != nil && lastUpdate?.translation == "你好，世界🌏。", "goAway ends cleanly while preserving text")
        }

        for (route, expectedKind) in [
            ("/unauthorized", LiveCloudEndKind.other),
            ("/forbidden", .other),
            ("/http-429", .rateLimited),
            ("/redirect", .other),
            ("/rate-limited", .rateLimited),
            ("/json-error-auth", .other),
            ("/json-error-rate", .rateLimited),
            ("/close-1007", .other),
            ("/timeout", .other)
        ] {
            let session = GeminiLiveSession(finishTimeout: 0.15, allowLocalhost: true)
            var ready = false, ended = false, endError: String? = nil
            session.onReady = { ready = true }
            session.onEnd = { endError = $0; ended = true }
            try session.start(configuration: makeGeminiConfig(route: route), key: "mock-gemini", sessionID: "err-\(route)")
            try await wait { ready || ended }
            if ready {
                _ = session.append(Data(repeating: 0, count: 640))
                session.finish()
            }
            try await wait { ended }
            try check(endError != nil, "Gemini failure surfaced: \(route)")
            try check(!endError!.contains("mock-gemini"), "Gemini error never leaks key: \(route)")
            try check(session.endKind == expectedKind, "Gemini endKind classified for \(route)")
        }

        // Bounded queue & silent cancel.
        do {
            let session = GeminiLiveSession(allowLocalhost: true)
            var ready = false, ended = false, callbacks = 0
            session.onReady = { ready = true; callbacks += 1 }
            session.onEvent = { _ in callbacks += 1 }
            session.onEnd = { _ in ended = true; callbacks += 1 }
            try session.start(configuration: makeGeminiConfig(route: "/ok"), key: "mock-gemini", sessionID: "cancel")
            try await wait { ready }
            try check(!session.append(Data(repeating: 0, count: 320_001)), "Gemini bounded 320 KB queue")
            session.cancel()
            try await Task.sleep(nanoseconds: 100_000_000)
            let snap = callbacks
            try await Task.sleep(nanoseconds: 150_000_000)
            try check(callbacks == snap && !ended, "Gemini cancel suppresses subsequent callbacks")
        }

        // 5. AppModel end-to-end test with Gemini Live profile (save, test connection, file recording).
        let geminiSuite = "recorder.gemini.app.\(UUID().uuidString)"
        let geminiDefaults = UserDefaults(suiteName: geminiSuite)!
        defer { geminiDefaults.removePersistentDomain(forName: geminiSuite) }
        let appConfig = makeGeminiConfig(route: "/ok")
        try appConfig.save(defaults: geminiDefaults, allowLocalhost: true)
        try APIKeyStore.save("mock-gemini", endpoint: appConfig.keyAccount)
        let app = AppModel(defaults: geminiDefaults, integrateSystem: false, liveAllowLocalhost: true,
                           liveKeyReader: { try APIKeyStore.read(endpoint: $0) })
        defer { app.shutdown() }
        app.testLiveConnection()
        try await wait { !app.liveTesting }
        try check(app.liveMessage.contains("连接成功") && app.finalText.isEmpty, "AppModel Gemini connection test passed")
        app.audioSource = "file"
        app.audioFileURL = audioURL
        app.start()
        try await wait { app.finalText.count == 1 && app.state == "ready" }
        try check(app.finalText[0].text == "Hello world." && app.finalText[0].translation == "你好，世界🌏。",
                  "AppModel Gemini file recording produced finalized bilingual row")
        try check(app.finalText[0].sourceDone && !app.finalText[0].incomplete, "AppModel Gemini row finalized")

        print("PASS: Gemini Live protocol, normalization, auth, AUDIO/TEXT modalities, interruption, goAway, errors and AppModel end-to-end")
    }

    @MainActor static func runSeedLiveInterpretTests(qwenBase: String, audioURL: URL) async throws {
        // 1. Protobuf wire codec unit tests (varint, nested messages, unknown fields, subtitle merger).
        var writer = VolcAstProtoWriter()
        var metaWriter = VolcAstProtoWriter()
        metaWriter.writeString(field: 1, value: "sid-1")
        metaWriter.writeInt32(field: 2, value: 42)
        metaWriter.writeInt32(field: 3, value: VolcAstTranslateResponse.statusSuccess)
        metaWriter.writeString(field: 4, value: "ok")
        // Unknown billing submessage (field 5, wire 2) should be skipped cleanly.
        metaWriter.writeBytes(field: 5, value: Data([0x0A, 0x03, 0x61, 0x62, 0x63]))
        writer.writeMessage(field: 1, encoded: metaWriter.data)
        writer.writeInt32(field: 2, value: VolcAstEventType.translationSubtitleEnd.rawValue)
        writer.writeBytes(field: 3, value: Data([0x00, 0x40]))
        writer.writeString(field: 4, value: "你好，世界🌏。")
        writer.writeInt32(field: 5, value: 1200)
        writer.writeInt32(field: 6, value: 2400)
        writer.writeBool(field: 7, value: true)
        writer.writeInt32(field: 8, value: 300)
        // Unknown fixed32 (field 99, wire 5) should be skipped cleanly.
        writer.writeTag(field: 99, wireType: 5)
        var rawWithUnknown = writer.data
        rawWithUnknown.append(contentsOf: [0x01, 0x02, 0x03, 0x04]) // 4 bytes for fixed32 field 99
        let decoded = try VolcAstTranslateResponse.decode(rawWithUnknown)
        try check(decoded.responseMeta?.sessionID == "sid-1" && decoded.responseMeta?.sequence == 42, "decode ResponseMeta")
        try check(!decoded.hasErrorStatus && decoded.event == .translationSubtitleEnd, "decode event and success status")
        try check(decoded.data == Data([0x00, 0x40]) && decoded.text == "你好，世界🌏。", "decode payload and UTF-8 text")
        try check(decoded.startTime == 1200 && decoded.endTime == 2400 && decoded.spkChg && decoded.mutedDurationMS == 300, "decode timestamps and flags")
        try check(VolcAstSubtitleMerger.append(existing: "yes ", incoming: "yes") == "yes yes", "repeated words with space preserved")
        try check(VolcAstSubtitleMerger.append(existing: "yes", incoming: "yes") == "yesyes", "identical tokens never swallowed")
        try check(VolcAstSubtitleMerger.append(existing: "to ", incoming: "today") == "to today", "short prefix word preserved")
        try check(VolcAstSubtitleMerger.append(existing: "to", incoming: "day") == "today", "subword delta concatenated cleanly")
        try check(VolcAstSubtitleMerger.append(existing: "a ", incoming: "and") == "a and", "short article prefix preserved")
        try check(VolcAstSubtitleMerger.append(existing: "你好", incoming: "，世界") == "你好，世界", "Chinese incremental delta preserved")

        // 1b. Float32 LE -> Int16 LE decoder unit tests (issue #69).
        func packFloat32LE(_ values: [Float]) -> Data {
            var data = Data(capacity: values.count * 4)
            for v in values {
                var bits = v.bitPattern.littleEndian
                withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
            }
            return data
        }
        func packInt16LE(_ values: [Int16]) -> Data {
            var data = Data(capacity: values.count * 2)
            for v in values {
                var le = v.littleEndian
                withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
            }
            return data
        }
        do {
            // Exact waveform precision, clamping, ±Inf and NaN handling.
            let samples: [Float] = [-1.0, -0.5, 0.0, -0.0, 0.5, 1.0, 0.25, 1.5, -1.5, .infinity, -.infinity, .nan]
            let expectedInt16: [Int16] = [-32768, -16384, 0, 0, 16384, 32767, 8192, 32767, -32768, 32767, -32768, 0]
            for (sample, expected) in zip(samples, expectedInt16) {
                try check(VolcAstFloat32PCMDecoder.floatToInt16(sample) == expected, "floatToInt16(\(sample)) == \(expected)")
            }
            let rawF32 = packFloat32LE(samples)
            let expectedPCM16 = packInt16LE(expectedInt16)
            var unsplit = VolcAstFloat32PCMDecoder()
            try check(unsplit.consume(rawF32) == .pcm(expectedPCM16), "unsplit Float32 LE -> Int16 LE exact bytes")
            try check(!unsplit.hasIncompleteBytes && !unsplit.finish(), "aligned stream finishes cleanly")

            // Exact round-trip symmetry with LiveTranslateAudioDecoder.buffer (Int16 / 32768.0).
            let playbackBuf = try LiveTranslateAudioDecoder.buffer(packInt16LE([-32768, -16384, 0, 16384, 32767, 8192]))
            let ch = playbackBuf.floatChannelData![0]
            try check(ch[0] == -1.0 && ch[1] == -0.5 && ch[2] == 0.0 && ch[3] == 0.5 && ch[5] == 0.25
                      && abs(ch[4] - Float(32767) / 32768.0) < 1e-6, "playback buffer reproduces expected waveform")

            // Arbitrary 1-, 2-, and 3-byte non-4-byte chunk splits produce identical output.
            var splitDecoder = VolcAstFloat32PCMDecoder()
            var reassembled = Data()
            let splitPoints = [0, 1, 3, 6, 7, 13, 18, 25, 31, rawF32.count]
            for (a, b) in zip(splitPoints, splitPoints.dropFirst()) {
                guard case .pcm(let chunk) = splitDecoder.consume(Data(rawF32[a..<b])) else {
                    throw LiveTestError(message: "split chunk unexpectedly failed format check")
                }
                reassembled.append(chunk)
            }
            try check(reassembled == expectedPCM16, "1/2/3-byte split Float32 stream matches unsplit Int16 output byte-for-byte")
            try check(!splitDecoder.hasIncompleteBytes && !splitDecoder.finish(), "split aligned stream leaves no tail")

            // 1, 2, or 3 incomplete trailing bytes trigger incomplete-turn detection.
            for extra in 1...3 {
                var truncDecoder = VolcAstFloat32PCMDecoder()
                var truncated = packFloat32LE([0.5, -0.5])
                truncated.append(contentsOf: [UInt8](repeating: 0xAA, count: extra))
                try check(truncDecoder.consume(truncated) == .pcm(packInt16LE([16384, -16384])), "complete prefix decoded before tail (\(extra))")
                try check(truncDecoder.hasIncompleteBytes && truncDecoder.finish(), "incomplete \(extra)-byte tail detected at finish")
                try check(!truncDecoder.hasIncompleteBytes && !truncDecoder.finish(), "tail cleared after finish")
            }

            // OggS detection: full header, split header, and no false positive mid-stream.
            var oggFull = VolcAstFloat32PCMDecoder()
            try check(oggFull.consume(Data("OggS\u{00}\u{02}".utf8)) == .invalidFormat && !oggFull.hasIncompleteBytes && !oggFull.finish(), "full OggS rejected")
            var oggSplit = VolcAstFloat32PCMDecoder()
            try check(oggSplit.consume(Data("Og".utf8)) == .pcm(Data()), "partial OggS header waits for 4 bytes")
            try check(oggSplit.consume(Data("gS\u{00}\u{02}".utf8)) == .invalidFormat && !oggSplit.hasIncompleteBytes && !oggSplit.finish(), "split OggS rejected cleanly")
            var midStream = VolcAstFloat32PCMDecoder()
            try check(midStream.consume(packFloat32LE([0.0])) == .pcm(packInt16LE([0])), "valid PCM header accepted")
            try check(midStream.consume(Data("OggS".utf8)) == .pcm(packInt16LE([32767])), "mid-stream OggS bytes do not false-positive")

            // StartSession target_audio omits bits (default 0 -> 24 kHz Float32 LE per AST 2.0 spec) and keeps denoise=false.
            var s2sCfg = LiveTranslateConfiguration(enabled: true, language: "zh", audioOutput: true)
            s2sCfg.catalog.use(.seedLiveInterpret())
            let startReq = SeedLiveInterpretClient.buildStartSessionRequest(sessionID: "sid-1", connectionID: "cid-1", configuration: s2sCfg)
            try check(startReq.targetAudio == VolcAstAudio(format: "pcm", rate: 24_000, bits: 0, channel: 1), "target_audio omits bits at 24 kHz pcm")
            try check(startReq.denoise == false, "denoise remains false")
        }

        // 2. Profile protocol switching, validation, URL formatting and backward-compatible JSON.
        var switched = LiveServiceProfile().switchingProtocol(to: LiveServiceProfile.volcAstProtocolID)
        try check(switched.isVolcAst && switched.version == "2.0", "switched to volc-ast 2.0")
        try check(switched.endpoint == LiveServiceProfile.volcAstDefaultEndpoint, "default volc-ast endpoint")
        try check(switched.modelID == LiveServiceProfile.volcAstDefaultResourceID, "default volc-ast resource ID")
        try check(switched.resolvedSourceLanguage(targetLanguage: "zh") == "en", "auto source for zh -> en")
        try check(switched.resolvedSourceLanguage(targetLanguage: "en") == "zh", "auto source for en -> zh")
        switched.sourceLanguage = "zhen"
        try check(switched.resolvedSourceLanguage(targetLanguage: "zh") == "zhen", "explicit zhen preserved")
        var volcCfg = LiveTranslateConfiguration(enabled: true, language: "zh")
        volcCfg.catalog.use(switched)
        let volcURL = try volcCfg.url()
        try check(volcURL.absoluteString == LiveServiceProfile.volcAstDefaultEndpoint && volcURL.query == nil, "volc-ast URL omits model query")
        let encodedProfile = try JSONEncoder().encode(switched)
        let decodedProfile = try JSONDecoder().decode(LiveServiceProfile.self, from: encodedProfile)
        try check(decodedProfile == switched, "volc-ast profile JSON round-trip")
        // Minimal profile JSON omitting optional Qwen VAD/audio fields still decodes cleanly.
        let minimalProfile = Data(#"{"id":"v-min","name":"Seed","endpoint":"wss://openspeech.bytedance.com/api/v4/ast/v2/translate","modelID":"volc.service_type.10053","protocolID":"volc-ast","version":"2.0"}"#.utf8)
        let decodedMinimal = try JSONDecoder().decode(LiveServiceProfile.self, from: minimalProfile)
        try check(decodedMinimal.isVolcAst && decodedMinimal.inputFormat == "pcm" && decodedMinimal.turnDetection == "server_vad", "minimal profile JSON decodes with defaults")
        // Old profile JSON with the removed volc-ast appKey loads without error; the value is dropped.
        let legacyAppKeyProfile = Data(#"{"id":"volc-ast-default","name":"Seed-LiveInterpret 2.0","endpoint":"wss://openspeech.bytedance.com/api/v4/ast/v2/translate","modelID":"volc.service_type.10053","protocolID":"volc-ast","version":"2.0","appKey":"legacy-123"}"#.utf8)
        let decodedLegacyAppKey = try JSONDecoder().decode(LiveServiceProfile.self, from: legacyAppKeyProfile)
        try decodedLegacyAppKey.validate()
        try check(decodedLegacyAppKey == .seedLiveInterpret() && !decodedLegacyAppKey.isCustomizedFromDefault(),
                  "legacy appKey profile decodes as the default Seed profile")
        let reencodedLegacy = String(decoding: try JSONEncoder().encode(decodedLegacyAppKey), as: UTF8.self)
        try check(!reencodedLegacy.contains("appKey") && !reencodedLegacy.contains("legacy-123"),
                  "legacy appKey is not written again")
        var badSource = switched; badSource.sourceLanguage = "xx"
        try check((try? badSource.validate()) == nil, "unsupported source language rejected")

        guard let volcBase = ProcessInfo.processInfo.environment["RECORDER_VOLC_AST_MOCK"] else {
            throw LiveTestError(message: "Use scripts/test_livetranslate.sh (RECORDER_VOLC_AST_MOCK missing)")
        }

        func waitFor(_ condition: () -> Bool) async throws {
            for _ in 0..<600 {
                if condition() { return }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            throw LiveTestError(message: "Timed out waiting for volc-ast fixture")
        }

        // 3. Silent connection test. The mock accepts only X-Api-Key and rejects the legacy
        // X-Api-App-Key / X-Api-Access-Key headers, including for a profile decoded from JSON with a legacy appKey.
        var legacyEndpointProfile = decodedLegacyAppKey; legacyEndpointProfile.endpoint = volcBase + "/ok"
        for (path, profile) in [
            ("/ok", LiveServiceProfile.seedLiveInterpret(id: "v-test", endpoint: volcBase + "/ok")),
            ("/ok (legacy appKey JSON)", legacyEndpointProfile),
        ] {
            let secret = "mock-volc-key"
            var cfg = LiveTranslateConfiguration(enabled: true, language: "zh")
            cfg.catalog.use(profile)
            let session = SeedLiveInterpretSession(client: SeedLiveInterpretClient(allowLocalhost: true))
            var ready = false, ended = false
            var endError: String?
            var events: [LiveTranslationSessionEvent] = []
            session.onReady = { ready = true; session.finish() }
            session.onEvent = { events.append($0) }
            session.onEnd = { endError = $0; ended = true }
            try session.start(configuration: cfg, key: secret, sessionID: "s-silent")
            try await waitFor { ended }
            try check(ready && endError == nil && events.isEmpty, "silent connection test succeeded without audio: \(path)")
        }

        // 4. S2T and S2S (streaming + afterFinal playback + replay clip + explicit source_language).
        let expectedMockUnit = packInt16LE([-32768, -16384, 0, 16384, 32767, 8192])
        var expectedMockPCM16 = Data(capacity: 4800)
        for _ in 0..<400 { expectedMockPCM16.append(expectedMockUnit) }
        for (audioOutput, timing, path, srcLang) in [
            (false, LiveTranslatePlaybackTiming.streaming, "/source-check/zhen", "zhen"),
            (true, LiveTranslatePlaybackTiming.streaming, "/ok", ""),
            (true, LiveTranslatePlaybackTiming.afterFinal, "/ok", "en"),
        ] {
            var cfg = LiveTranslateConfiguration(enabled: true, language: "zh", audioOutput: audioOutput, playbackTiming: timing)
            cfg.catalog.use(.seedLiveInterpret(id: "v-run", endpoint: volcBase + path, sourceLanguage: srcLang))
            let session = SeedLiveInterpretSession(client: SeedLiveInterpretClient(allowLocalhost: true))
            var ready = false, ended = false
            var endError: String?
            var updates: [LiveTranslationUpdate] = []
            var audioPCM = Data()
            var replayPCM = Data()
            session.onReady = { ready = true }
            session.onEvent = { ev in
                switch ev {
                case .update(let u): updates.append(u)
                case .audio(let pcm): audioPCM.append(pcm)
                case .replayClip(_, let pcm): replayPCM.append(pcm)
                default: break
                }
            }
            session.onEnd = { endError = $0; ended = true }
            try session.start(configuration: cfg, key: "mock-volc-key", sessionID: "s-run")
            try await waitFor { ready || ended }
            try check(ready, "volc-ast session started: \(path)")
            try check(session.append(Data(repeating: 1, count: 640)), "audio chunk accepted")
            try await waitFor { updates.contains { $0.source == "Hello world" && $0.translation == "你好，世界" } }
            if audioOutput && timing == .afterFinal {
                try check(audioPCM.isEmpty, "afterFinal waits until subtitles finalize before releasing audio")
            }
            session.finish()
            try await waitFor { ended }
            try check(endError == nil, "clean session end: \(endError ?? "")")
            let last = updates.last!
            try check(last.source == "Hello world." && last.sourceDone, "final source text")
            try check(last.translation == "你好，世界🌏。" && last.translationDone, "final translation text")
            try check(last.startSample == 1200 * 16, "start_time mapped to samples")
            try check(audioPCM == (audioOutput ? expectedMockPCM16 : Data()), "24kHz Float32 audio reassembled across 1/2/3-byte splits and converted byte-for-byte to Int16")
            try check(replayPCM == (audioOutput ? expectedMockPCM16 : Data()), "replay clip matches converted Int16 PCM byte-for-byte")
        }

        // 5b. Repeated words, short prefixes, and authoritative End replacement over wire.
        do {
            var cfg = LiveTranslateConfiguration(enabled: true, language: "zh")
            cfg.catalog.use(.seedLiveInterpret(id: "v-rep", endpoint: volcBase + "/repeat-words"))
            let session = SeedLiveInterpretSession(client: SeedLiveInterpretClient(allowLocalhost: true))
            var ready = false, ended = false
            var updates: [LiveTranslationUpdate] = []
            session.onReady = { ready = true }
            session.onEvent = { if case .update(let u) = $0 { updates.append(u) } }
            session.onEnd = { _ in ended = true }
            try session.start(configuration: cfg, key: "mock-volc-key", sessionID: "s-rep")
            try await waitFor { ready || ended }
            _ = session.append(Data(repeating: 1, count: 640))
            try await waitFor { updates.contains { $0.source == "yes yes to today" && $0.translation == "你好世" } }
            session.finish()
            try await waitFor { ended }
            let last = updates.last!
            try check(last.source == "yes yes to today" && last.sourceDone, "empty End preserves accumulated repeated/prefix words")
            try check(last.translation == "你好，世界！" && last.translationDone, "non-empty End replaces provisional Chinese text cleanly")
        }

        // 5. Defensive OggS audio warning (both full and split opening header) keeps subtitles running.
        for route in ["/ogg-audio", "/ogg-audio-split"] {
            var cfg = LiveTranslateConfiguration(enabled: true, language: "zh", audioOutput: true, playbackTiming: .streaming)
            cfg.catalog.use(.seedLiveInterpret(id: "v-ogg", endpoint: volcBase + route))
            let session = SeedLiveInterpretSession(client: SeedLiveInterpretClient(allowLocalhost: true))
            var ready = false, ended = false
            var endError: String?
            var warning: String?
            var audioBytes = 0
            var replayBytes = 0
            var finalText = ""
            session.onReady = { ready = true }
            session.onEvent = { ev in
                switch ev {
                case .playbackWarning(let msg): warning = msg
                case .audio(let pcm): audioBytes += pcm.count
                case .replayClip(_, let pcm): replayBytes += pcm.count
                case .update(let u) where u.translationDone: finalText = u.translation
                default: break
                }
            }
            session.onEnd = { endError = $0; ended = true }
            try session.start(configuration: cfg, key: "mock-volc-key", sessionID: "s-ogg")
            try await waitFor { ready || ended }
            _ = session.append(Data(repeating: 1, count: 640))
            try await waitFor { warning != nil }
            session.finish()
            try await waitFor { ended }
            try check(endError == nil && warning?.contains("译音格式") == true && audioBytes == 0 && replayBytes == 0 && finalText == "你好，世界🌏。",
                      "OggS triggers playback warning while subtitles finish: \(route)")
        }

        // 5c. Incomplete 1/2/3-byte Float32 tails trigger incomplete warning without caching corrupt replay clips, while subtitles continue.
        for (route, timing) in [
            ("/incomplete-audio-1", LiveTranslatePlaybackTiming.streaming),
            ("/incomplete-audio-2", LiveTranslatePlaybackTiming.afterFinal),
            ("/incomplete-audio-3", LiveTranslatePlaybackTiming.streaming),
            ("/incomplete-audio-next-turn", LiveTranslatePlaybackTiming.streaming),
        ] {
            var cfg = LiveTranslateConfiguration(enabled: true, language: "zh", audioOutput: true, playbackTiming: timing)
            cfg.catalog.use(.seedLiveInterpret(id: "v-inc", endpoint: volcBase + route))
            let session = SeedLiveInterpretSession(client: SeedLiveInterpretClient(allowLocalhost: true))
            var ready = false, ended = false
            var endError: String?
            var warning: String?
            var audioBytes = 0
            var replayBytes = 0
            var finalText = ""
            session.onReady = { ready = true }
            session.onEvent = { ev in
                switch ev {
                case .playbackWarning(let msg): warning = msg
                case .audio(let pcm): audioBytes += pcm.count
                case .replayClip(_, let pcm): replayBytes += pcm.count
                case .update(let u) where u.translationDone: finalText = u.translation
                default: break
                }
            }
            session.onEnd = { endError = $0; ended = true }
            try session.start(configuration: cfg, key: "mock-volc-key", sessionID: "s-inc")
            try await waitFor { ready || ended }
            _ = session.append(Data(repeating: 1, count: 640))
            try await waitFor { warning != nil }
            session.finish()
            try await waitFor { ended }
            try check(endError == nil && warning == "译音数据不完整，已停止播放", "incomplete tail warns cleanly: \(route)")
            try check(replayBytes == 0 && finalText == "你好，世界🌏。", "no corrupt replay clip cached and subtitles finish: \(route)")
            if timing == .afterFinal {
                try check(audioBytes == 0, "afterFinal skips playing incomplete turn: \(route)")
            } else {
                try check(audioBytes == 12, "streaming emits only complete Int16 prefix before tail error: \(route)")
            }
        }

        // 5d. Clean session end with unclosed TTS turn carrying leftover bytes reports incomplete tail error while keeping subtitles.
        do {
            var cfg = LiveTranslateConfiguration(enabled: true, language: "zh", audioOutput: true, playbackTiming: .afterFinal)
            cfg.catalog.use(.seedLiveInterpret(id: "v-inc-end", endpoint: volcBase + "/incomplete-audio-no-end"))
            let session = SeedLiveInterpretSession(client: SeedLiveInterpretClient(allowLocalhost: true))
            var ready = false, ended = false, gotProvisional = false
            var endError: String?
            var audioBytes = 0
            var replayBytes = 0
            var finalText = ""
            session.onReady = { ready = true }
            session.onEvent = { ev in
                switch ev {
                case .audio(let pcm): audioBytes += pcm.count
                case .replayClip(_, let pcm): replayBytes += pcm.count
                case .update(let u):
                    if u.translation == "你好，世界" { gotProvisional = true }
                    if u.translationDone { finalText = u.translation }
                default: break
                }
            }
            session.onEnd = { endError = $0; ended = true }
            try session.start(configuration: cfg, key: "mock-volc-key", sessionID: "s-inc-end")
            try await waitFor { ready || ended }
            _ = session.append(Data(repeating: 1, count: 640))
            try await waitFor { gotProvisional || ended }
            session.finish()
            try await waitFor { ended }
            try check(endError == "末段译音数据不完整，已有字幕已保留", "clean end surfaces incomplete trailing audio error")
            try check(audioBytes == 0 && replayBytes == 0 && finalText == "你好，世界🌏。", "incomplete unclosed turn not played or replayed")
        }

        // 5e. stopAutomaticPlayback clears stale audio/tail buffers so clean session end succeeds without spurious audio errors.
        do {
            var cfg = LiveTranslateConfiguration(enabled: true, language: "zh", audioOutput: true, playbackTiming: .afterFinal)
            cfg.catalog.use(.seedLiveInterpret(id: "v-stop-play", endpoint: volcBase + "/incomplete-audio-no-end"))
            let session = SeedLiveInterpretSession(client: SeedLiveInterpretClient(allowLocalhost: true))
            var ready = false, ended = false, gotAudioPending = false
            var endError: String?
            var audioBytes = 0
            var replayBytes = 0
            var finalText = ""
            session.onReady = { ready = true }
            session.onEvent = { ev in
                switch ev {
                case .audioPending: gotAudioPending = true
                case .audio(let pcm): audioBytes += pcm.count
                case .replayClip(_, let pcm): replayBytes += pcm.count
                case .update(let u) where u.translationDone: finalText = u.translation
                default: break
                }
            }
            session.onEnd = { endError = $0; ended = true }
            try session.start(configuration: cfg, key: "mock-volc-key", sessionID: "s-stop-play")
            try await waitFor { ready || ended }
            _ = session.append(Data(repeating: 1, count: 640))
            try await waitFor { gotAudioPending || ended }
            session.stopAutomaticPlayback()
            session.finish()
            try await waitFor { ended }
            try check(endError == nil && audioBytes == 0 && replayBytes == 0 && finalText == "你好，世界🌏。",
                      "stopAutomaticPlayback clears pending audio and decoder tails cleanly")
        }

        // 6. Failure paths & credential non-leakage.
        for route in ["/unauthorized", "/redirect", "/http-429", "/session-failed-auth", "/session-failed-quota", "/rate-limited", "/wrong-order", "/invalid-proto", "/disconnect", "/finished-early", "/timeout"] {
            var cfg = LiveTranslateConfiguration(enabled: true, language: "zh")
            cfg.catalog.use(.seedLiveInterpret(id: "v-err", endpoint: volcBase + route))
            let client = SeedLiveInterpretClient(finishTimeout: 0.15, allowLocalhost: true)
            let session = SeedLiveInterpretSession(client: client)
            var ready = false, ended = false
            var endError: String?
            session.onReady = { ready = true }
            session.onEnd = { endError = $0; ended = true }
            try session.start(configuration: cfg, key: "mock-volc-key", sessionID: "s-err")
            try await waitFor { ready || ended }
            if ready {
                if route == "/disconnect" || route == "/finished-early" { _ = session.append(Data([0, 0])) }
                else { session.finish() }
            }
            try await waitFor { ended }
            try check(endError != nil, "volc-ast failure surfaced: \(route)")
            try check(!endError!.contains("mock-volc-key"), "volc-ast error never leaks key: \(route)")
            if route == "/rate-limited" || route == "/http-429" {
                try check(session.endKind == .rateLimited, "rate limit classified: \(route)")
            }
        }

        // 7. AppModel end-to-end with Seed-LiveInterpret 2.0 + switching Qwen <-> Seed-LiveInterpret 2.0 + session persistence.
        let volcSuite = "recorder.volc.tests.\(UUID().uuidString)"
        let volcDefaults = UserDefaults(suiteName: volcSuite)!
        defer { volcDefaults.removePersistentDomain(forName: volcSuite) }
        let qwenProfile = LiveServiceProfile(id: LiveServiceProfile.qwenDefaultID, name: LiveServiceProfile.qwenDisplayName, endpoint: qwenBase + "/ok")
        let volcProfile = LiveServiceProfile.seedLiveInterpret(endpoint: volcBase + "/ok", sourceLanguage: "en")
        try APIKeyStore.save("mock-only", endpoint: "livetranslate:" + qwenProfile.endpoint)
        try APIKeyStore.save("mock-volc-key", endpoint: "livetranslate:" + volcProfile.endpoint)
        var initial = LiveTranslateConfiguration(enabled: true, language: "zh")
        initial.catalog.use(qwenProfile)
        initial.catalog.use(volcProfile)
        try initial.save(defaults: volcDefaults, allowLocalhost: true)
        let sessionDir = FileManager.default.temporaryDirectory.appendingPathComponent("volc-sessions-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: sessionDir) }
        let store = SessionStore(directory: sessionDir)
        let app = AppModel(
            defaults: volcDefaults,
            integrateSystem: false,
            liveAllowLocalhost: true,
            liveClientFactory: { LiveTranslateClient(allowLocalhost: true) },
            liveKeyReader: { try APIKeyStore.read(endpoint: $0) },
            sessionStore: store
        )
        defer { app.shutdown() }
        app.audioSource = "file"; app.audioFileURL = audioURL
        // Silent connection test on Seed 2.0
        app.testLiveConnection()
        try await waitFor { !app.liveTesting }
        try check(app.liveMessage.contains("连接成功") && app.finalText.isEmpty, "AppModel testLiveConnection on volc-ast")
        // Record on Seed 2.0
        app.start()
        try await waitFor { app.finalText.count == 1 && app.state == "ready" }
        try check(app.finalText[0].text == "Hello world." && app.finalText[0].translation == "你好，世界🌏。", "AppModel Seed 2.0 recording")
        // Switch back to Qwen and record in the same session
        app.selectLiveProfile(qwenProfile.id)
        app.start()
        try await waitFor { app.finalText.count == 2 && app.state == "ready" }
        try check(store.list().singleOrNil?.rows.count == 2, "both volc-ast and Qwen recordings persisted cleanly")
        // Verify switching protocolID on liveProfile synchronously clears draft liveKeyInput.
        app.liveKeyInput = "draft-secret"
        app.liveProfile = app.liveProfile.switchingProtocol(to: LiveServiceProfile.volcAstProtocolID)
        try check(app.liveKeyInput.isEmpty, "switching protocol clears draft liveKeyInput")
        print("PASS: Seed-LiveInterpret 2.0 Protobuf codec, X-Api-Key-only auth, legacy appKey JSON, S2T/S2S, OggS guard, errors, and AppModel Qwen<->Seed switching")
    }

    /// Connection-test failures and session errors reach the local error log with their diagnostics on all four
    /// cloud services, while keys, URL parameters, transcripts and translations never reach its files or copies.
    @MainActor static func runErrorLogTests(qwenBase: String, audioURL: URL) async throws {
        let env = ProcessInfo.processInfo.environment
        guard let geminiBase = env["RECORDER_GEMINI_MOCK"], let volcBase = env["RECORDER_VOLC_AST_MOCK"],
              let sonioxBase = env["RECORDER_SONIOX_MOCK"] else { throw LiveTestError(message: "Use scripts/test_livetranslate.sh") }
        let logRoot = FileManager.default.temporaryDirectory.appendingPathComponent("error-log-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: logRoot) }
        let log = ErrorLogStore(directory: logRoot.appendingPathComponent("logs"), appVersion: "0.9.1")
        let keys = ["mock-only", "mock-volc-key", "mock-gemini-key-1234", "mock-soniox"]
        func key(for account: String) -> String {
            if account.contains(volcBase) { return keys[1] }
            if account.contains(geminiBase) { return keys[2] }
            if account.contains(sonioxBase) { return keys[3] }
            return keys[0]
        }
        func run(_ profile: LiveServiceProfile, record: Bool = false) async throws -> ErrorLogEntry {
            let suite = "recorder.error-log.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            var config = LiveTranslateConfiguration(enabled: true, language: "en")
            config.catalog.use(profile)
            try config.save(defaults: defaults, allowLocalhost: true)
            let before = log.readEntriesNow().count
            let app = AppModel(defaults: defaults, integrateSystem: false, liveAllowLocalhost: true,
                               liveClientFactory: { LiveTranslateClient(allowLocalhost: true) },
                               liveKeyReader: { key(for: $0) }, errorLog: log)
            defer { app.shutdown() }
            if record {
                app.audioSource = "file"; app.audioFileURL = audioURL
                app.start()
                try await waitFor { app.state == "ready" && !app.error.isEmpty }
            } else {
                app.testLiveConnection()
                try await waitFor { !app.liveTesting }
                try check(!app.liveMessage.contains("成功"), "test fails: \(profile.endpoint)")
            }
            log.flush()
            let entries = log.readEntriesNow()
            try check(entries.count == before + 1, "one entry per failure: \(profile.endpoint)")
            return entries[0]
        }
        func mode(_ path: String) -> Int {
            ((try? FileManager.default.attributesOfItem(atPath: path)[.posixPermissions]) as? NSNumber)?.intValue ?? -1
        }
        func waitFor(_ condition: () -> Bool) async throws {
            for _ in 0..<300 where !condition() { try await Task.sleep(nanoseconds: 20_000_000) }
            try check(condition(), "error log scenario finished")
        }

        let qwen = try await run(LiveServiceProfile(id: LiveServiceProfile.qwenDefaultID, name: LiveServiceProfile.qwenDisplayName,
                                                    endpoint: qwenBase + "/unauthorized"))
        try check(qwen.category == "test_connection" && qwen.service?.protocolID == "qwen-livetranslate" && qwen.service?.version == "3.8"
                  && qwen.httpStatus == 401 && qwen.authMode == "authorization-bearer", "Qwen test failure diagnostics")
        try check(qwen.endpoint == qwenBase + "/unauthorized" && qwen.modelID == LiveServiceProfile.qwenDefaultModelID
                  && qwen.sessionParams?["targetLanguage"] == "en" && qwen.platform == "macOS" && qwen.appVersion == "0.9.1",
                  "Qwen endpoint without the model query, model and params")
        let quota = try await run(LiveServiceProfile(id: LiveServiceProfile.qwenDefaultID, name: LiveServiceProfile.qwenDisplayName,
                                                     endpoint: qwenBase + "/error"))
        try check(quota.serviceCode == "insufficient_quota" && quota.detail == "error: DO NOT DISPLAY [REDACTED]", "service code, echoed key redacted: \(quota.detail ?? "")")
        let dropped = try await run(LiveServiceProfile(id: LiveServiceProfile.qwenDefaultID, name: LiveServiceProfile.qwenDisplayName,
                                                       endpoint: qwenBase + "/drop-once/error-log"), record: true)
        try check(dropped.category == "session_interrupted" && dropped.userMessage?.isEmpty == false, "running session interrupted")
        let seed = try await run(LiveServiceProfile.seedLiveInterpret(endpoint: volcBase + "/session-failed-auth"))
        try check(seed.category == "test_connection" && seed.service?.protocolID == "volc-ast" && seed.authMode == "x-api-key"
                  && seed.serviceCode == "11200" && seed.modelID == "volc.service_type.10053" && seed.sessionParams?["mode"] == "s2t",
                  "Seed service status and x-api-key auth mode")
        try check(seed.detail == "permission denied [REDACTED]", "Seed echoed key redacted: \(seed.detail ?? "")")
        let gemini = try await run(LiveServiceProfile.geminiDefault().with(endpoint: geminiBase + "/unauthorized"))
        try check(gemini.service?.protocolID == "gemini-live" && gemini.httpStatus == 401 && gemini.authMode == "x-goog-api-key", "Gemini diagnostics")
        let soniox = try await run(LiveServiceProfile.sonioxDefault().with(endpoint: sonioxBase + "/unauthorized"))
        try check(soniox.service?.protocolID == "soniox-rt" && soniox.httpStatus == 401 && soniox.authMode == "authorization-bearer", "Soniox diagnostics")

        // A text-only Soniox draft rejection with saved audioOutput=true still logs audioOutput=false and omits playbackTiming.
        do {
            let suite = "recorder.error-log.soniox-draft.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            var config = LiveTranslateConfiguration(enabled: true, language: "en", audioOutput: true, playbackTiming: .afterFinal)
            config.catalog.use(LiveServiceProfile.sonioxDefault().with(endpoint: sonioxBase + "/ok"))
            try config.save(defaults: defaults, allowLocalhost: true)
            let before = log.readEntriesNow().count
            let app = AppModel(defaults: defaults, integrateSystem: false, liveAllowLocalhost: true,
                               liveClientFactory: { LiveTranslateClient(allowLocalhost: true) },
                               liveKeyReader: { key(for: $0) }, errorLog: log)
            defer { app.shutdown() }
            app.liveEndpoint = "https://invalid.example.com/not-wss"
            app.testLiveConnection()
            log.flush()
            let entries = log.readEntriesNow()
            try check(entries.count == before + 1, "Soniox draft rejection recorded one entry")
            let rejected = entries[0]
            try check(rejected.service?.protocolID == "soniox-rt"
                      && rejected.sessionParams?["audioOutput"] == "false"
                      && rejected.sessionParams?["playbackTiming"] == nil,
                      "Soniox draft rejection reports audioOutput=false without playbackTiming: \(rejected.sessionParams ?? [:])")
        }

        let files = try FileManager.default.contentsOfDirectory(at: logRoot.appendingPathComponent("logs"), includingPropertiesForKeys: nil)
        let raw = try files.map { try String(contentsOf: $0, encoding: .utf8) }.joined()
        let copied = ErrorLogEntry.report(log.readEntriesNow())
        for secret in keys + ["Before the break", "Hello world", "你好", "model="] {
            try check(!raw.contains(secret) && !copied.contains(secret), "never logged: \(secret)")
        }
        try check(files.allSatisfy { mode($0.path) == 0o600 } && mode(logRoot.appendingPathComponent("logs").path) == 0o700, "log file modes")
        print("PASS: error log hooks on Qwen, Seed-LiveInterpret, Gemini and Soniox; nothing secret or spoken reaches the log")
    }

    @MainActor static func runSonioxTests(qwenBase: String, audioURL: URL) async throws {
        guard let sonioxBase = ProcessInfo.processInfo.environment["RECORDER_SONIOX_MOCK"] else {
            throw LiveTestError(message: "Use scripts/test_livetranslate.sh (RECORDER_SONIOX_MOCK missing)")
        }
        func waitFor(_ condition: () -> Bool) async throws {
            for _ in 0..<800 {
                if condition() { return }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            throw LiveTestError(message: "Timed out waiting for Soniox mock fixture")
        }
        func token(_ text: String, final: Bool = true, translated: Bool = false, start: Int? = nil, end: Int? = nil) -> [String: Any] {
            var value: [String: Any] = ["text": text, "is_final": final, "translation_status": translated ? "translation" : "original"]
            if let start { value["start_ms"] = start }
            if let end { value["end_ms"] = end }
            return value
        }

        // 1. Profile slot, protocol switch, URL rules and speech capability.
        let soniox = LiveServiceProfile.sonioxDefault()
        try check(soniox.isSoniox && soniox.version == "1.0" && soniox.modelID == "stt-rt-v6"
                  && soniox.endpoint == "wss://stt-rt.soniox.com/transcribe-websocket", "Soniox defaults")
        try soniox.validate()
        try check(!soniox.supportsSpeechOutput && LiveServiceProfile.qwenDefault().supportsSpeechOutput, "Soniox is text only")
        let switched = LiveServiceProfile().switchingProtocol(to: LiveServiceProfile.sonioxProtocolID)
        try check(switched == LiveServiceProfile(id: LiveServiceProfile.qwenDefaultID, name: LiveServiceProfile.sonioxDisplayName,
                                                 endpoint: SonioxProtocol.defaultEndpoint, modelID: SonioxProtocol.defaultModelID,
                                                 protocolID: SonioxProtocol.protocolID, version: SonioxProtocol.version),
                  "switching to Soniox fills its defaults")
        try check(LiveServiceProfile.builtInDefault(forSlotID: LiveServiceProfile.sonioxDefaultID) == soniox
                  && soniox.resetToDefault() == soniox && !soniox.isCustomizedFromDefault(), "Soniox reset/default")
        var config = LiveTranslateConfiguration(enabled: true, language: "ja", audioOutput: true)
        config.catalog.use(soniox)
        try check(try config.url().absoluteString == SonioxProtocol.defaultEndpoint, "Soniox URL has no query")
        for bad in [SonioxProtocol.defaultEndpoint + "?api_key=secret", "https://stt-rt.soniox.com/transcribe-websocket"] {
            var badConfig = config; var profile = soniox; profile.endpoint = bad; badConfig.catalog.use(profile)
            try check((try? badConfig.url()) == nil, "unsafe Soniox URL rejected: \(bad)")
        }
        try check(config.audioOutput && !config.speechOutputActive && !config.withProviderCapabilities().audioOutput,
                  "speech preference kept, but inactive for Soniox")
        var qwenConfig = config; qwenConfig.catalog.select(id: LiveServiceProfile.qwenDefaultID)
        try check(qwenConfig.speechOutputActive && qwenConfig.withProviderCapabilities().audioOutput, "speech returns with Qwen")
        let start = SonioxProtocol.startRequest(configuration: config)
        let translation = start["translation"] as? [String: Any]
        try check(start["api_key"] == nil && start["model"] as? String == "stt-rt-v6" && start["audio_format"] as? String == "pcm_s16le"
                  && start["sample_rate"] as? Int == 16000 && start["num_channels"] as? Int == 1
                  && start["enable_endpoint_detection"] as? Bool == true
                  && translation?["type"] as? String == "one_way" && translation?["target_language"] as? String == "ja",
                  "Soniox start request")

        // 2. Token reducer: non-final tokens are replaced, finals accumulate, <end> closes a row,
        // a late final translation attaches to the closed row, finish closes the open row.
        do {
            var reducer = SonioxTokenReducer()
            var updates = reducer.consume([token("Hel", final: false, start: 0, end: 120)])
            try check(updates.map(\.source) == ["Hel"] && updates[0].committed == false, "non-final source shown")
            updates = reducer.consume([token("Hello", start: 0, end: 300), token(" wor", final: false, start: 320),
                                       token("你", final: false, translated: true)])
            try check(updates.last?.source == "Hello wor" && updates.last?.translation == "你", "non-final tail replaced, not appended")
            updates = reducer.consume([token(" world.", start: 320, end: 600), token("你好，", translated: true),
                                       token("<end>"), token("By", final: false, start: 1000)])
            try check(updates.count == 2 && updates[0].segmentID == "soniox-1" && updates[0].committed
                      && updates[0].source == "Hello world." && updates[0].translation == "你好，"
                      && updates[0].startSample == 0 && updates[0].endSample == 600 * 16, "<end> closes the row")
            try check(updates[1].segmentID == "soniox-2" && updates[1].source == "By" && updates[1].startSample == 1000 * 16,
                      "speech after <end> opens the next row")
            updates = reducer.consume([token("世界🌏。", translated: true)])
            try check(updates.count == 1 && updates[0].segmentID == "soniox-1" && updates[0].translation == "你好，世界🌏。"
                      && updates[0].committed, "late translation joins the closed row")
            try check(reducer.consume([token("Bye.", start: 1000, end: 1300)]).last?.source == "Bye.", "tail source")
            updates = reducer.finishAll()
            try check(updates.count == 1 && updates[0].segmentID == "soniox-2" && updates[0].committed, "finish closes the open row")
            try check(reducer.finishAll().isEmpty && reducer.consume([token("<end>")]).isEmpty, "empty rows are never published")
            _ = reducer.consume([token("final"), token("-draft", final: false), token("draft", final: false, translated: true)])
            let closed = reducer.finishAll()
            try check(closed.count == 1 && closed[0].source == "final" && closed[0].translation.isEmpty,
                      "disconnect only commits the final prefix")
            _ = reducer.consume([token("draft-only", final: false)])
            try check(reducer.finishAll().isEmpty, "a transport close cannot promote a preview")
            let revisions = [reducer.revision]
            try check(revisions[0] > 0, "revisions increase")
        }

        // 3. Error classification never echoes the server message.
        try check(SonioxProtocol.classifyError(code: 429, type: "limit_exceeded", message: "").kind == .rateLimited, "429 rate limited")
        try check(SonioxProtocol.classifyError(code: nil, type: "max_concurrent_connections_reached", message: "").kind == .rateLimited, "connections limit")
        try check(SonioxProtocol.classifyError(code: 401, type: "unauthenticated", message: "mock-soniox").message.contains("API Key"), "auth error")
        try check(SonioxProtocol.classifyError(code: 402, type: "organization_balance_exhausted", message: "").message.contains("额度"), "balance error")

        // 4. Sessions against the mock service.
        func makeConfig(_ route: String, language: String = "zh") -> LiveTranslateConfiguration {
            var cfg = LiveTranslateConfiguration(enabled: true, language: language)
            cfg.catalog.use(LiveServiceProfile.sonioxDefault().with(endpoint: sonioxBase + route))
            return cfg
        }
        do {
            let session = SonioxLiveSession(allowLocalhost: true)
            var ready = false, ended = false, endError: String? = "pending"
            session.onReady = { ready = true; session.finish() }
            session.onEnd = { endError = $0; ended = true }
            try session.start(configuration: makeConfig("/expect-lang/ja", language: "ja"), key: "mock-soniox", sessionID: "s1")
            try await waitFor { ended }
            try check(ready && endError == nil, "connection test: start accepted, pong confirms, no audio sent")
        }
        for (route, language) in [("/expect-lang/ja", "zh"), ("/unauthorized", "zh")] {
            let session = SonioxLiveSession(allowLocalhost: true)
            var ready = false, ended = false, endError: String?
            session.onReady = { ready = true }
            session.onEnd = { endError = $0; ended = true }
            try session.start(configuration: makeConfig(route, language: language), key: "mock-soniox", sessionID: "s2")
            try await waitFor { ended }
            try check(!ready && endError != nil && !endError!.contains("mock-soniox"), "connection test fails before ready: \(route)")
        }
        for (route, finishes) in [("/ok", true), ("/no-finished", true)] {
            let session = SonioxLiveSession(allowLocalhost: true)
            var ready = false, ended = false, endError: String? = "pending"
            var rows: [String: LiveTranslationUpdate] = [:]
            session.onReady = { ready = true }
            session.onEvent = { if case .update(let u) = $0 { rows[u.segmentID] = u } }
            session.onEnd = { endError = $0; ended = true }
            try session.start(configuration: makeConfig(route), key: "mock-soniox", sessionID: "s3")
            try await waitFor { ready || ended }
            try check(ready && session.append(Data(repeating: 0, count: 3200)), "audio accepted: \(route)")
            try await waitFor { rows["soniox-1"]?.translation == "你好，世界🌏。" }
            if finishes { session.finish() }
            try await waitFor { ended }
            try check(endError == nil && rows["soniox-1"]?.committed == true && rows["soniox-1"]?.source == "Hello world."
                      && rows["soniox-2"]?.source == "Bye." && rows["soniox-2"]?.translation == "再见。" && rows["soniox-2"]?.committed == true,
                      "rows paired and tail finalized: \(route)")
        }
        for (route, rateLimited) in [("/error-frame/429", true), ("/error-frame/401", false), ("/error-frame/402", false)] {
            let session = SonioxLiveSession(allowLocalhost: true)
            var ready = false, ended = false, endError: String?
            session.onReady = { ready = true }
            session.onEnd = { endError = $0; ended = true }
            try session.start(configuration: makeConfig(route), key: "mock-soniox", sessionID: "s4")
            try await waitFor { ready || ended }
            try check(ready && session.append(Data(repeating: 0, count: 640)), "ready before error: \(route)")
            try await waitFor { ended }
            try check(endError != nil && !endError!.contains("mock-soniox") && (session.endKind == .rateLimited) == rateLimited,
                      "error frame classified: \(route)")
        }
        do {
            let session = SonioxLiveSession(finishTimeout: 0.5, allowLocalhost: true)
            var ready = false, ended = false, endError: String?
            var last: LiveTranslationUpdate?
            session.onReady = { ready = true }
            session.onEvent = { if case .update(let u) = $0 { last = u } }
            session.onEnd = { endError = $0; ended = true }
            try session.start(configuration: makeConfig("/hang-on-finish"), key: "mock-soniox", sessionID: "s5")
            try await waitFor { ready }
            _ = session.append(Data(repeating: 0, count: 640))
            try await waitFor { last?.segmentID == "soniox-2" || last?.translation == "你好，世界🌏。" }
            session.finish()
            try await waitFor { ended }
            try check(endError?.contains("尾句处理超时") == true, "finish timeout keeps text and reports it")
        }

        // 5. The guide prompt is a static template: the service's own fields, no saved key.
        try APIKeyStore.save("mock-soniox", endpoint: "livetranslate:" + sonioxBase + "/ok")
        for profile in LiveServiceProfile.builtInDefaults() {
            let guide = LiveServiceGuide.forProfile(profile)
            let prompt = guide.prompt(serviceName: profile.name) { $0 }
            try check(prompt.contains("「\(profile.name)」") && prompt.contains(guide.protocolLine) && prompt.contains(guide.guideURL.absoluteString)
                      && prompt.contains(guide.fields) && !prompt.contains("mock-soniox") && !prompt.contains("%"),
                      "prompt for \(profile.name)")
            try check(guide.tags.count == 3 && guide.guideURL.scheme == "https", "guide for \(profile.name)")
        }
        try check(LiveServiceGuide.forProfile(soniox).tags.contains("仅字幕"), "Soniox card says subtitles only")
        let geminiGuide = LiveServiceGuide.forProfile(LiveServiceProfile.geminiDefault())
        try check(geminiGuide.protocolLine.contains("models/gemini-4-live-translate") && geminiGuide.tags.contains("高精度 <2s"),
                  "Gemini card advertises Gemini 4 Live Translate and <2s latency")

        // 6. AppModel end-to-end: test connection, record a file, keep the speech preference for the other services.
        let suite = "recorder.soniox.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let qwenProfile = LiveServiceProfile(id: LiveServiceProfile.qwenDefaultID, name: LiveServiceProfile.qwenDisplayName, endpoint: qwenBase + "/ok")
        let sonioxProfile = LiveServiceProfile.sonioxDefault().with(endpoint: sonioxBase + "/ok")
        try APIKeyStore.save("mock-only", endpoint: "livetranslate:" + qwenProfile.endpoint)
        var initial = LiveTranslateConfiguration(enabled: true, language: "zh", audioOutput: true)
        initial.catalog.use(qwenProfile)
        initial.catalog.use(sonioxProfile)
        try initial.save(defaults: defaults, allowLocalhost: true)
        let sessionDir = FileManager.default.temporaryDirectory.appendingPathComponent("soniox-sessions-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: sessionDir) }
        let store = SessionStore(directory: sessionDir)
        let app = AppModel(defaults: defaults, integrateSystem: false, liveAllowLocalhost: true,
                           liveClientFactory: { LiveTranslateClient(allowLocalhost: true) },
                           liveKeyReader: { try APIKeyStore.read(endpoint: $0) }, sessionStore: store)
        defer { app.shutdown() }
        app.audioSource = "file"; app.audioFileURL = audioURL
        try check(app.liveProfile.isSoniox && app.liveAudioOutput && !app.liveConfiguration.speechOutputActive,
                  "Soniox selected; saved speech preference kept but inactive")
        app.testLiveConnection()
        try await waitFor { !app.liveTesting }
        try check(app.liveMessage.contains("连接成功") && app.finalText.isEmpty, "AppModel Soniox connection test")
        app.start()
        try await waitFor { app.finalText.count == 2 && app.state == "ready" }
        try check(app.finalText.map(\.text) == ["Hello world.", "Bye."] && app.finalText.map(\.translation) == ["你好，世界🌏。", "再见。"]
                  && !app.livePlaying, "AppModel Soniox recording pairs rows, plays nothing")
        try check(store.list().singleOrNil?.rows.count == 2, "Soniox rows saved")
        app.selectLiveProfile(qwenProfile.id)
        try check(app.liveConfiguration.speechOutputActive, "speech preference returns with Qwen")
        print("PASS: Soniox protocol, token reducer, errors, guide prompts, AppModel recording and speech gating")
    }

    @MainActor static func runSubtitleLinkageTests() throws {
        let suite = "recorder.subtitle.linkage.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let app = AppModel(defaults: defaults, integrateSystem: false)
        defer { app.shutdown() }
        app.state = "ready"

        try check(app.subtitleAutoShowOnSystemAudio == true, "auto-show floating subtitle defaults to true")
        try check(!app.subtitleMode && !app.subtitleClickThroughLocked, "subtitle starts closed and unlocked")

        app.setAudioSource(AudioInputSource.microphone.rawValue)
        try check(!app.isSystemAudioMode, "microphone is not system audio mode")
        app.autoOpenSubtitleIfNeeded(for: .microphone)
        try check(!app.subtitleMode, "microphone mode does not auto-open floating subtitle")

        app.setAudioSource(AudioInputSource.system.rawValue)
        try check(app.isSystemAudioMode, "system audio sets isSystemAudioMode")
        app.autoOpenSubtitleIfNeeded(for: .system)
        try check(app.subtitleMode, "system audio recording auto-opens floating subtitle")

        // Locking click-through works while open and resets when subtitle is closed.
        app.setSubtitleClickThroughLocked(true)
        try check(app.subtitleClickThroughLocked, "click-through lock engages while subtitle is open")
        app.setSubtitleMode(false)
        try check(!app.subtitleMode && !app.subtitleClickThroughLocked, "closing subtitle clears click-through lock")
        app.setSubtitleClickThroughLocked(true)
        try check(!app.subtitleClickThroughLocked, "cannot lock click-through while subtitle is closed")

        // Disabling auto-show persists and suppresses automatic opening for both system & systemMix.
        app.setSubtitleAutoShowOnSystemAudio(false)
        try check(!app.subtitleAutoShowOnSystemAudio, "auto-show preference updated")
        try check(SubtitlePreferences.load(from: defaults).autoShowOnSystemAudio == false, "auto-show preference persisted")
        app.autoOpenSubtitleIfNeeded(for: .system)
        app.autoOpenSubtitleIfNeeded(for: .systemMix)
        try check(!app.subtitleMode, "disabled auto-show does not open subtitle")

        // Re-enabling works for systemMix as well.
        app.setSubtitleAutoShowOnSystemAudio(true)
        app.autoOpenSubtitleIfNeeded(for: .systemMix)
        try check(app.subtitleMode, "systemMix auto-opens floating subtitle when enabled")

        // LiveTranslate profile-switch continuation must not reopen a subtitle the user closed.
        app.setSubtitleMode(false)
        app.autoOpenSubtitleIfNeeded(for: .system, continuingAfterProfileSwitch: true)
        try check(!app.subtitleMode, "continuingAfterProfileSwitch suppresses auto-reopening closed subtitle")

        // openMainWindow invokes the registered SwiftUI scene opener even when no main window is open.
        var reopenCount = 0
        app.openMainWindowAction = { reopenCount += 1 }
        app.openMainWindow()
        try check(reopenCount == 1, "openMainWindow invokes registered scene opener")
        print("PASS: AppModel system audio floating subtitle linkage, continuation guard, main-window reopen and lock reset")
    }

    @MainActor static func runSessionAudioAppModelTests(base: String, audioURL: URL) async throws {
        let suite = "recorder.session.audio.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let mockConfig = LiveTranslateConfiguration(enabled: true, endpoint: base + "/ok")
        try mockConfig.save(defaults: defaults, allowLocalhost: true)
        let sessionDir = FileManager.default.temporaryDirectory.appendingPathComponent("app-audio-sessions-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: sessionDir) }
        let store = SessionStore(directory: sessionDir)

        let app = AppModel(
            defaults: defaults,
            integrateSystem: false,
            liveAllowLocalhost: true,
            liveClientFactory: { LiveTranslateClient(allowLocalhost: true) },
            liveKeyReader: { _ in "mock-only" },
            sessionStore: store
        )
        defer { app.shutdown() }
        app.audioSource = "file"; app.audioFileURL = audioURL
        let waiter = Probe()

        // 1. saveAudio defaults to true and automatically records raw local .m4a alongside LiveTranslate.
        try check(app.saveAudio == true && app.effectiveSaveAudio == true, "saveAudio defaults to enabled")
        app.start()
        try await waiter.wait { app.finalText.count == 1 && app.state == "ready" }
        let firstStored = try checkNotNil(store.load(id: app.activeSessionID), "first session saved")
        try check(firstStored.hasAudio && firstStored.segments.count == 1, "segment 0 has recorded audio")
        let seg0Rel = try checkNotNil(firstStored.segments[0].audioFile, "segment 0 audio_file")
        let seg0URL = try checkNotNil(store.resolveAudioURL(for: firstStored.id, relativePath: seg0Rel), "segment 0 resolves")
        try check(FileManager.default.fileExists(atPath: seg0URL.path), "segment 0 m4a file exists")
        let seg0Mode = ((try? FileManager.default.attributesOfItem(atPath: seg0URL.path)[.posixPermissions]) as? NSNumber)?.intValue ?? -1
        try check(seg0Mode == 0o600, "segment 0 m4a has 0600 permissions")
        try check(firstStored.segments[0].audioMime == "audio/mp4" && (firstStored.segments[0].audioDurationMs ?? 0) > 0, "segment 0 mime and duration")
        try check(app.displayedAudioTimeline?.entries.count == 1, "mini player timeline built for finished session")
        try check(app.canSeekAudio(for: app.finalText[0]), "subtitle row is seekable when segment has audio")

        // 2. Continue recording appends segment 1 with audio and stitches multi-segment virtual timeline.
        app.start()
        try await waiter.wait { app.finalText.count == 2 && app.state == "ready" }
        let continued = try checkNotNil(store.load(id: app.activeSessionID), "continued session saved")
        try check(continued.segments.count == 2 && continued.segments.allSatisfy(\.hasAudio), "both segments have audio")
        try check(app.displayedAudioTimeline?.entries.count == 2, "virtual timeline stitches both segments")

        // 3. Turning saveAudio off stops recording audio while still saving finalized text.
        app.saveAudio = false
        try check(defaults.object(forKey: AppModel.saveAudioKey) as? Bool == false, "saveAudio switch persisted")
        app.start()
        try await waiter.wait { app.finalText.count == 3 && app.state == "ready" }
        let afterOff = try checkNotNil(store.load(id: app.activeSessionID), "third segment saved")
        try check(afterOff.segments.count == 3 && !afterOff.segments[2].hasAudio, "segment 2 recorded no audio when saveAudio is off")
        try check(!app.canSeekAudio(for: app.finalText[2]), "segment without audio is not seekable")

        // 4. Zero-text audio-only session retention when a recording produces audio but no finalized text.
        app.saveAudio = true
        app.newSession()
        // Use a silent-result mock session (a fake LiveTranslationSession that starts capture and ends cleanly without text).
        final class NoTextLiveSession: LiveTranslationSession, @unchecked Sendable {
            var onReady: (() -> Void)?
            var onEvent: ((LiveTranslationSessionEvent) -> Void)?
            var onEnd: ((String?) -> Void)?
            private var receivedBytes = 0
            func start(configuration: LiveTranslateConfiguration, key: String, sessionID: String) throws {
                DispatchQueue.main.async { self.onReady?() }
            }
            func append(_ pcm: Data) -> Bool { receivedBytes += pcm.count; return true }
            func finish() {
                DispatchQueue.main.async {
                    self.onEvent?(.update(.init(segmentID: "draft", startSample: 0, endSample: 1600,
                        source: "partial-source", translation: "partial-translation", revision: 1,
                        sourceDone: false, translationDone: false, committed: false)))
                    self.onEnd?("mock disconnect")
                }
            }
            func cancel() {}
        }
        let audioOnlyApp = AppModel(
            defaults: defaults,
            integrateSystem: false,
            liveAllowLocalhost: true,
            liveKeyReader: { _ in "mock-only" },
            liveSessionFactory: { _ in NoTextLiveSession() },
            sessionStore: store
        )
        defer { audioOnlyApp.shutdown() }
        audioOnlyApp.audioSource = "file"; audioOnlyApp.audioFileURL = audioURL
        audioOnlyApp.start()
        try await waiter.wait { audioOnlyApp.state == "ready" && store.load(id: audioOnlyApp.activeSessionID) != nil }
        let audioOnlyFile = try checkNotNil(store.load(id: audioOnlyApp.activeSessionID), "zero-text audio-only session retained")
        try check(audioOnlyFile.rows.isEmpty && audioOnlyFile.hasAudio && audioOnlyFile.hasContent, "audio-only session has audio and content")
        try check(audioOnlyFile.title.hasSuffix(" 录音会话"), "audio-only default title: \(audioOnlyFile.title)")

        let shared: URL? = await withCheckedContinuation { continuation in
            app.prepareAudioForSharing(afterOff.id) { continuation.resume(returning: $0) }
        }
        let copy = try checkNotNil(shared, "multi-segment share prepared")
        try check(copy.lastPathComponent == SessionExport.audioFileName(afterOff), "share filename follows session rules")
        try check(copy.path.hasPrefix(store.audioRoot.path + "/"), "share copy stays in private audio directory")
        let copyMode = try FileManager.default.attributesOfItem(atPath: copy.path)[.posixPermissions] as? NSNumber
        try check(copyMode?.intValue == 0o600, "share copy uses private permissions")
        try check(SessionAudioMerger.audioDurationMs(of: copy) > 0, "merged share has audio")
        // A missing intermediate segment must not silently shorten an export.
        let moved = seg0URL.appendingPathExtension("missing")
        try FileManager.default.moveItem(at: seg0URL, to: moved)
        try check(app.sessionAudioURLs(for: afterOff).isEmpty, "incomplete multi-segment export rejected")
        try FileManager.default.moveItem(at: moved, to: seg0URL)
        // 5. clearAllSessionAudio deletes audio files, keeps text session intact, and removes audio-only session.
        let bytesBefore = store.totalAudioBytes()
        try check(bytesBefore > 0, "audio bytes > 0 before clear")
        app.refreshSessions()
        app.clearAllSessionAudio()
        try check(store.totalAudioBytes() == 0, "audio bytes == 0 after clearAllSessionAudio")
        try check(!FileManager.default.fileExists(atPath: copy.path), "clear removes the local share copy")
        let keptText = try checkNotNil(store.load(id: afterOff.id), "text session preserved after clearAllSessionAudio")
        try check(keptText.rows.count == 3 && !keptText.hasAudio, "text rows kept, audio metadata cleared")
        try check(store.load(id: audioOnlyFile.id) == nil, "audio-only session removed by clearAllSessionAudio")
        try check(app.displayedAudioTimeline == nil, "mini player hidden after clearAllSessionAudio")
        // Simulate a restart with an empty JSON and a recoverable stream on a temporarily read-only volume.
        var waiting = audioOnlyFile
        waiting.segments[0].audioFile = nil
        waiting.segments[0].audioDurationMs = nil
        waiting.segments[0].audioMime = nil
        try store.save(waiting)
        let folder = try store.prepareAudioDirectory(for: waiting.id)
        let part = folder.appendingPathComponent("seg-0.part")
        try FileManager.default.createDirectory(at: part, withIntermediateDirectories: false)
        let stream = part.appendingPathComponent("stream.aac")
        try Data([0xff, 0xf1, 0x60, 0x40, 0x01, 0x1f, 0xfc, 0x00]).write(to: stream)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
        let restarted = AppModel(defaults: defaults, integrateSystem: false, sessionStore: store)
        try await waiter.wait { !restarted.recoveringAudio }
        restarted.selectSession(waiting.id)
        restarted.shutdown()
        try check(store.load(id: waiting.id) != nil && FileManager.default.fileExists(atPath: stream.path),
                  "opening then quitting never deletes a session awaiting audio recovery")
        print("PASS: AppModel local raw audio recording (#88), multi-segment timeline/seek, saveAudio toggle, zero-text retention and clearAllSessionAudio")
    }

    private static func checkNotNil<T>(_ value: T?, _ message: String) throws -> T {
        guard let value else { throw LiveTestError(message: message) }
        return value
    }
}

private extension LiveServiceProfile {
    func with(endpoint: String) -> LiveServiceProfile { var copy = self; copy.endpoint = endpoint; return copy }
}

private extension Array {
    var singleOrNil: Element? { count == 1 ? first : nil }
}
