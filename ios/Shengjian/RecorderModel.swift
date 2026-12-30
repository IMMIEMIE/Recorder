import AVFoundation
import SwiftUI

enum Destination: Hashable { case translate, dialogue, graph, history, settings }
enum DialogueMode { case face, watch }

struct RecorderPreferences: Codable {
    var source = AudioSource.microphone
    var bluetooth = false
    var reconnect = true
    var floating = false
    var bilingual = true
    var liveActivity = true
    var showTranslationOnLockScreen = false
    var a = "zh"
    var b = "en"
    var facing = true

    private static let key = "recorder.options.v1"
    static func load(from defaults: UserDefaults) -> Self {
        guard let data = defaults.data(forKey: key),
              let result = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return result
    }
    func save(to defaults: UserDefaults) { defaults.set(try? JSONEncoder().encode(self), forKey: Self.key) }
}

@MainActor @Observable
final class RecorderModel {
    typealias Capture = @MainActor (AudioSource, Bool, Bool) async throws -> Void
    private(set) var tab = Destination.translate
    // The bottom bar owns one voice tab. Only the mode picker changes the
    // translation lanes when coming back from a different tab.
    var rootTab: Destination {
        get { tab == .dialogue ? .translate : tab }
        set {
            guard newValue != rootTab else { return }
            navigate(newValue == .translate && dialogue ? .dialogue : newValue)
        }
    }
    var askDialogue = false
    var discardDestination: Destination?
    var showingBroadcast = false
    private let defaults: UserDefaults
    var options: RecorderPreferences {
        didSet {
            options.save(to: defaults)
            guard active, !preparing else { return }
            if oldValue.reconnect != options.reconnect { updatePreferences() }
            if oldValue.liveActivity != options.liveActivity { startActivity() }
            if oldValue.a != options.a || oldValue.b != options.b, dialogue {
                engine.configureDialogue((options.a, options.b))
            }
            updateSurfaces()
        }
    }
    private(set) var config: LiveTranslateConfiguration
    private(set) var configured = Set<String>()
    var configuredHere: Bool { configured.contains(config.profile.id) }

    let library: SessionLibrary
    let audioPlayer = SessionAudioPlayer()
    let watchTalk: PhoneDuo
    let graph = GraphModel()
    let captions = FloatingCaptions()
    private let activity = NowTranslating()
    private let audio = TranslationAudio()
    private let rawRecorder: RawAudioRecorder
    let engine: TranslationEngine
    private(set) var state = TranslationEngine.State.idle
    private(set) var live: [LiveRow] = []
    private(set) var status = ""
    private(set) var dialogue = false
    private(set) var dialogueMode = DialogueMode.face
    var usesWatch: Bool { dialogue && dialogueMode == .watch }
    var canSwitchDialogueMode: Bool {
        dialogue && !active && !testing && !watchTalk.active
    }
    private(set) var level: Float = 0
    private(set) var playing = false
    private(set) var preparing = false
    private(set) var finalizingAudio = false
    private(set) var currentSource: AudioSource = .microphone
    private(set) var startedAt = Date()
    private var startTask: Task<Void, Never>?
    private var rawFinalizeTask: Task<RecordedSegmentAudio?, Never>?
    private var finishTask = UIBackgroundTaskIdentifier.invalid
    private var activeKey = ""
    private(set) var slowNetwork = false
    private(set) var slowService = false
    var message = ""
    var fault = ""
    var needsPermission = false
    var testing = false
    var draft = ServiceDraft()

    var active: Bool { preparing || state != .idle }
    var finishing: Bool { state == .finishing }
    var recordingLocked: Bool { active || finalizingAudio || library.recordingID != nil || watchTalk.active }
    var canPlayHistory: Bool { library.loaded && !recordingLocked && !usesWatch }
    var source: AudioSource { active ? currentSource : dialogue ? .microphone : options.source }
    var systemAvailable: Bool { audio.supportsSystemAudio }
    var readingOther: Bool { active && library.selectedID != library.recordingID }
    var transcript: [LiveRow] { library.transcript(live: live) }

    init(defaults: UserDefaults = .standard, store: SessionStore = .init(), engine: TranslationEngine? = nil) {
        self.defaults = defaults
        self.options = RecorderPreferences.load(from: defaults)
        self.config = LiveTranslateConfiguration.load(defaults: defaults)
        self.library = SessionLibrary(store: store, defaults: defaults)
        self.rawRecorder = RawAudioRecorder(store: store)
        self.watchTalk = PhoneDuo(library: library, speech: TurnSpeech(), link: DuoLink(),
                                  translator: DuoTranslator(), defaults: defaults)
        self.engine = engine ?? TranslationEngine()
        let engine = self.engine
        watchTalk.makeEngine = { engine.newRecording() }
        watchTalk.resolveService = { [weak self] in
            guard let self, !self.active, !self.testing else { throw AIError.message(tr("dialogue_service_locked")) }
            let current = try self.config.validated(for: self.config.profile)
            return try DuoService(configuration: current, key: current.credential(), reconnect: self.options.reconnect)
        }
        _ = ErrorLogStore.shared
        if !audio.supportsSystemAudio { options.source = .microphone }
        refreshKeys()
        draft.reset(to: config.profile)
        engine.onChange = { [weak self] in self?.render() }
        engine.onStopPlayback = { [weak self] in self?.audio.stopPlayback(notifyCancellation: false) }
        engine.onPCM = { [weak self] data in
            guard let self, self.config.speechOutputActive else { return }
            if !self.audio.play(data, volume: self.config.volume) {
                if self.dialogue {
                    self.engine.dialoguePlaybackFailed()
                } else {
                    self.engine.stopPlayback()
                }
                self.message = tr("err_playback_start_failed")
            }
        }
        engine.onTestDiagnostic = { profile, details, text, key in
            ErrorLogStore.shared.record(profile: profile, diagnostics: details, secret: key,
                                        category: "test_connection", message: text)
        }
        engine.onDiagnostic = { [weak self] profile, details, text in
            guard let self else { return }
            let secret = (try? self.config.validated(for: profile).credential()) ?? self.activeKey
            ErrorLogStore.shared.record(profile: profile, diagnostics: details, secret: secret,
                category: self.engine.error.isEmpty ? "session_interrupted" : "session_error",
                message: text, params: self.logParameters)
        }
        audio.onPCM = { [weak self] data in
            guard let self else { return }
            self.ingestCapturedPCM(data)
        }
        rawRecorder.onDegraded = { [weak self] reason in
            guard let self else { return }
            switch reason {
            case .lowStorage:
                self.message = tr("notice_audio_recording_low_storage")
            case .encoderFailed, .writeFailed:
                self.message = tr("notice_audio_recording_failed")
            }
        }
        audioPlayer.canPlay = { [weak self] in self?.canPlayHistory == true }
        audioPlayer.onWillPlay = { [weak self] in
            self?.stopPlayback()
        }
        audio.onError = { [weak self] message in
            guard let self else { return }
            self.recordAudioError(message)
            if self.preparing { self.stop(); self.fault = message }
            else if self.active { self.engine.captureInterrupted(message) }
            else { self.message = message }
        }
        audio.onLevel = { [weak self] in self?.level = $0 }
        audio.onPlaybackChanged = { [weak self] in self?.playing = $0 }
        audio.onPlaybackDrained = { [weak self] in self?.engine.dialoguePlaybackEnded() }
        audio.onPlaybackCancelled = { [weak self] in self?.engine.dialoguePlaybackCancelled() }
        audio.onNotice = { [weak self] in self?.message = $0 }
        audio.onBroadcastPicker = { [weak self] in self?.showingBroadcast = $0 }
        captions.onError = { [weak self] in self?.message = $0 }
    }

    var logParameters: [String: String] {
        ["targetLanguage": config.language, "audioOutput": String(config.speechOutputActive),
         "audioSource": source.rawValue, "autoReconnect": String(options.reconnect),
         "dialogue": String(dialogue), "playbackTiming": config.playbackTiming.rawValue]
    }

    private func recordAudioError(_ message: String) {
        ErrorLogStore.shared.record(profile: config.profile, secret: activeKey, category: "audio_error",
                                    message: message, params: logParameters)
    }

    func selectHistory() {
        // Browsing a saved transcript must not switch the running session back to one-way.
        if dialogue && active { tab = readingOther ? .translate : .dialogue }
        else { navigate(.translate) }
    }

    func selectDialogueMode(_ mode: DialogueMode) {
        guard canSwitchDialogueMode, mode != dialogueMode else { return }
        if mode == .watch {
            audioPlayer.stop()
            stopPlayback()
        }
        dialogueMode = mode
    }

    func acknowledgeDialogue(capture: Capture? = nil) {
        guard !usesWatch, tab == .dialogue || tab == .translate else { return }
        defaults.set(true, forKey: "dialogue.acknowledged")
        if dialogue { start(capture: capture ?? audio.start) }
        else { navigate(.dialogue) }
    }

    func navigate(_ destination: Destination) {
        guard !watchTalk.active else { return }
        guard destination != tab || (destination == .translate && dialogue) else { return }
        if tab == .settings && !draft.save(into: self) {
            if !testing { discardDestination = destination }
            return
        }
        if destination == .dialogue || destination == .translate {
            let next = destination == .dialogue
            if next && !dialogue && active && currentSource != .microphone {
                message = tr("dialogue_mode") + " · " + tr("permission_mic")
                tab = .translate
                return
            }
            if dialogue != next {
                guard !finishing, !preparing else { return }
                if next && active && !defaults.bool(forKey: "dialogue.acknowledged") {
                    askDialogue = true
                    return
                }
                // Switching an existing live session keeps using the phone microphone.
                if next && active { dialogueMode = .face }
                dialogue = next
                audio.dialogue = next
                if active { engine.configureDialogue(next ? (options.a, options.b) : nil) }
            }
            if next && active, let id = library.recordingID { library.selectedID = id }
        }
        if destination == .settings { draft.reset(to: config.profile) }
        discardDestination = nil
        tab = destination
    }

    func swap() {
        var next = options
        (next.a, next.b) = (options.b, options.a)
        options = next
    }

    func refreshKeys() {
        configured = Set(config.catalog.profiles.compactMap { profile in
            guard let key = try? config.validated(for: profile).credential(), !key.isEmpty else { return nil }
            return profile.id
        })
    }

    func apply(_ value: LiveTranslateConfiguration, key: String = "") throws {
        guard !watchTalk.active else { throw AIError.message(tr("dialogue_service_locked")) }
        let next = try value.validated(for: value.profile)
        guard !active || key.isEmpty && next.profile == config.catalog.profile(id: next.profile.id)
        else { throw AIError.message(tr("dialogue_service_locked")) }
        let changed = config.profile != next.profile || !key.isEmpty
        if active && changed {
            let credential = try next.credential()
            guard !credential.isEmpty else { throw AIError.message(tr("notice_profile_key_missing", next.profile.name)) }
            activeKey = credential
        }
        try Credentials.save(key, account: next.keyAccount)
        try next.save(defaults: defaults, allowLocalhost: LiveTranslateConfiguration.allowLocalMock)
        let speechChanged = config.speechOutputActive != next.speechOutputActive
        config = next
        watchTalk.startError = ""
        if active && speechChanged { audio.setSpeechEnabled(config.speechOutputActive) }
        if changed { refreshKeys() }
        if active { updatePreferences() }
        if !config.speechOutputActive { audio.stopPlayback() }
    }

    private func updatePreferences() {
        audio.setVolume(config.volume)
        engine.updatePreferences(configuration: config, key: activeKey, autoReconnect: options.reconnect)
    }

    func change(_ mutate: (inout LiveTranslateConfiguration) -> Void) {
        guard !finishing, !preparing, !testing else { return }
        if tab == .settings && !draft.save(into: self) { return }
        var next = config
        mutate(&next)
        do { try apply(next) }
        catch { fault = InterfaceLanguage.message(error.localizedDescription) }
    }

    func start() {
        start(capture: audio.start)
    }

    func start(capture: @escaping Capture) {
        guard !active, !finalizingAudio, !testing, !usesWatch, !watchTalk.active else { return }
        if dialogue && configuredHere && !defaults.bool(forKey: "dialogue.acknowledged") {
            askDialogue = true
            return
        }
        dismiss()
        let saved: String
        do { saved = try config.credential() }
        catch { fault = error.localizedDescription; return }
        guard !saved.isEmpty else { navigate(.settings); return }
        audioPlayer.unload()
        audio.stop()
        currentSource = source
        preparing = true
        audio.dialogue = dialogue
        startTask = Task {
            do {
                // Wait for startup recovery and any pending audio deletion before opening capture.
                await library.waitForIO()
                try Task.checkCancellation()
                try await capture(currentSource, options.bluetooth, config.speechOutputActive)
                guard !Task.isCancelled else { return }
                preparing = false
                activeKey = saved
                startedAt = .now
                library.begin(targetLanguage: config.language)
                startRawAudioIfEnabled()
                engine.start(configuration: config, key: saved, autoReconnect: options.reconnect,
                             dialogue: dialogue ? (options.a, options.b) : nil)
                render()
                if active {
                    UIApplication.shared.isIdleTimerDisabled = true
                    startActivity()
                }
            } catch {
                guard !Task.isCancelled else { return }
                preparing = false
                audio.stop()
                fault = error.localizedDescription
                needsPermission = currentSource.usesMicrophone && AVAudioApplication.shared.recordPermission == .denied
                recordAudioError(fault)
            }
            startTask = nil
        }
    }

    /// Shared 16 kHz mono PCM16 tap for microphone, system audio, mixed input and face-to-face sessions.
    func ingestCapturedPCM(_ pcm: Data) {
        rawRecorder.append(pcm)
        engine.append(audio.recognitionPCM(pcm))
    }

    private func startRawAudioIfEnabled() {
        rawFinalizeTask = nil
        guard library.shouldRecordAudio,
              let sessionID = library.recordingID,
              let segmentIndex = library.activeSegmentIndex else { return }
        rawRecorder.start(sessionID: sessionID, segmentIndex: segmentIndex)
    }

    private func beginRawAudioFinalization() {
        guard rawFinalizeTask == nil else { return }
        if rawRecorder.hasCapturedPCM {
            let recorder = rawRecorder
            rawFinalizeTask = Task { await recorder.finish() }
        } else {
            rawRecorder.cancel()
        }
    }

    func stop() {
        if preparing {
            startTask?.cancel()
            startTask = nil
            preparing = false
            rawRecorder.cancel()
            audio.stop()
            return
        }
        guard active, !finishing else { return }
        audio.stopCapture()
        beginRawAudioFinalization()
        beginFinishing()
        engine.stop()
    }

    private func beginFinishing() {
        guard finishTask == .invalid else { return }
        finishTask = UIApplication.shared.beginBackgroundTask(withName: "Final transcript") { [weak self] in
            self?.library.flush()
            self?.endFinishing()
        }
    }

    private func endFinishing() {
        if finishTask != .invalid { UIApplication.shared.endBackgroundTask(finishTask); finishTask = .invalid }
    }

    func stopPlayback() {
        engine.stopPlayback()
        audio.stopPlayback()
    }

    func dismiss() {
        message = ""
        fault = ""
        needsPermission = false
        engine.dismissMessages()
    }

    private func render() {
        state = engine.state
        live = engine.rows
        status = engine.status
        slowNetwork = engine.slowNetwork
        slowService = engine.slowService
        if !engine.error.isEmpty { fault = InterfaceLanguage.message(engine.error) }
        if !engine.notice.isEmpty { message = InterfaceLanguage.message(engine.notice) }
        guard library.recordingID != nil else { return }
        library.update(rows: live)
        if state == .idle {
            guard !finalizingAudio else { return }
            // A saved transcript can be open while a two-way recording ends.
            // Keep that transcript visible and its next start in single mode.
            if dialogue && tab == .translate {
                dialogue = false
                audio.dialogue = false
            }
            audio.stopCapture()
            beginRawAudioFinalization()
            captions.stop()
            activity.end()
            UIApplication.shared.isIdleTimerDisabled = false
            activeKey = ""
            level = 0
            if let finalizeTask = rawFinalizeTask {
                rawFinalizeTask = nil
                finalizingAudio = true
                beginFinishing()
                let commitTask = Task { @MainActor [weak self] in
                    let recorded = await finalizeTask.value
                    guard let self else { return }
                    self.library.finish(segmentAudio: recorded)
                    self.finalizingAudio = false
                    self.endFinishing()
                }
                library.trackPendingFinalization(commitTask)
            } else {
                library.finish(segmentAudio: nil)
                endFinishing()
            }
        } else {
            if finishing {
                audio.stopCapture()
                beginRawAudioFinalization()
                beginFinishing()
            }
            updateSurfaces()
        }
    }

    private func startActivity() {
        if options.liveActivity {
            activity.begin(status: displayStatus) { [weak self] in self?.stop() }
            updateSurfaces()
        } else { activity.end() }
    }

    var displayStatus: String {
        if preparing { return tr("connecting") }
        if !status.isEmpty, active { return status }
        switch state {
        case .idle: return tr(library.selected == nil ? "ready" : "completed")
        case .connecting: return tr("connecting")
        case .reconnecting: return tr("status_reconnecting")
        case .recording: return tr("recording")
        case .finishing: return tr("finishing")
        }
    }

    private func updateSurfaces() {
        let caption = live.last { !$0.translation.isEmpty || !$0.source.isEmpty }
        let translation = caption?.translation ?? ""
        activity.update(status: displayStatus, translation: options.showTranslationOnLockScreen
            ? live.last(where: { !$0.translation.isEmpty })?.translation ?? "" : "")
        if options.floating {
            let source = options.bilingual ? caption?.source ?? "" : ""
            captions.update(source: source, translation: translation.isEmpty && source.isEmpty ? tr("floating_waiting_audio") : translation)
        } else if captions.isPrepared { captions.stop() }
    }
}
