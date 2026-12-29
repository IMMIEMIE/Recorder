import SwiftUI
import AVFoundation
import Carbon
import CoreGraphics
import UniformTypeIdentifiers
import Combine
// SwiftPM builds import the backend module; the swiftc test scripts compile its sources into one module.
#if canImport(RecorderBackend)
import RecorderBackend
#endif

struct TranslationPart {
    var text: String
    var revision: Int
    var done: Bool
}

struct Transcript: Identifiable {
    let id: String
    var text: String
    var seconds: Double
    var sourceDone = true
    var incomplete = false
    /// Keyed by backend unit id; a sentence carried past a forced cut can anchor a second unit here.
    var translations: [Int: TranslationPart] = [:]
    /// Index of the recording segment within its conversation session (docs/SESSIONS.md).
    var segment = 0
    var languages = SessionRowLanguages()
    /// A reconnect marker restored from a session file; it has no text.
    var isBreak = false
    var translation: String { translations.keys.sorted().compactMap { translations[$0]?.text }.filter { !$0.isEmpty }.joined(separator: " ") }
    var translating: Bool { translations.values.contains { !$0.done } }
}

final class AppModel: ObservableObject {
    @Published private(set) var subtitleMode = false
    @Published private(set) var subtitleClickThroughLocked = false
    @Published private(set) var subtitleAutoShowOnSystemAudio = true
    private var subtitleWindow: SubtitleWindowController?
    private var suppressAutoSubtitleForContinuation = false
    /// Registered from the SwiftUI scene so the floating subtitle can reopen the main window even after it is closed.
    var openMainWindowAction: (() -> Void)?
    var isSystemAudioMode: Bool {
        (AudioInputSource(rawValue: audioSource) ?? .microphone).usesSystemAudio
    }
    @Published var state = "connecting" {
        didSet {
            let active = ["recording", "finalizing"]
            if active.contains(oldValue) && !active.contains(state) { endSessionSegment() }
            if oldValue != state { syncSessionAudioPlayer() }
        }
    }
    @Published var detail = "正在启动本地推理服务…"
    @Published var error = ""
    /// The transcript of the active conversation session; persisted (finalized rows only) by the session code below.
    @Published var finalText: [Transcript] = [] { didSet { scheduleSessionSave() } }
    @Published var partial = ""
    @Published var level: Float = 0
    @Published var microphones: [Microphone] = []
    @Published var audioSource = AudioInputSource.microphone.rawValue {
        didSet { persistAudioSource() }
    }
    @Published var audioFileURL: URL? {
        didSet { persistAudioSource() }
    }
    private var restoringAudioSource = false
    private let additionalInput = AdditionalAudioInput()
    private let audioMixer = PCM16AudioMixer()
    private var startAttempt = UUID()
    @Published var device: AudioDeviceID = 0
    @Published var permission = "尚未请求"
    @Published private(set) var screenCaptureAuthorized = false
    @Published private(set) var headphonesConnected = false
    var screenCapturePermission: String { screenCaptureAuthorized ? "已允许" : "未允许" }
    var audioSourceTitle: String { (AudioInputSource(rawValue: audioSource) ?? .microphone).titleKey }
    var shouldShowEchoHint: Bool {
        guard !headphonesConnected else { return false }
        return audioSource == AudioInputSource.systemMix.rawValue
            || (liveEnabled && liveConfiguration.speechOutputActive && audioSource == AudioInputSource.microphone.rawValue)
    }
    @Published var modelID = "mlx-community/Qwen3-ASR-1.7B-bf16"
    @Published var asrProvider = "local"
    @Published var asrAPIBaseURL = "https://api.openai.com/v1"
    @Published var asrAPIModel = ""
    @Published var asrAPIKeyInput = ""
    @Published var asrAPIProtocol = "openai"
    @Published var asrConnectionMessage = ""
    @Published private(set) var asrTesting = false
    private var asrTestClient: StreamingASRClient?
    /// Set and read under audioLock: capture callbacks route PCM to it instead of the backend.
    private var streamClient: StreamingASRClient?
    private var streamAttempt = UUID()
    private var activeASRProvider = "local"
    private var activeAPIBaseURL = ""
    private var activeAPIModel = ""
    private var activeAPIProtocol = "openai"
    static let qwenID = "mlx-community/Qwen3-ASR-1.7B-bf16"
    static let whisperID = "mlx-community/whisper-large-v3-turbo"
    @Published var activeModelID = "mlx-community/Qwen3-ASR-1.7B-bf16"
    @Published var preset = "mlx-community/Qwen3-ASR-1.7B-bf16"
    @Published var localPath = ""
    @Published var revision = ""
    @Published var language = "auto"
    @Published var previewInterval = 1200
    @Published var endpointMode = "smart"
    @Published var silence = 1000
    @Published var maxSegment = 18
    @Published var progress = 0.0
    @Published var progressLabel = ""
    static let translatorQwenID = "mlx-community/Qwen3-4B-Instruct-2507-4bit"
    static let translatorHunyuanID = "mlx-community/Hunyuan-MT-7B-4bit"
    /// Must match Backend.translationTargets (Sources/RecorderBackend/BackendTypes.swift).
    static let translationTargets = ["简体中文", "繁體中文", "English", "日本語", "한국어", "Français", "Deutsch", "Español", "Русский"]
    @Published var translationProvider = "local"
    @Published var translationAPIProfile = ""
    private let apiTranslations = APITranslationQueue()
    @Published var translationEnabled = false
    @Published var translationTarget = "简体中文"
    @Published var translatorPreset = AppModel.translatorQwenID
    @Published var translatorModelID = AppModel.translatorQwenID
    @Published var translatorRevision = ""
    @Published var activeTranslatorID = ""
    @Published var translatorState = "idle"
    @Published var translatorDetail = ""
    @Published var translatorProgress = 0.0
    @Published var translatorProgressLabel = ""
    @Published var translationTick = 0
    @Published var holdToTalk = UserDefaults.standard.bool(forKey: "holdToTalk") {
        didSet { UserDefaults.standard.set(holdToTalk, forKey: "holdToTalk") }
    }
    @Published var shortcutKey = UserDefaults.standard.string(forKey: "shortcutKey") ?? "Space" {
        didSet { UserDefaults.standard.set(shortcutKey, forKey: "shortcutKey"); registerShortcut() }
    }
    private var transport: BackendChannel?
    private let capture = AudioCapture()
    private var session = ""
    private var seen = Set<String>()
    private var rows: [String:Int] = [:]
    private var translatorSelectionLoaded = false
    private var revisions: [Int:Int] = [:]
    private var sequence = 0
    private var samples = 0
    private let audioLock = NSLock()
    private var accepting = false
    private var hotKey: EventHotKeyRef?
    private var hotHandler: EventHandlerRef?
    private var sleepObserver: NSObjectProtocol?
    private var activeObserver: NSObjectProtocol?
    private let integrateSystem: Bool
    private let screenCaptureAuthorizedCheck: () -> Bool
    private let microphoneAccessRequester: (@escaping (Bool) -> Void) -> Void
    @Published private var pendingStart = false
    private var generation = UUID()
    @Published private(set) var liveConfiguration = LiveTranslateConfiguration()
    @Published var liveProfile = LiveServiceProfile() {
        didSet {
            if oldValue.endpoint != liveProfile.endpoint || oldValue.id != liveProfile.id || oldValue.protocolID != liveProfile.protocolID { liveKeyInput = "" }
        }
    }
    var liveEndpoint: String {
        get { liveProfile.endpoint }
        set { liveProfile.endpoint = newValue }
    }
    @Published var liveLanguage = "zh"
    @Published var liveAudioOutput = false
    @Published var liveVolume: Float = 0.8
    @Published var livePlaybackTiming: LiveTranslatePlaybackTiming = .streaming
    @Published private(set) var livePlaying = false
    @Published private(set) var replayingTranscriptID: String?
    @Published private(set) var replayRevision = 0
    private var replayCache = LiveSessionReplayCache()
    private let replayPlayer = LiveTranslateAudioPlayer()
    private var replayAttempt = UUID()
    private let liveAudioPlayer = LiveTranslateAudioPlayer()
    private var liveAudioMuted = false
    private var livePlaybackSession = UUID()
    @Published var liveKeyInput = ""
    @Published private(set) var liveKeyRevision = 0
    @Published var liveMessage = ""
    @Published private(set) var liveServiceSlow = false
    private var switchAfterDrain: LiveServiceProfile?
    private var resumeFileFrame: AVAudioFramePosition = 0
    @Published private(set) var liveTesting = false
    private let liveClientFactory: () -> LiveTranslateClient
    private let liveSessionFactory: ((LiveTranslateProvider) -> any LiveTranslationSession)?
    private let liveKeyReader: (String) throws -> String?
    private let liveAllowLocalhost: Bool
    private let liveDefaults: UserDefaults
    /// The local error log (docs/ERROR-LOG.md); nil in tests that do not pass one.
    let errorLog: ErrorLogStore?
    private var lastErrorLogged: (key: String, at: Date)?
    private var liveSession: (any LiveTranslationSession)?
    private var liveRowRevisions: [String: Int] = [:]
    private var liveSentenceRows = LiveSentenceRows()
    private var liveRowRanges: [String: (Int, Int)] = [:]
    private var liveUntranslatedRanges: [(Int, Int)] = []
    private let localSpeech: any LocalSpeechOutputting
    private let replaySpeech: any LocalSpeechOutputting
    let hyModelStore: HyModelStore
    private let hyRuntime = HyLocalSession()
    private let runtimeVerified: () -> Bool
    private let runtimeExecutable: () -> URL?
    private var hyObservation: AnyCancellable?
    private var hyLoadAttempt = UUID()
    @Published var liveProvider: LiveTranslateProvider = .qwenCloud
    @Published private(set) var hyRuntimeState = "idle"
    @Published private(set) var hyRuntimeDetail = "本地模型未加载"
    var hyRuntimeVerified: Bool { runtimeVerified() }
    var hyRuntimeUnavailableReason: String { HyRuntimeAvailability.unavailableReason }
    /// The model occupies about 23 GB while loaded; below this it would push everything else into swap.
    var hyMemoryIsLow: Bool { ProcessInfo.processInfo.physicalMemory < 32 << 30 }
    var canLoadHyModel: Bool {
        !liveSettingsBusy && liveEnabled && liveConfiguration.provider == .hyLocal && hyRuntimeVerified
            && !["loading", "ready"].contains(hyRuntimeState) && hyModelStore.state != "downloading"
    }
    private var liveAttempt = UUID()
    // Conversation sessions (see the extension at the end of this file).
    let sessionLibrary: SessionLibrary
    @Published private(set) var sessionSummaries: [SessionSummary] = []
    /// The session that owns `finalText`; recordings always write here.
    @Published private(set) var activeSessionID = ""
    @Published private(set) var activeSessionSaved = false
    /// A different session opened read-only (while the active one is recording).
    @Published private(set) var viewedSession: SessionFile? {
        didSet {
            viewedTranscripts = viewedSession.map(Self.transcripts(from:))
            syncSessionAudioPlayer()
        }
    }
    // Keep the read-only session projection while the active recording publishes meter and text updates.
    private var viewedTranscripts: [Transcript]?
    @Published var exportRequest: SessionExportRequest?
    @Published var persistSessions = true {
        didSet {
            guard oldValue != persistSessions else { return }
            liveDefaults.set(persistSessions, forKey: Self.persistSessionsKey)
            sessionLibrary.persist = persistSessions
            if persistSessions && activeSessionSaved { lastSavedSession = nil; saveActiveSession() }
        }
    }
    @Published var saveAudio = true {
        didSet {
            guard oldValue != saveAudio else { return }
            liveDefaults.set(saveAudio, forKey: Self.saveAudioKey)
        }
    }
    @Published private(set) var audioStorageBytes: Int64 = 0
    @Published var audioNotice = ""
    @Published private(set) var exportingAudio = false
    let sessionAudioPlayer = SessionAudioPlayer()
    private var sessionAudioRecorder: SessionAudioRecorder?
    private var activeRecordingAudioSegment: (sessionID: String, segmentIndex: Int)?
    @Published private var pendingAudioMerges: Set<String> = []
    @Published private(set) var recoveringAudio = false
    private var recoverableSessionIDs: Set<String> = []
    var audioStorageBusy: Bool { recoveringAudio || !pendingAudioMerges.isEmpty || exportingAudio }
    private var sharedAudioTempDirectory: URL?
    private var activeMeta = SessionFile(id: SessionFile.newID(), title: "", createdAtMs: 0, updatedAtMs: 0)
    private var lastSavedSession: SessionFile?
    private var recordingSegments: [String: Int] = [:]
    private var openSegment: Int?
    private var finalizedRows: [String: (source: String, translation: String)] = [:]
    private var orphanTranslations: [String: OrphanTranslation] = [:]
    private var sessionSaveScheduled = false
    private var sessionSaveFailed = false
    var liveEnabled: Bool { liveConfiguration.enabled }
    var liveSettingsBusy: Bool { recording || pendingStart || state == "finalizing" || liveTesting }
    var canStop: Bool { recording || pendingStart || (liveEnabled && state == "connecting") }


    var busy: Bool { !["idle", "ready", "error"].contains(state) }
    var inputBusy: Bool { busy || pendingStart || liveTesting || asrTesting }
    /// "qwen_realtime" is the historical config tag for the WebSocket streaming ASR protocol.
    var streamingASR: Bool { asrProvider == "api" && asrAPIProtocol == "qwen_realtime" }
    private var streamingActive: Bool { activeASRProvider == "api" && activeAPIProtocol == "qwen_realtime" }
    var recording: Bool { state == "recording" }
    var canStart: Bool {
        if liveEnabled { return state == "ready" && !liveTesting && (liveConfiguration.provider == .qwenCloud || (hyRuntimeVerified && hyRuntimeState == "ready")) }
        return state == "ready" && !asrTesting && asrProvider == activeASRProvider &&
        (asrProvider != "api" || (asrAPIBaseURL == activeAPIBaseURL && asrAPIModel == activeAPIModel && asrAPIProtocol == activeAPIProtocol))
    }
    var joinedText: String { displayedTranscripts.filter { !$0.isBreak }.map { $0.text.isEmpty ? $0.translation : $0.text }.joined(separator: "\n") }
    var exportText: String { Self.plainText(finalText) }
    static func plainText(_ items: [Transcript]) -> String {
        let translated = items.contains { !$0.translation.isEmpty }
        return items.map { item in
            if item.isBreak { return "【\(SessionExport.breakMarker)】" }
            let translation = item.translation
            return [item.text, translation].filter { !$0.isEmpty }.joined(separator: "\n")
        }.joined(separator: translated ? "\n\n" : "\n")
    }
    var translatorBusy: Bool { ["downloading", "loading", "warming"].contains(translatorState) }
    var translatorStatusTitle: String {
        ["idle":"未加载", "downloading":"下载中", "loading":"加载中", "warming":"预热中", "ready":"已就绪", "error":"需要处理"][translatorState] ?? translatorState
    }
    var activeTranslatorName: String {
        switch activeTranslatorID {
        case Self.translatorQwenID: return "Qwen3 4B"
        case Self.translatorHunyuanID: return "Hunyuan-MT 7B"
        default: return activeTranslatorID.split(separator: "/").last.map(String.init) ?? activeTranslatorID
        }
    }
    var translationSummary: LocalizedStringKey {
        if liveEnabled { return "\(liveConfiguration.modelName) → \(liveConfiguration.languageName)" }
        if translationProvider == "api" {
            guard translationEnabled else { return "已关闭" }
            let profile = AIProfiles.shared.profiles.first { $0.id == translationAPIProfile }
            return profile.map { "API · \($0.modelID) → \(translationTarget)" } ?? "请在翻译设置中选择 API 服务"
        }
        if translatorState == "downloading" { return "正在下载翻译模型…" }
        if ["loading", "warming"].contains(translatorState) { return "正在加载翻译模型…" }
        guard translationEnabled else { return "已关闭" }
        if translatorState == "ready", !activeTranslatorID.isEmpty { return "\(activeTranslatorName) → \(translationTarget)" }
        if translatorState == "error" { return "翻译模型需要处理" }
        return "译为\(translationTarget) · 随识别模型加载"
    }
    var statusTitle: String {
        ["connecting":"连接服务", "idle":"等待模型", "downloading":"下载模型", "loading":"加载模型", "warming":"模型预热", "ready":"准备就绪", "recording":"正在聆听", "finalizing":"处理尾句", "error":"需要处理"][state] ?? state
    }

    init(defaults: UserDefaults = .standard, integrateSystem: Bool = true,
         liveAllowLocalhost: Bool = false,
         liveClientFactory: @escaping () -> LiveTranslateClient = { LiveTranslateClient() },
         liveKeyReader: @escaping (String) throws -> String? = { try APIKeyStore.read(endpoint: $0) },
         liveSessionFactory: ((LiveTranslateProvider) -> any LiveTranslationSession)? = nil,
         hyModelStore: HyModelStore? = nil,
         runtimeVerified: @escaping () -> Bool = { HyRuntimeAvailability.isVerified },
         runtimeExecutable: @escaping () -> URL? = { HyRuntimeAvailability.executableURL },
         localSpeech: (any LocalSpeechOutputting)? = nil,
         replaySpeech: (any LocalSpeechOutputting)? = nil,
         sessionStore: SessionStore? = nil,
         errorLog: ErrorLogStore? = nil,
         screenCaptureAuthorized: @escaping () -> Bool = { CGPreflightScreenCaptureAccess() },
         requestMicrophoneAccess: @escaping (@escaping (Bool) -> Void) -> Void = { AVCaptureDevice.requestAccess(for: .audio, completionHandler: $0) }) {
        self.integrateSystem = integrateSystem
        self.screenCaptureAuthorizedCheck = screenCaptureAuthorized
        self.microphoneAccessRequester = requestMicrophoneAccess
        self.liveClientFactory = liveClientFactory; self.liveKeyReader = liveKeyReader
        self.liveSessionFactory = liveSessionFactory
        self.hyModelStore = hyModelStore ?? HyModelStore()
        self.runtimeVerified = runtimeVerified; self.runtimeExecutable = runtimeExecutable
        self.localSpeech = localSpeech ?? LocalSpeechOutput()
        self.replaySpeech = replaySpeech ?? LocalSpeechOutput()
        self.liveAllowLocalhost = liveAllowLocalhost
        liveDefaults = defaults
        // Tests (integrateSystem: false) never write the real log unless they pass a store.
        self.errorLog = errorLog ?? (integrateSystem ? ErrorLogStore.shared : nil)
        let restoredInput = AudioInputSource.restore(defaults: defaults)
        restoringAudioSource = true
        audioSource = restoredInput.source.rawValue
        audioFileURL = restoredInput.fileURL
        restoringAudioSource = false
        subtitleAutoShowOnSystemAudio = SubtitlePreferences.load(from: defaults).autoShowOnSystemAudio
        let persist = defaults.object(forKey: Self.persistSessionsKey) as? Bool ?? true
        let recordAudio = defaults.object(forKey: Self.saveAudioKey) as? Bool ?? true
        // Tests (integrateSystem: false) never touch the real sessions directory unless they pass a store.
        sessionLibrary = SessionLibrary(store: sessionStore ?? (integrateSystem ? SessionStore() : nil), persist: persist)
        persistSessions = persist
        saveAudio = recordAudio
        liveConfiguration = LiveTranslateConfiguration.load(defaults: defaults)
        liveProvider = liveConfiguration.provider
        liveProfile = liveConfiguration.profile; liveLanguage = liveConfiguration.language
        liveAudioOutput = liveConfiguration.audioOutput; liveVolume = liveConfiguration.volume
        livePlaybackTiming = liveConfiguration.playbackTiming
        hyObservation = self.hyModelStore.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        self.localSpeech.onPlayingChange = { [weak self] playing in
            guard let self, self.liveConfiguration.provider == .hyLocal else { return }
            self.livePlaying = playing
        }
        self.localSpeech.onFailure = { [weak self] message in self?.error = message; self?.recordAudioError(message); self?.stopLivePlayback() }
        self.replaySpeech.onFailure = { [weak self] message in self?.error = message; self?.recordAudioError(message); self?.stopReplay() }
        apiTranslations.onUpdate = { [weak self] id, text, done in
            guard let self else { return }
            // Negative unit IDs are reserved for frontend API translations.
            let part = done && text.isEmpty ? nil : TranslationPart(text: text, revision: 1, done: done)
            guard let index = self.rows[id], self.finalText.indices.contains(index) else {
                self.updateOrphanTranslation(id) { $0.translations[-1] = part }; return
            }
            self.finalText[index].translations[-1] = part
            self.translationTick += 1
        }
        apiTranslations.onError = { [weak self] message in self?.error = message }
        updateScreenCapturePermission()
        if integrateSystem { refreshDevices(); updatePermission(); updateHeadphoneStatus() }
        installActiveSession(nil)
        startSessionAudioRecoveryOnLaunch()
        capture.onFailure = { [weak self] message in DispatchQueue.main.async {
            guard let self, self.recording else { return }
            let formatted = self.audioSource == AudioInputSource.systemMix.rawValue ? "麦克风采集异常：\(message)" : message
            self.stop(); self.error = formatted; self.recordAudioError(formatted)
        } }
        capture.onPCM = { [weak self] pcm, rms in self?.audio(pcm, rms: rms) }
        if integrateSystem {
            sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in self?.stop() }
            activeObserver = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                self?.refreshAudioEnvironment()
            }
            registerShortcut()
        }
        launch()
    }

    deinit {
        if let sleepObserver { NSWorkspace.shared.notificationCenter.removeObserver(sleepObserver) }
        if let activeObserver { NotificationCenter.default.removeObserver(activeObserver) }
    }

    private func persistAudioSource() {
        guard !restoringAudioSource, let mode = AudioInputSource(rawValue: audioSource) else { return }
        AudioInputSource.save(source: mode, fileURL: audioFileURL, defaults: liveDefaults)
    }

    func setAudioSource(_ source: String) {
        guard !inputBusy, let mode = AudioInputSource(rawValue: source) else { return }
        if audioSource != mode.rawValue {
            audioSource = mode.rawValue
        }
        updateScreenCapturePermission()
        if integrateSystem {
            updatePermission()
            updateHeadphoneStatus()
        }
    }

    func refreshAudioEnvironment() {
        updateScreenCapturePermission()
        guard integrateSystem else { return }
        updatePermission()
        updateHeadphoneStatus()
        refreshDevices()
    }

    func setSubtitleMode(_ enabled: Bool) {
        subtitleMode = enabled
        if !enabled {
            subtitleClickThroughLocked = false
        }
        guard integrateSystem else { return }
        if enabled {
            if subtitleWindow == nil {
                subtitleWindow = SubtitleWindowController(model: self, defaults: liveDefaults) { [weak self] in
                    self?.subtitleMode = false
                    self?.subtitleClickThroughLocked = false
                    self?.subtitleWindow = nil
                }
            }
            subtitleWindow?.setClickThroughLocked(subtitleClickThroughLocked)
            subtitleWindow?.show()
        } else {
            subtitleWindow?.close()
            subtitleWindow = nil
        }
    }

    func setSubtitleClickThroughLocked(_ locked: Bool) {
        let effective = subtitleMode ? locked : false
        subtitleClickThroughLocked = effective
        subtitleWindow?.setClickThroughLocked(effective)
    }

    func setSubtitleAutoShowOnSystemAudio(_ enabled: Bool) {
        subtitleAutoShowOnSystemAudio = enabled
        var prefs = SubtitlePreferences.load(from: liveDefaults)
        prefs.autoShowOnSystemAudio = enabled
        prefs.save(to: liveDefaults)
        subtitleWindow?.syncAutoShowPreference(enabled)
    }

    func autoOpenSubtitleIfNeeded(for mode: AudioInputSource, continuingAfterProfileSwitch: Bool? = nil) {
        let suppressed = continuingAfterProfileSwitch ?? suppressAutoSubtitleForContinuation
        suppressAutoSubtitleForContinuation = false
        guard !suppressed, mode.usesSystemAudio, subtitleAutoShowOnSystemAudio, !subtitleMode else { return }
        setSubtitleMode(true)
    }

    func openMainWindow() {
        if integrateSystem {
            NSApp.activate(ignoringOtherApps: true)
            if let existing = NSApp.windows.first(where: { !($0 is NSPanel) && $0.canBecomeMain && ($0.isVisible || $0.isMiniaturized) }) {
                if existing.isMiniaturized { existing.deminiaturize(nil) }
                existing.makeKeyAndOrderFront(nil)
                return
            }
        }
        if let reopen = openMainWindowAction {
            reopen()
            return
        }
        if integrateSystem {
            NSApp.sendAction(#selector(NSResponder.newWindowForTab(_:)), to: nil, from: nil)
        }
    }

    func refreshDevices() {
        microphones = AudioCapture.microphones()
        updateHeadphoneStatus()
    }
    func updatePermission() {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: permission = "已允许"
        case .denied, .restricted: permission = "未允许"
        default: permission = "尚未请求"
        }
    }
    func updateScreenCapturePermission() {
        screenCaptureAuthorized = screenCaptureAuthorizedCheck()
    }
    func updateHeadphoneStatus() {
        headphonesConnected = integrateSystem ? AudioCapture.isHeadphonesLikelyConnected() : false
    }

    func launch() {
        shutdown()
        if liveEnabled {
            state = liveConfiguration.provider == .qwenCloud ? "ready" : "idle"
            detail = liveConfiguration.provider == .qwenCloud ? "LiveTranslate 已就绪"
                : !hyRuntimeVerified ? hyRuntimeUnavailableReason
                : hyModelStore.hasCachedFile ? "请加载 Hy-SimulMT 模型" : "请在 LiveTranslate 设置中下载 Hy-SimulMT 模型"
            error = ""
            return
        }
        generation = UUID()
        let currentGeneration = generation
        state = "connecting"; error = ""
        translatorSelectionLoaded = false
        let channel: BackendChannel
        do { channel = try LocalBackend.makeChannel() }
        catch { self.error = "无法创建本地配置目录"; state = "error"; recordEngineError(self.error); return }
        channel.onEvent = { [weak self] event in DispatchQueue.main.async {
            guard let self, self.generation == currentGeneration else { return }
            self.handle(event)
        } }
        channel.onFailure = { [weak self] message in DispatchQueue.main.async {
            guard let self, self.generation == currentGeneration else { return }
            self.stopInputs(); self.state = "error"; self.error = message
            self.recordEngineError(message)
        } }
        transport = channel
        command("hello")
    }

    func shutdown() {
        switchAfterDrain = nil; resumeFileFrame = 0; liveServiceSlow = false
        audioLock.lock(); accepting = false; let previousLiveSession = liveSession; liveSession = nil; audioLock.unlock()
        sessionAudioPlayer.stop()
        stopReplay()
        stopLivePlayback()
        asrTestClient?.cancel(); asrTestClient = nil; asrTesting = false
        streamAttempt = UUID()
        audioLock.lock(); let stream = streamClient; streamClient = nil; audioLock.unlock()
        stream?.cancel()
        liveAttempt = UUID()
        previousLiveSession?.cancel(); liveTesting = false
        hyLoadAttempt = UUID(); hyRuntime.unload(); hyRuntimeState = "idle"; hyRuntimeDetail = "本地模型未加载"
        if hyModelStore.state == "checking" { hyModelStore.cancel() }
        settleLiveRows()
        cancelLiveTranslations()
        generation = UUID()
        pendingStart = false
        audioLock.lock(); accepting = false; audioLock.unlock()
        stopInputs()
        transport?.close(); transport = nil
        endSessionSegment(synchronousMerge: true)
        cleanupSharedAudioTempDirectory()
    }

    private func command(_ name: String, extra: [String:Any] = [:]) {
        guard !liveEnabled else { return }
        var value: [String:Any] = ["command":name, "protocol_version":1, "request_id":UUID().uuidString, "session_id":session]
        value.merge(extra) { _, new in new }
        transport?.send(value)
    }

    var config: [String:Any] {
        ["schema_version":1, "model_id":modelID, "local_model_path":localPath,
         "revision":revision, "language":language, "preview_interval_ms":previewInterval,
         "endpoint_mode":endpointMode, "endpoint_silence_ms":silence, "max_segment_seconds":maxSegment,
         "provider":asrProvider, "api_base_url":asrAPIBaseURL, "api_model":asrAPIModel, "api_protocol":asrAPIProtocol]
    }
    func load(download: Bool = false) {
        guard !liveEnabled, !asrTesting else { return }
        error = ""; progress = 0
        if asrProvider == "api" {
            do {
                let base = try normalizedASREndpoint()
                guard !asrAPIModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw AIError.message("请填写支持音频转写的模型 ID")
                }
                asrAPIBaseURL = base
                asrAPIModel = asrAPIModel.trimmingCharacters(in: .whitespacesAndNewlines)
                let account = "asr:" + base
                let input = asrAPIKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
                if !input.isEmpty { try APIKeyStore.save(input, endpoint: account); asrAPIKeyInput = "" }
                guard let key = try APIKeyStore.read(endpoint: account), !key.isEmpty else {
                    throw AIError.message("请填写识别 API Key")
                }
                var extra: [String:Any] = ["config":config]
                if !streamingASR { extra["api_key"] = key }
                command("load", extra:extra)
            } catch { self.error = error.localizedDescription }
        } else { command(download ? "download" : "load", extra:["config":config]) }
    }
    var activeModelName: String {
        if liveEnabled { return liveConfiguration.modelName }
        if activeASRProvider == "api" { return "API · \(activeAPIModel)" }
        switch activeModelID {
        case Self.qwenID: return "Qwen3-ASR 1.7B"
        case Self.whisperID: return "Whisper Large v3 Turbo"
        default: return activeModelID.split(separator: "/").last.map(String.init) ?? activeModelID
        }
    }
    func selectPreset(_ id: String) {
        guard !busy else { return }
        preset = id
        if id != "custom" {
            modelID = id
            localPath = ""
            revision = ""
        }
    }
    func setASRProvider(_ provider: String) {
        guard !busy, !asrTesting, ["local", "api"].contains(provider) else { return }
        asrProvider = provider
    }
    func setASRAPIProtocol(_ value: String) {
        guard !inputBusy, ["openai", "qwen_realtime"].contains(value), value != asrAPIProtocol else { return }
        asrAPIProtocol = value; asrAPIKeyInput = ""; asrConnectionMessage = ""
        if value == "qwen_realtime" {
            asrAPIBaseURL = StreamingASRConfiguration.endpoint
            asrAPIModel = StreamingASRConfiguration.model
        } else { asrAPIBaseURL = "https://api.openai.com/v1"; asrAPIModel = "" }
    }
    private func normalizedASREndpoint() throws -> String {
        if streamingASR {
            asrAPIModel = StreamingASRConfiguration.model
            return StreamingASRConfiguration.endpoint
        }
        var base = asrAPIBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        if base.hasSuffix("/audio/transcriptions") { base.removeLast("/audio/transcriptions".count) }
        return try AIProfile.normalize(base)
    }
    func testASRConnection() {
        guard streamingASR, !liveEnabled, !inputBusy else { return }
        do {
            let base = try normalizedASREndpoint()
            let keyInput = asrAPIKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
            if !keyInput.isEmpty { try APIKeyStore.save(keyInput, endpoint:"asr:" + base); asrAPIKeyInput = "" }
            let key = try APIKeyStore.read(endpoint:"asr:" + base) ?? ""
            let client = StreamingASRClient()
            let finish = { [weak self, weak client] (message: String) in
                guard let self, let client, self.asrTestClient === client else { return }
                client.cancel(); self.asrTestClient = nil; self.asrTesting = false; self.asrConnectionMessage = message
            }
            // task-started proves key, model and parameters; the task is closed before any audio is sent.
            client.onReady = { finish("连接成功，识别任务已启动；测试未发送音频") }
            client.onEnd = { error in finish(error ?? "识别任务已结束") }
            asrTestClient = client; asrTesting = true; asrConnectionMessage = "正在连接并启动识别任务…"
            try client.connect(configuration: StreamingASRConfiguration(language:language, silenceMS:silence), key:key)
        } catch { asrTestClient = nil; asrTesting = false; asrConnectionMessage = error.localizedDescription }
    }
    func cancelDownload() { command("cancel_download") }

    var translationConfig: [String:Any] {
        ["schema_version":1, "enabled":translationEnabled, "target_language":translationTarget,
         "provider":translationProvider, "api_profile":translationAPIProfile,
         "model_id":translatorModelID, "revision":translatorRevision]
    }
    func setTranslation(enabled: Bool) {
        guard !liveEnabled else { return }
        guard !translatorBusy, enabled != translationEnabled else { return }
        error = ""
        translationEnabled = enabled
        if !enabled { cancelLiveTranslations() }
        command("translation_settings", extra: ["enabled": enabled])
    }
    private func cancelLiveTranslations() {
        apiTranslations.cancel()
        for index in finalText.indices {
            finalText[index].translations = finalText[index].translations.filter { $0.value.done }
        }
        for id in Array(orphanTranslations.keys) { updateOrphanTranslation(id) { $0.translations = $0.translations.filter { $0.value.done } } }
    }
    func setTranslationProvider(_ provider: String) {
        guard !liveEnabled else { return }
        guard !translatorBusy, ["local", "api"].contains(provider), provider != translationProvider else { return }
        cancelLiveTranslations()
        translationProvider = provider
        if provider == "api", translationAPIProfile.isEmpty {
            translationAPIProfile = AIProfiles.shared.selectedID
        }
        command("translation_settings", extra: ["provider":provider, "api_profile":translationAPIProfile])
    }
    func setTranslationAPIProfile(_ id: String) {
        guard !liveEnabled else { return }
        translationAPIProfile = id
        command("translation_settings", extra: ["api_profile":id])
    }
    private func translateFinal(id: String, text: String) {
        guard !liveEnabled, translationEnabled, translationProvider == "api" else { return }
        do {
            guard let profile = AIProfiles.shared.profiles.first(where: { $0.id == translationAPIProfile }) else {
                throw AIError.message("请在设置 → AI 服务中保存配置，并在翻译设置中选择该服务")
            }
            guard let key = try APIKeyStore.read(endpoint: profile.baseURL), !key.isEmpty else {
                throw AIError.message("请在设置 → AI 服务中保存该服务的 API Key")
            }
            apiTranslations.enqueue(.init(id:id, text:text, target:translationTarget, config:profile.configuration, key:key))
        } catch { self.error = "API 翻译未启动：\(error.localizedDescription)。原文仍保留。" }
    }
    func setTranslationTarget(_ target: String) {
        guard !liveEnabled else { return }
        guard target != translationTarget else { return }
        translationTarget = target
        command("translation_settings", extra: ["target_language": target])
    }
    func loadTranslator(download: Bool = false) {
        guard !liveEnabled else { return }
        guard !translatorBusy else { return }
        error = ""; translatorProgress = 0
        command(download ? "download" : "load", extra: ["role":"translator", "translation":translationConfig])
    }
    func selectTranslatorPreset(_ id: String) {
        guard !translatorBusy else { return }
        translatorPreset = id
        if id != "custom" { translatorModelID = id; translatorRevision = "" }
    }
    func chooseFolder() {
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false
        if panel.runModal() == .OK { localPath = panel.url?.path ?? "" }
    }
    func showPermissionSettings() { NSWorkspace.shared.open(URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!) }
    func showScreenCapturePermissionSettings() { NSWorkspace.shared.open(URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!) }

    func toggle() { canStop ? stop() : start() }
    func chooseAudioFile() {
        guard !busy, !pendingStart else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK { audioFileURL = panel.url }
    }
    func start() { start(continuingAfterProfileSwitch: false) }

    private func start(continuingAfterProfileSwitch: Bool) {
        sessionAudioPlayer.stop()
        stopReplay()
        guard canStart, !pendingStart else {
            if state == "ready" { error = "识别服务设置已更改，请先点击「连接 / 切换」使其生效" }
            return
        }
        let mode = AudioInputSource(rawValue: audioSource) ?? .microphone
        if mode == .file, audioFileURL == nil { error = "请先选择音频文件"; return }
        if !continuingAfterProfileSwitch {
            resumeFileFrame = 0
            // An explicit "继续录制" starts recording in the displayed conversation.
            if let viewed = viewedSession { selectSession(viewed.id) }
        }
        suppressAutoSubtitleForContinuation = continuingAfterProfileSwitch
        error = ""; audioNotice = ""; pendingStart = true
        startAttempt = UUID()
        let attempt = startAttempt
        let proceed = { [weak self] in
            guard let self, self.pendingStart, self.startAttempt == attempt else { return }
            guard self.state == "ready" else { self.pendingStart = false; return }
            self.session = UUID().uuidString
            self.partial = ""; self.revisions.removeAll()
            if self.liveEnabled { self.connectLive(test: false); return }
            if self.streamingActive { self.connectStreaming(); return }
            self.command("start", extra: ["endpoint_mode": self.endpointMode, "endpoint_silence_ms": self.silence])
        }
        switch mode {
        case .microphone:
            microphoneAccessRequester { [weak self] granted in DispatchQueue.main.async {
                guard let self, self.pendingStart, self.startAttempt == attempt else { return }
                if self.integrateSystem { self.updatePermission() }
                guard granted else { self.pendingStart = false; self.error = "请在系统设置中允许麦克风访问"; self.recordAudioError(self.error); return }
                proceed()
            } }
        case .system:
            // Do not hard-block on CGPreflightScreenCaptureAccess(), which can return false
            // even when ScreenCaptureKit audio capture is authorized on macOS 14.2+/15+.
            // SCShareableContent / SCStream.startCapture() in beginCapture() is authoritative.
            updateScreenCapturePermission()
            proceed()
        case .systemMix:
            microphoneAccessRequester { [weak self] micGranted in DispatchQueue.main.async {
                guard let self, self.pendingStart, self.startAttempt == attempt else { return }
                if self.integrateSystem { self.updatePermission() }
                guard micGranted else {
                    self.pendingStart = false
                    self.error = "混音模式需要麦克风权限，请在系统设置 → 隐私与安全性 → 麦克风中允许声笺。"
                    self.recordAudioError(self.error)
                    return
                }
                self.updateScreenCapturePermission()
                proceed()
            } }
        case .file:
            proceed()
        }
    }

    /// The cloud task starts first; the backend session starts once audio can flow, and ends after the last final.
    private func connectStreaming() {
        let attempt = UUID(); streamAttempt = attempt
        let currentSession = session
        let configuration = StreamingASRConfiguration(language:language, silenceMS:silence)
        let client = StreamingASRClient()
        client.onReady = { [weak self] in
            guard let self, self.streamAttempt == attempt, self.session == currentSession, self.pendingStart else { return }
            self.command("start", extra: ["endpoint_silence_ms": self.silence])
        }
        client.onPartial = { [weak self] text in
            guard let self, self.streamAttempt == attempt, self.session == currentSession else { return }
            self.partial = text
        }
        client.onFinal = { [weak self] id, text, begin in
            guard let self, self.streamAttempt == attempt, self.session == currentSession else { return }
            self.command("asr_stream_final", extra: ["segment_id":id, "text":text, "start_sample":begin * 16])
        }
        client.onEnd = { [weak self] error in
            guard let self, self.streamAttempt == attempt else { return }
            self.streamAttempt = UUID()
            self.audioLock.lock(); self.accepting = false; self.streamClient = nil; self.audioLock.unlock()
            self.stopInputs(); self.level = 0
            if let error { self.error = error }
            if self.pendingStart { self.pendingStart = false; return }
            if self.session == currentSession, ["recording", "finalizing"].contains(self.state) {
                self.state = "finalizing"; self.command("stop")
            }
        }
        audioLock.lock(); streamClient = client; audioLock.unlock()
        do {
            try client.connect(configuration: configuration, key: try APIKeyStore.read(endpoint:StreamingASRConfiguration.keyAccount) ?? "")
            detail = "正在连接识别服务…"
        } catch {
            streamAttempt = UUID()
            audioLock.lock(); streamClient = nil; audioLock.unlock()
            pendingStart = false; self.error = error.localizedDescription
        }
    }

    private func beginCapture() {
        guard pendingStart else { command("stop"); return }
        pendingStart = false
        beginSessionSegment()
        startSessionAudioRecordingForOpenSegment()
        audioLock.lock(); sequence = 0; samples = 0; accepting = true; audioLock.unlock()
        let currentSession = session
        let mode = AudioInputSource(rawValue: audioSource) ?? .microphone
        capture.onFailure = { [weak self] message in DispatchQueue.main.async {
            guard let self, self.session == currentSession, self.recording else { return }
            let formatted = mode == .systemMix ? "麦克风采集异常：\(message)" : message
            self.stop(); self.error = formatted; self.recordAudioError(formatted)
        } }
        additionalInput.onEnd = { [weak self] in DispatchQueue.main.async {
            guard let self, self.session == currentSession, self.recording else { return }
            self.stop()
        } }
        additionalInput.onFailure = { [weak self] message in DispatchQueue.main.async {
            guard let self, self.session == currentSession, self.recording else { return }
            self.stop(); self.error = message; self.recordAudioError(message)
        } }
        do {
            switch mode {
            case .file:
                guard let url = audioFileURL else { throw AIError.message("请先选择音频文件") }
                additionalInput.onPCM = { [weak self] pcm, rms in self?.audio(pcm, rms: rms) }
                try additionalInput.startFile(url, atFrame: resumeFileFrame)
                resumeFileFrame = 0
            case .system:
                additionalInput.onPCM = { [weak self] pcm, rms in self?.audio(pcm, rms: rms) }
                Task { @MainActor [weak self] in
                    guard let self, self.session == currentSession, self.recording else { return }
                    do {
                        try await self.additionalInput.startSystem()
                        guard self.session == currentSession, self.recording else { return }
                        self.screenCaptureAuthorized = true
                        self.autoOpenSubtitleIfNeeded(for: .system)
                    } catch {
                        guard self.session == currentSession, self.recording else { return }
                        self.updateScreenCapturePermission()
                        self.stop()
                        self.error = "无法采集系统声音：\(error.localizedDescription)。请在系统设置 → 隐私与安全性中允许声笺录制屏幕与系统音频；如刚开启权限，请重启声笺后重试。"
                        self.recordAudioError(self.error, detail: Self.errorSummary(error))
                    }
                }
            case .systemMix:
                audioMixer.onPCM = { [weak self] pcm, rms in self?.audio(pcm, rms: rms) }
                capture.onPCM = { [weak self] pcm, _ in self?.audioMixer.append(pcm, to: .microphone) }
                additionalInput.onPCM = { [weak self] pcm, _ in self?.audioMixer.append(pcm, to: .system) }
                audioMixer.start()
                do {
                    try capture.start(device: device)
                } catch {
                    stop()
                    self.error = "麦克风采集异常：\(error.localizedDescription)"
                    recordAudioError(self.error, detail: Self.errorSummary(error))
                    return
                }
                Task { @MainActor [weak self] in
                    guard let self, self.session == currentSession, self.recording else { return }
                    do {
                        try await self.additionalInput.startSystem()
                        guard self.session == currentSession, self.recording else { return }
                        self.screenCaptureAuthorized = true
                        self.autoOpenSubtitleIfNeeded(for: .systemMix)
                    } catch {
                        guard self.session == currentSession, self.recording else { return }
                        self.updateScreenCapturePermission()
                        self.stop()
                        self.error = "系统声音采集异常：\(error.localizedDescription)。请在系统设置 → 隐私与安全性中允许声笺录制屏幕与系统音频；如刚开启权限，请重启声笺后重试。"
                        self.recordAudioError(self.error, detail: Self.errorSummary(error))
                    }
                }
            case .microphone:
                capture.onPCM = { [weak self] pcm, rms in self?.audio(pcm, rms: rms) }
                try capture.start(device: device)
            }
        } catch { stop(); self.error = error.localizedDescription; recordAudioError(self.error, detail: Self.errorSummary(error)) }
    }

    private func stopInputs() {
        capture.stop()
        let frame = additionalInput.stop()
        audioMixer.stop()
        if switchAfterDrain != nil, audioSource == "file" { resumeFileFrame = frame }
    }

    private func audio(_ pcm: Data, rms: Float) {
        audioLock.lock()
        guard accepting else { audioLock.unlock(); return }
        let audioSession = session
        // Fork at capture, including the last frame if downstream backpressure stops ASR.
        sessionAudioRecorder?.append(pcm)
        let sent = liveEnabled ? (liveSession?.append(pcm) ?? false)
            : streamClient.map { $0.append(pcm) } ?? (transport?.audio(pcm, session: session, sequence: sequence, start: samples) ?? false)
        if sent { sequence += 1; samples += pcm.count / 2 }
        else { accepting = false }
        audioLock.unlock()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.session == audioSession, self.recording else { return }
            self.level = min(1, rms * 8)
            if !sent { self.stop(); self.error = "音频传输积压，已停止采集并处理已排队音频；最后一个未发送音频块未能保留。"; self.recordAudioError(self.error) }
        }
    }

    func stop() {
        startAttempt = UUID()
        pendingStart = false
        suppressAutoSubtitleForContinuation = false
        stopInputs()
        audioLock.lock(); accepting = false; audioLock.unlock()
        level = 0
        if liveEnabled {
            if state == "recording" { state = "finalizing"; liveSession?.finish() }
            else if state == "connecting" {
                liveAttempt = UUID()
                audioLock.lock(); let previousLiveSession = liveSession; liveSession = nil; audioLock.unlock()
                previousLiveSession?.cancel(); state = "ready"
            }
        } else if let client = streamClient {
            if state == "recording" { state = "finalizing"; detail = "正在等待尾句识别结果…"; client.finish() }
            else {
                streamAttempt = UUID(); client.cancel()
                audioLock.lock(); streamClient = nil; audioLock.unlock()
            }
        } else if state == "recording" { state = "finalizing"; command("stop") }
    }

    private func handle(_ event: [String:Any]) {
        guard !liveEnabled else { return }
        switch event["type"] as? String {
        case "config":
            guard let c = event["config"] as? [String:Any] else { return }
            asrProvider = c["provider"] as? String ?? "local"
            asrAPIProtocol = c["api_protocol"] as? String ?? "openai"
            activeAPIProtocol = asrAPIProtocol
            activeASRProvider = asrProvider
            asrAPIBaseURL = c["api_base_url"] as? String ?? "https://api.openai.com/v1"
            if asrAPIBaseURL.isEmpty { asrAPIBaseURL = "https://api.openai.com/v1" }
            asrAPIModel = c["api_model"] as? String ?? ""
            activeAPIBaseURL = asrAPIBaseURL
            activeAPIModel = asrAPIModel
            modelID = c["model_id"] as? String ?? modelID
            activeModelID = modelID
            localPath = c["local_model_path"] as? String ?? ""
            revision = c["revision"] as? String ?? ""
            preset = localPath.isEmpty && [Self.qwenID, Self.whisperID].contains(modelID) ? modelID : "custom"
            language = c["language"] as? String ?? "auto"
            previewInterval = c["preview_interval_ms"] as? Int ?? 1200
            endpointMode = c["endpoint_mode"] as? String ?? "smart"
            silence = c["endpoint_silence_ms"] as? Int ?? 1000
            maxSegment = c["max_segment_seconds"] as? Int ?? 18
            migrateLegacyStreamingConfig()
        case "status":
            let next = event["state"] as? String ?? "idle"
            if next != "recording", recording {
                stopInputs(); level = 0
                streamAttempt = UUID()
                audioLock.lock(); accepting = false; let stream = streamClient; streamClient = nil; audioLock.unlock()
                stream?.cancel()
            }
            state = next; detail = event["detail"] as? String ?? ""
            if next == "recording" { beginCapture() }
            if next == "ready" { partial = "" }
        case "partial", "final":
            guard event["session_id"] as? String == session,
                  let segment = event["segment_id"] as? Int, let rev = event["revision"] as? Int else { return }
            let id = "\(session):\(segment)"
            guard !seen.contains(id), rev > (revisions[segment] ?? 0) else { return }
            revisions[segment] = rev
            let text = event["text"] as? String ?? ""
            if event["type"] as? String == "final" {
                seen.insert(id)
                if !text.isEmpty {
                    let index = segmentForRecording()
                    let languages = rowLanguages(for: index, backendTarget: event["translation_target"] as? String)
                    rows[id] = finalText.count
                    finalText.append(Transcript(id:id, text:text, seconds:Double(event["start_sample"] as? Int ?? 0) / 16000,
                                                segment:index, languages:languages))
                    translateFinal(id: id, text: text)
                }
                partial = ""
            } else { partial = text }
        case "translation":
            guard translationProvider == "local", translationEnabled else { return }
            // Translations may finish after a new recording or conversation session starts; they still belong to their original rows.
            guard let sessionID = event["session_id"] as? String, let segment = event["segment_id"] as? Int,
                  let unit = event["unit_id"] as? Int, let rev = event["revision"] as? Int else { return }
            let id = "\(sessionID):\(segment)"
            let text = event["text"] as? String ?? ""
            let done = event["done"] as? Bool ?? false
            let part = done && text.isEmpty ? nil : TranslationPart(text: text, revision: rev, done: done)
            guard let index = rows[id], finalText.indices.contains(index) else {
                updateOrphanTranslation(id) { if rev > ($0.translations[unit]?.revision ?? -1) { $0.translations[unit] = part } }
                return
            }
            guard rev > (finalText[index].translations[unit]?.revision ?? -1) else { return }
            finalText[index].translations[unit] = part
            if index == finalText.count - 1 { translationTick += 1 }
        case "translator":
            let previous = translatorState
            translatorState = event["state"] as? String ?? "idle"
            translatorDetail = event["detail"] as? String ?? ""
            activeTranslatorID = event["active_model"] as? String ?? ""
            guard let c = event["config"] as? [String:Any] else { return }
            translationProvider = c["provider"] as? String ?? "local"
            translationAPIProfile = c["api_profile"] as? String ?? ""
            translationEnabled = c["enabled"] as? Bool ?? false
            translationTarget = c["target_language"] as? String ?? "简体中文"
            // Keep an unsaved model choice in Settings until a load commits one.
            if !translatorSelectionLoaded || (translatorState == "ready" && previous != "ready") {
                translatorSelectionLoaded = true
                translatorModelID = c["model_id"] as? String ?? Self.translatorQwenID
                translatorRevision = c["revision"] as? String ?? ""
                translatorPreset = [Self.translatorQwenID, Self.translatorHunyuanID].contains(translatorModelID) ? translatorModelID : "custom"
            }
        case "progress":
            let completed = event["completed"] as? Double ?? 0, total = event["total"] as? Double ?? 1
            let value = total > 0 ? min(1, completed / total) : 0, label = event["detail"] as? String ?? ""
            if event["role"] as? String == "translator" { translatorProgress = value; translatorProgressLabel = label }
            else { progress = value; progressLabel = label }
        case "error":
            error = event["message"] as? String ?? "未知错误"
            recordEngineError(error)
        default: break
        }
    }
    /// Streaming ASR uses a fixed endpoint and model. Configs saved with another address or model
    /// (e.g. the former Qwen-Audio realtime chat endpoint) are rewritten, carrying their saved key over.
    private func migrateLegacyStreamingConfig() {
        let old = asrAPIBaseURL
        guard asrProvider == "api", asrAPIProtocol == "qwen_realtime",
              old != StreamingASRConfiguration.endpoint || asrAPIModel != StreamingASRConfiguration.model else { return }
        asrAPIBaseURL = StreamingASRConfiguration.endpoint
        asrAPIModel = StreamingASRConfiguration.model
        let account = StreamingASRConfiguration.keyAccount
        if let key = try? APIKeyStore.read(endpoint:"asr:" + old), !key.isEmpty, (try? APIKeyStore.read(endpoint:account)) == nil {
            try? APIKeyStore.save(key, endpoint:account)
        }
        asrConnectionMessage = "已切换为固定流式识别模型 \(StreamingASRConfiguration.model)，正在应用新设置…"
        load()
    }
    /// Copies the transcript on screen (the active session, or the one opened read-only).
    func copyText() { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(Self.plainText(displayedTranscripts), forType: .string) }
    /// Starts an empty conversation session; the previous one stays in the session list.
    func clear() { guard !busy else { return }; newSession() }

    func registerShortcut() {
        if let hotKey { UnregisterEventHotKey(hotKey); self.hotKey = nil }
        if hotHandler == nil {
            var types = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)), EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))]
            InstallEventHandler(GetApplicationEventTarget(), { _, event, pointer in
                guard let pointer, let event else { return OSStatus(eventNotHandledErr) }
                let model = Unmanaged<AppModel>.fromOpaque(pointer).takeUnretainedValue()
                if GetEventKind(event) == UInt32(kEventHotKeyPressed) {
                    if model.holdToTalk { model.start() } else { model.toggle() }
                } else if model.holdToTalk { model.stop() }
                return noErr
            }, 2, &types, Unmanaged.passUnretained(self).toOpaque(), &hotHandler)
        }
        let code = shortcutKey == "R" ? kVK_ANSI_R : shortcutKey == "D" ? kVK_ANSI_D : kVK_Space
        let result = RegisterEventHotKey(UInt32(code), UInt32(controlKey | optionKey), EventHotKeyID(signature: 0x4C415352, id: 1), GetApplicationEventTarget(), 0, &hotKey)
        if result != noErr { error = "快捷键已被占用，请更换按键" }
    }
}


extension AppModel {
    private func liveDraft(enabled: Bool? = nil) throws -> LiveTranslateConfiguration {
        var next = liveConfiguration
        next.enabled = enabled ?? liveEnabled
        next.provider = liveProvider
        if liveProvider == .qwenCloud { next.catalog.use(liveProfile) }
        next.language = liveLanguage
        next.audioOutput = liveAudioOutput
        next.volume = liveVolume
        next.playbackTiming = livePlaybackTiming
        if next.enabled && next.provider == .hyLocal && !hyRuntimeVerified {
            throw AIError.message(hyRuntimeUnavailableReason)
        }
        return try next.normalized(allowLocalhost: liveAllowLocalhost)
    }

    func hasLiveKey(for profile: LiveServiceProfile) -> Bool {
        var candidate = liveConfiguration
        candidate.provider = .qwenCloud
        candidate.catalog.use(profile)
        let account: String
        if let normalized = try? candidate.normalized(allowLocalhost: liveAllowLocalhost) {
            account = normalized.keyAccount
        } else {
            account = candidate.keyAccount
        }
        return !((try? liveKeyReader(account)) ?? "").isEmpty
    }

    var configuredAlternativeLiveProfiles: [LiveServiceProfile] {
        liveConfiguration.catalog.profiles.filter { profile in
            profile.id != liveConfiguration.profile.id && hasLiveKey(for: profile)
        }
    }

    func switchRecordingProfile(_ profile: LiveServiceProfile) {
        guard recording, liveServiceSlow, liveConfiguration.provider == .qwenCloud,
              liveConfiguration.catalog.profiles.contains(profile), profile.id != liveConfiguration.profile.id else { return }
        do {
            var candidate = liveConfiguration
            candidate.catalog.use(profile)
            candidate = try candidate.normalized(allowLocalhost: liveAllowLocalhost)
            guard try !(liveKeyReader(candidate.keyAccount) ?? "").isEmpty else {
                error = "请先保存「\(profile.name)」对应的密钥"; return
            }
            switchAfterDrain = profile
            stop()
        } catch { self.error = error.localizedDescription }
    }

    func selectLiveProfile(_ id: String) {
        guard !liveSettingsBusy, let profile = liveConfiguration.catalog.profiles.first(where: { $0.id == id }) else { return }
        do {
            var next = liveConfiguration
            next.catalog.use(profile)
            try next.save(defaults: liveDefaults, allowLocalhost: liveAllowLocalhost)
            liveConfiguration = next
            liveProfile = next.profile
            liveKeyInput = ""
            liveMessage = "已切换到「\(next.profile.name)」"
        } catch { liveMessage = error.localizedDescription }
    }

    func resetLiveProfileToDefault() {
        guard !liveSettingsBusy else { return }
        do {
            var next = liveConfiguration
            next.catalog.resetToDefault(id: liveProfile.id)
            try next.save(defaults: liveDefaults, allowLocalhost: liveAllowLocalhost)
            liveConfiguration = next
            liveProfile = next.profile
            liveKeyInput = ""
            liveKeyRevision &+= 1
            liveMessage = "已恢复当前服务的默认参数"
        } catch { liveMessage = error.localizedDescription }
    }

    @discardableResult
    func saveLiveSettings(enabled: Bool? = nil) -> Bool {
        guard !liveSettingsBusy else { return false }
        do {
            let next = try liveDraft(enabled: enabled)
            let key = liveKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
            if next.provider == .qwenCloud, !key.isEmpty { try APIKeyStore.save(key, endpoint: next.keyAccount) }
            try next.save(defaults: liveDefaults, allowLocalhost: liveAllowLocalhost)
            let changedMode = next.enabled != liveEnabled || next.provider != liveConfiguration.provider
            if changedMode { shutdown() }
            liveConfiguration = next; liveProfile = next.profile; liveLanguage = next.language; liveKeyInput = ""
            liveKeyRevision &+= 1
            liveMessage = next.provider == .hyLocal ? "本地设置已保存，下次会话生效" : (key.isEmpty ? "设置已保存；保留此地址已有的密钥" : "设置已保存；专用 API Key 已保存到本机")
            if changedMode { launch(); loadChosenHyModel() }
            return true
        } catch { liveMessage = error.localizedDescription; return false }
    }
    func setLiveEnabled(_ enabled: Bool) {
        guard !liveSettingsBusy, enabled != liveEnabled else { return }
        if enabled && liveProvider == .hyLocal && !hyRuntimeVerified {
            liveMessage = hyRuntimeUnavailableReason
            return
        }
        if enabled { _ = saveLiveSettings(enabled: true) }
        else {
            // Leaving the mode must work even if its settings editor contains an invalid draft.
            do {
                var next = liveConfiguration; next.enabled = false; try next.save(defaults: liveDefaults, allowLocalhost: liveAllowLocalhost)
                shutdown(); liveConfiguration = next; launch()
            } catch { liveMessage = error.localizedDescription }
        }
    }
    func setLiveProvider(_ provider: LiveTranslateProvider) {
        guard !liveSettingsBusy, provider != liveProvider else { return }
        guard provider != .hyLocal || hyRuntimeVerified else {
            liveMessage = hyRuntimeUnavailableReason
            return
        }
        do {
            // A provider switch restores its saved choices. Unsaved drafts (including a broken
            // cloud address) must not block leaving a provider or silently change its saved state.
            let next = liveConfiguration.selecting(provider)
            try next.save(defaults: liveDefaults, allowLocalhost: liveAllowLocalhost)
            shutdown(); liveConfiguration = next; liveProvider = provider
            liveProfile = next.profile; liveLanguage = next.language; liveAudioOutput = next.audioOutput
            liveVolume = next.volume; livePlaybackTiming = next.playbackTiming; liveKeyInput = ""
            liveMessage = "已切换翻译方式，并恢复该方式已保存的设置"
            launch(); loadChosenHyModel()
        } catch { liveMessage = error.localizedDescription }
    }
    /// Turning the switches on is the request to use the model. A plain app launch stays idle, like
    /// the other local models: 23 GB of memory should not be taken just because the app opened.
    private func loadChosenHyModel() {
        if canLoadHyModel, !hyMemoryIsLow, hyModelStore.hasCachedFile { loadHyModel() }
    }
    func downloadHyModel() {
        guard !liveSettingsBusy, hyRuntimeVerified else { liveMessage = hyRuntimeUnavailableReason; return }
        hyModelStore.download()
    }
    func loadHyModel() {
        guard !liveSettingsBusy, liveEnabled, liveConfiguration.provider == .hyLocal,
              hyRuntimeState != "loading", hyModelStore.state != "downloading" else { return }
        guard hyRuntimeVerified, let executable = runtimeExecutable() else {
            liveMessage = hyRuntimeUnavailableReason; return
        }
        let attempt = UUID(); hyLoadAttempt = attempt
        hyRuntimeState = "loading"; hyRuntimeDetail = "正在校验并加载本地 Hy-SimulMT…"
        state = "loading"; error = ""
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.hyModelStore.refresh()
            guard self.hyLoadAttempt == attempt, self.liveEnabled, self.liveConfiguration.provider == .hyLocal else { return }
            guard let path = self.hyModelStore.modelPath else {
                self.hyRuntimeState = "error"; self.hyRuntimeDetail = self.hyModelStore.detail
                self.state = "idle"; self.detail = self.hyModelStore.detail; return
            }
            self.hyRuntime.onLoaded = { [weak self] in
                guard let self, self.hyLoadAttempt == attempt else { return }
                self.hyRuntimeState = "ready"; self.hyRuntimeDetail = "Hy-SimulMT 已加载，可开始中英实时翻译"
                self.state = "ready"; self.detail = self.hyRuntimeDetail
            }
            self.hyRuntime.onLoadFailure = { [weak self] message in
                guard let self, self.hyLoadAttempt == attempt else { return }
                self.hyRuntimeState = "error"; self.hyRuntimeDetail = message
                self.state = "error"; self.error = message
                self.recordEngineError(message, protocolID: "hy-simulmt")
            }
            do { try self.hyRuntime.load(executableURL: executable, modelURL: URL(fileURLWithPath: path)) }
            catch {
                self.hyRuntimeState = "error"; self.hyRuntimeDetail = error.localizedDescription
                self.state = "error"; self.error = error.localizedDescription
                self.recordEngineError(error.localizedDescription, protocolID: "hy-simulmt")
            }
        }
    }
    func unloadHyModel() {
        guard !liveSettingsBusy else { return }
        hyLoadAttempt = UUID(); hyRuntime.unload()
        if hyModelStore.state == "checking" { hyModelStore.cancel() }
        hyRuntimeState = "idle"; hyRuntimeDetail = "本地模型已卸载"
        if liveEnabled && liveConfiguration.provider == .hyLocal { state = "idle"; detail = hyRuntimeDetail }
    }
    func testLiveConnection() {
        guard !inputBusy, !liveSettingsBusy else { return }
        if liveConfiguration.provider == .hyLocal && (!hyRuntimeVerified || hyRuntimeState != "ready") {
            liveMessage = hyRuntimeVerified ? "请先加载本地 Hy-SimulMT 模型" : hyRuntimeUnavailableReason
            return
        }
        do {
            let draft = try liveDraft()
            connectLive(test: true, configuration: draft, draftKey: liveKeyInput.trimmingCharacters(in: .whitespacesAndNewlines))
        } catch {
            liveMessage = error.localizedDescription
            recordLiveError("test_connection", configuration: liveConfiguration, message: liveMessage,
                            detail: "draft rejected", draftKey: liveKeyInput)
        }
    }
    private func connectLive(test: Bool, configuration draft: LiveTranslateConfiguration? = nil, draftKey: String = "") {
        let attempt = UUID(); liveAttempt = attempt
        let currentSession = test ? UUID().uuidString : session
        // A text-only provider (Soniox) keeps the saved speech preference for the other services but plays nothing.
        let configuration = (draft ?? liveConfiguration).withProviderCapabilities()
        let client: any LiveTranslationSession
        if let factory = liveSessionFactory { client = factory(configuration.provider) }
        else if configuration.provider == .qwenCloud {
            do { client = try configuration.profile.makeSession(clientFactory: liveClientFactory, allowLocalhost: liveAllowLocalhost) }
            catch {
                pendingStart = false; liveMessage = error.localizedDescription
                if !test { self.error = liveMessage }
                recordLiveError(test ? "test_connection" : "session_error", configuration: configuration, message: liveMessage, draftKey: draftKey)
                return
            }
        }
        else { client = hyRuntime }
        audioLock.lock(); liveSession = client; audioLock.unlock()
        liveTesting = test
        if !test {
            liveServiceSlow = false
            liveAudioPlayer.stop(); localSpeech.stop(); livePlaying = false; liveAudioMuted = false
            liveRowRevisions.removeAll(); liveRowRanges.removeAll(); liveUntranslatedRanges.removeAll(); livePlaybackSession = UUID()
            liveSentenceRows = LiveSentenceRows()
            state = "connecting"; detail = configuration.provider == .hyLocal ? "正在启动本地翻译会话…" : "正在连接 LiveTranslate…"
        }
        liveMessage = configuration.provider == .hyLocal ? "正在确认本地会话…" : "正在连接并确认会话配置…"
        var reachedReady = false
        client.onReady = { [weak self, weak client] in
            guard let self, self.liveAttempt == attempt, let client, self.liveSession === client else { return }
            reachedReady = true
            if test { client.finish() }
            else {
                guard self.pendingStart else { client.cancel(); return }
                if configuration.provider == .hyLocal {
                    self.localSpeech.start(session: currentSession, language: configuration.language,
                        volume: Double(configuration.volume), timing: configuration.playbackTiming, enabled: configuration.audioOutput)
                } else if configuration.audioOutput {
                    self.liveAudioPlayer.onFailure = { [weak self] message in self?.error = message; self?.recordAudioError(message); self?.stopLivePlayback() }
                    do { try self.liveAudioPlayer.start(volume: configuration.volume) }
                    catch {
                        self.error = "无法播放译音，请检查系统声音输出；字幕继续更新"; self.liveAudioMuted = true
                        self.recordAudioError(self.error, detail: Self.errorSummary(error))
                    }
                }
                self.state = "recording"; self.beginCapture()
            }
        }
        client.onEvent = { [weak self] event in
            guard let self, !test, self.liveAttempt == attempt, self.session == currentSession else { return }
            switch event {
            case .update(let update):
                let placed: LiveSentenceRows.Placement
                if configuration.provider == .hyLocal {
                    guard update.revision > (self.liveRowRevisions[update.segmentID] ?? -1) else { return }
                    placed = self.liveSentenceRows.place(update)
                } else {
                    placed = .init(row: update.segmentID, source: update.source ?? "", translation: update.translation,
                                   startSample: update.startSample, endSample: update.endSample)
                }
                guard self.publishLiveUpdate(update, placed: placed) else { return }
                if configuration.provider == .hyLocal {
                    if configuration.audioOutput && update.committed && update.translationDone && !placed.translation.isEmpty {
                        self.replayCache.insert(.speech(text: placed.translation, language: configuration.language),
                            for: "\(currentSession):live:\(placed.row)")
                        self.replayRevision = self.replayCache.revision
                    }
                    if !self.liveAudioMuted {
                        self.localSpeech.consume(session: currentSession, itemID: update.segmentID,
                            text: update.translation, committed: update.committed, final: update.translationDone)
                    }
                }
            case .audio(let pcm):
                guard configuration.audioOutput, !self.liveAudioMuted else { return }
                do { try self.liveAudioPlayer.append(pcm); self.livePlaying = true }
                catch { self.error = error.localizedDescription; self.recordAudioError(self.error); self.stopLivePlayback() }
            case .slowService(let slow):
                self.liveServiceSlow = slow
            case .audioPending:
                if configuration.audioOutput && !self.liveAudioMuted { self.livePlaying = true }
            case .replayClip(let segmentID, let pcm):
                self.replayCache.insert(.pcm(pcm), for: "\(currentSession):live:\(segmentID)")
                self.replayRevision = self.replayCache.revision
            case .playbackWarning(let message):
                guard !self.liveAudioMuted else { return }
                self.error = message; self.recordAudioError(message); self.stopLivePlayback()
            case .untranslatedAudio(let start, let end):
                self.liveUntranslatedRanges.append((start, end))
                self.error = String(format: "%.1f–%.1f 秒的音频未能完整翻译，已有文字已保留", Double(start) / 16000, Double(end) / 16000)
                for (segmentID, range) in self.liveRowRanges where range.0 < end && range.1 > start {
                    if let index = self.rows["\(currentSession):live:\(segmentID)"] { self.finalText[index].incomplete = true }
                }
                self.translationTick += 1
            }
        }
        client.onEnd = { [weak self, weak client] message in
            guard let self, self.liveAttempt == attempt else { return }
            self.liveAttempt = UUID()
            if let message, self.switchAfterDrain == nil {
                let category = test ? "test_connection" : reachedReady ? "session_interrupted" : "session_error"
                self.recordLiveError(category, configuration: configuration, message: message,
                                     diagnostics: client?.endDiagnostics ?? .init(), draftKey: draftKey)
            }
            self.audioLock.lock(); self.accepting = false; self.liveSession = nil; self.audioLock.unlock()
            self.liveTesting = false
            if !test {
                self.stopInputs(); self.pendingStart = false; self.level = 0
                self.settleLiveRows()
                self.liveServiceSlow = false
                if let replacement = self.switchAfterDrain {
                    self.switchAfterDrain = nil
                    self.stopLivePlayback()
                    self.state = "ready"
                    self.selectLiveProfile(replacement.id)
                    if self.liveConfiguration.profile.id == replacement.id { self.start(continuingAfterProfileSwitch: true) }
                    else { self.resumeFileFrame = 0 }
                    return
                }
                if let message { self.error = message }
                // Local speech can hold an unfinished phrase without playing yet. A successful
                // session must flush that tail; cancellation and failures must only discard it.
                if message == nil && !self.liveAudioMuted && (self.livePlaying || configuration.provider == .hyLocal) {
                    self.state = "finalizing"; self.detail = "正在播放最后一段译音…"
                    let playback = self.livePlaybackSession
                    let drained: () -> Void = { [weak self] in
                        guard let self, self.livePlaybackSession == playback else { return }
                        self.livePlaying = false; self.state = "ready"
                    }
                    if configuration.provider == .hyLocal { self.localSpeech.finish(completion: drained) }
                    else { self.liveAudioPlayer.finish(drained) }
                } else { self.stopLivePlayback(); self.state = "ready" }
            }
            let testPassed = configuration.provider == .hyLocal ? "本地会话正常，模型已就绪" : "连接成功，已确认所选输出方式与目标语言"
            self.liveMessage = message ?? (test ? testPassed : "本次会话已结束")
        }
        do {
            let key = configuration.provider == .qwenCloud ? (draftKey.isEmpty ? (try liveKeyReader(configuration.keyAccount) ?? "") : draftKey) : ""
            try client.start(configuration: configuration, key: key, sessionID: currentSession)
        } catch {
            client.cancel()
            audioLock.lock(); accepting = false; liveSession = nil; audioLock.unlock()
            liveTesting = false; pendingStart = false
            liveMessage = error.localizedDescription
            if !test { state = "ready"; self.error = error.localizedDescription }
            recordLiveError(test ? "test_connection" : "session_error", configuration: configuration, message: liveMessage,
                            detail: Self.errorSummary(error), draftKey: draftKey)
        }
    }
    func canReplay(_ transcript: Transcript) -> Bool {
        transcript.sourceDone && !transcript.incomplete && !transcript.translating && replayCache.content(for: transcript.id) != nil
    }
    func replay(_ transcript: Transcript) {
        if replayingTranscriptID == transcript.id { stopReplay(); return }
        guard canReplay(transcript), let content = replayCache.content(for: transcript.id) else { return }
        sessionAudioPlayer.pause()
        stopReplay(); stopLivePlayback()
        let attempt = UUID(); replayAttempt = attempt
        let complete: () -> Void = { [weak self] in
            guard let self, self.replayAttempt == attempt else { return }
            self.replayingTranscriptID = nil
        }
        replayingTranscriptID = transcript.id
        switch content {
        case .speech(let text, let language):
            replaySpeech.replay(text: text, language: language, volume: Double(liveConfiguration.volume), completion: complete)
        case .pcm(let pcm):
            replayPlayer.onFailure = { [weak self] message in
                guard let self, self.replayAttempt == attempt else { return }
                self.error = message; self.stopReplay()
            }
            do {
                try replayPlayer.start(volume: liveConfiguration.volume)
                try replayPlayer.append(pcm); replayPlayer.finish(complete)
            } catch { self.error = "无法重播译音，请检查系统声音输出"; stopReplay() }
        }
    }
    func stopReplay() {
        replayAttempt = UUID(); replayPlayer.stop(); replaySpeech.stop(); replayingTranscriptID = nil
    }
    func stopLivePlayback() {
        livePlaybackSession = UUID(); liveAudioMuted = true
        liveSession?.stopAutomaticPlayback()
        liveAudioPlayer.stop(); localSpeech.stop(); livePlaying = false
        if liveEnabled && state == "finalizing" && liveSession == nil { state = "ready" }
    }
    @discardableResult
    private func publishLiveUpdate(_ update: LiveTranslationUpdate, placed: LiveSentenceRows.Placement) -> Bool {
        guard update.revision > (liveRowRevisions[update.segmentID] ?? -1) else { return false }
        liveRowRevisions[update.segmentID] = update.revision
        liveRowRanges[placed.row] = (placed.startSample, placed.endSample)
        guard !placed.source.isEmpty || !placed.translation.isEmpty else { return true }
        let id = "\(session):live:\(placed.row)"
        let index: Int
        let added = rows[id] == nil
        if let existing = rows[id] { index = existing }
        else {
            index = finalText.count; rows[id] = index
            finalText.append(Transcript(id: id, text: "", seconds: Double(placed.startSample) / 16000, segment: segmentForRecording(),
                                        languages: .init(target: liveConfiguration.language)))
        }
        var row = finalText[index]
        let moved = row.seconds != Double(placed.startSample) / 16000
        row.text = placed.source; row.seconds = Double(placed.startSample) / 16000
        row.sourceDone = update.source == nil || update.sourceDone
        row.incomplete = update.incomplete || liveUntranslatedRanges.contains { placed.startSample < $0.1 && placed.endSample > $0.0 }
        row.translations[-2] = TranslationPart(text: placed.translation, revision: update.revision, done: update.translationDone)
        finalText[index] = row
        // Updates arrive once per generated token; order can only change with a new row or start time.
        if added || moved {
            let prefix = "\(session):live:"
            let current = finalText.enumerated().filter { $0.element.id.hasPrefix(prefix) }.sorted {
                $0.element.seconds == $1.element.seconds ? $0.offset < $1.offset : $0.element.seconds < $1.element.seconds
            }.map(\.element)
            finalText = finalText.filter { !$0.id.hasPrefix(prefix) } + current
            rows = Dictionary(uniqueKeysWithValues: finalText.enumerated().map { ($0.element.id, $0.offset) })
        }
        translationTick += 1
        return true
    }
    private func settleLiveRows() {
        for index in finalText.indices where finalText[index].id.hasPrefix("\(session):live:") {
            if !finalText[index].sourceDone || finalText[index].translating { finalText[index].incomplete = true }
            // Closing a transport does not turn a partial translation into a final one.
            if finalText[index].translations[-2]?.done == false {
                finalText[index].translations[-2] = nil
            }
        }
        translationTick += 1
    }
}

// MARK: - Conversation sessions (docs/SESSIONS.md)

/// A translation still streaming for a row of a session that is no longer active; it is written into that
/// session's file once it finishes, or moved back into `finalText` if the session is reopened first.
struct OrphanTranslation {
    var sessionID: String
    var rowIndex: Int
    var transcript: Transcript
}

struct SessionExportRequest: Identifiable {
    let id = UUID()
    /// nil exports the session on screen.
    var sessionID: String?
}

extension AppModel {
    static let persistSessionsKey = "sessions.persist.enabled"
    static let saveAudioKey = "sessions.audio.enabled"
    /// Translation unit id for text restored from a session file (local units are ≥ 1, -1 API, -2 LiveTranslate).
    static let storedTranslationUnit = -3
    /// `target_language` of local/API translation segments; LiveTranslate segments use its own language code.
    static let translationLanguageCodes = ["简体中文": "zh", "繁體中文": "zh-Hant", "English": "en", "日本語": "ja", "한국어": "ko",
                                          "Français": "fr", "Deutsch": "de", "Español": "es", "Русский": "ru"]

    var effectiveSaveAudio: Bool { persistSessions && saveAudio && sessionLibrary.audioStore != nil }

    /// The active session is in use while recording starts, runs or drains; it then cannot be switched or deleted.
    var sessionLocked: Bool { recording || pendingStart || state == "finalizing" || (liveEnabled && state == "connecting") }
    var recordingSessionID: String? { sessionLocked ? activeSessionID : nil }
    /// Sidebar selection: the session on screen, or nil for a new session that has not been saved yet.
    var selectedSessionID: String? { viewedSession?.id ?? (activeSessionSaved ? activeSessionID : nil) }
    var displayedTranscripts: [Transcript] { viewedTranscripts ?? finalText }
    var displayedHasText: Bool { displayedTranscripts.contains { !$0.isBreak && (!$0.text.isEmpty || !$0.translation.isEmpty) } }
    var displayedTitle: String {
        if let viewedSession { return viewedSession.title }
        return activeSessionSaved ? activeMeta.title : "新会话"
    }
    /// The active session has earlier recordings, so starting appends a segment ("继续录制").
    var continuesSession: Bool { viewedSession != nil || !activeMeta.segments.isEmpty || !finalText.isEmpty }
    var displayedSessionFile: SessionFile? {
        if let viewedSession { return viewedSession }
        if activeSessionSaved || activeMeta.hasAudio || !finalText.isEmpty {
            return activeSessionFile()
        }
        return nil
    }
    var displayedAudioTimeline: SessionAudioTimeline? {
        guard !sessionLocked, let file = displayedSessionFile, file.hasAudio else { return nil }
        let timeline = SessionAudioTimeline.build(session: file) { [weak self] id, rel in
            self?.sessionLibrary.resolveAudioURL(for: id, relativePath: rel)
        }
        return timeline.isEmpty ? nil : timeline
    }
    func segmentStart(_ index: Int) -> Int64? {
        let segments = viewedSession?.segments ?? activeMeta.segments
        return segments.indices.contains(index) ? segments[index].startedAtMs : nil
    }

    static func transcripts(from file: SessionFile) -> [Transcript] {
        file.rows.enumerated().map { index, row in
            var item = Transcript(id: "\(file.id):stored:\(index)", text: row.source, seconds: Double(row.offsetMs) / 1000,
                                  segment: row.segment, languages: row.languages, isBreak: row.kind == .break)
            if !row.translation.isEmpty { item.translations[storedTranslationUnit] = TranslationPart(text: row.translation, revision: 0, done: true) }
            return item
        }
    }

    private func rowLanguages(for segment: Int, backendTarget: String?) -> SessionRowLanguages {
        guard translationEnabled else { return .init() }
        let name = translationProvider == "local" ? (backendTarget ?? translationTarget) : translationTarget
        let target = Self.translationLanguageCodes[name] ?? name
        let previous = finalText.last { $0.segment == segment && $0.languages.target != nil }?.languages.target
            ?? activeMeta.segments[segment].targetLanguage
        return .init(target: target, languageSwitch: target != previous ? name : nil)
    }

    private var sessionMode: String {
        if liveEnabled { return liveConfiguration.provider == .hyLocal ? "hy_local" : "live_translate" }
        if streamingActive { return "streaming_asr" }
        return activeASRProvider == "api" ? "api_asr" : "local_asr"
    }

    /// Finalized rows only. A row's last finalized source and translation are kept while newer text is still
    /// streaming. Even on disconnect or shutdown, provisional text must stay off disk.
    private func sessionRows() -> (rows: [SessionFile.Row], index: [String: Int]) {
        var out: [SessionFile.Row] = []
        var index: [String: Int] = [:]
        for item in finalText {
            let offset = Int64((item.seconds * 1000).rounded())
            if item.isBreak {
                out.append(.init(segment: item.segment, kind: .break, offsetMs: offset, source: "", translation: ""))
                continue
            }
            var saved = finalizedRows[item.id] ?? (source: "", translation: "")
            if item.sourceDone { saved.source = item.text }
            if !item.translating && !item.translations.isEmpty { saved.translation = item.translation }
            finalizedRows[item.id] = saved
            guard !saved.source.isEmpty || !saved.translation.isEmpty else { continue }
            index[item.id] = out.count
            out.append(.init(segment: item.segment, offsetMs: offset, source: saved.source, translation: saved.translation, languages: item.languages))
        }
        return (out, index)
    }

    func activeSessionFile() -> SessionFile {
        var file = activeMeta
        file.rows = sessionRows().rows
        if !file.titleEdited { file.title = SessionExport.defaultTitle(createdAtMs: file.createdAtMs, rows: file.rows, hasAudio: file.hasAudio) }
        return file
    }

    /// Throttled rather than debounced: token-by-token updates must not postpone the write indefinitely.
    func scheduleSessionSave() {
        guard !sessionSaveScheduled else { return }
        sessionSaveScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.sessionSaveScheduled else { return }
            self.saveActiveSession()
        }
    }

    @discardableResult
    func saveActiveSession() -> [String: Int] {
        sessionSaveScheduled = false
        let snapshot = sessionRows()
        var file = activeMeta
        file.rows = snapshot.rows
        guard !file.segments.isEmpty || !file.rows.isEmpty else { return snapshot.index }
        if !file.titleEdited { file.title = SessionExport.defaultTitle(createdAtMs: file.createdAtMs, rows: file.rows, hasAudio: file.hasAudio) }
        if let last = lastSavedSession {
            var unchanged = file; unchanged.updatedAtMs = last.updatedAtMs
            if unchanged == last { return snapshot.index }
        }
        file.updatedAtMs = max(SessionFile.nowMs(), file.createdAtMs)
        do {
            try sessionLibrary.save(file)
            sessionSaveFailed = false
            activeMeta.title = file.title; activeMeta.updatedAtMs = file.updatedAtMs
            lastSavedSession = file; activeSessionSaved = true
        } catch {
            if !sessionSaveFailed { self.error = "会话记录保存失败：\(error.localizedDescription)" }
            sessionSaveFailed = true
        }
        sessionSummaries = sessionLibrary.summaries
        return snapshot.index
    }

    private func beginSessionSegment(open: Bool = true) {
        let now = SessionFile.nowMs()
        if !activeSessionSaved && activeMeta.segments.isEmpty && finalText.isEmpty {
            activeMeta.createdAtMs = now; activeMeta.updatedAtMs = now
        }
        let target = liveEnabled ? liveConfiguration.language
            : translationEnabled ? (Self.translationLanguageCodes[translationTarget] ?? translationTarget) : nil
        activeMeta.segments.append(.init(startedAtMs: now, endedAtMs: open ? nil : now, targetLanguage: target, mode: sessionMode))
        let index = activeMeta.segments.count - 1
        recordingSegments[session] = index
        if open { openSegment = index }
        saveActiveSession()
    }

    private func startSessionAudioRecordingForOpenSegment() {
        audioLock.lock()
        let previous = sessionAudioRecorder
        sessionAudioRecorder = nil
        audioLock.unlock()
        _ = previous?.stop()
        activeRecordingAudioSegment = nil

        guard effectiveSaveAudio,
              let store = sessionLibrary.audioStore,
              let segIndex = openSegment,
              activeMeta.segments.indices.contains(segIndex) else {
            return
        }
        let recorder = SessionAudioRecorder(store: store, sessionID: activeMeta.id, segmentIndex: segIndex)
        recorder.onFailure = { [weak self] message in
            DispatchQueue.main.async {
                guard let self else { return }
                self.audioNotice = message
            }
        }
        do {
            try recorder.start()
            audioLock.lock()
            sessionAudioRecorder = recorder
            audioLock.unlock()
            activeRecordingAudioSegment = (activeMeta.id, segIndex)
        } catch {
            // File errors may contain paths. Keep them out of the diagnostic log.
            audioNotice = (error as NSError).domain == "SessionAudioRecorder"
                ? error.localizedDescription : "本地录音保存失败，实时转写不受影响"
        }
    }

    /// The segment of the current recording; a row arriving without one (it should not happen) gets a closed segment.
    private func segmentForRecording() -> Int {
        if let index = recordingSegments[session], activeMeta.segments.indices.contains(index) { return index }
        beginSessionSegment(open: ["recording", "finalizing"].contains(state))
        return activeMeta.segments.count - 1
    }

    /// Called when a recording ends (and on shutdown): closes its segment, finalizes recorded audio, and writes immediately.
    /// A session whose recordings produced neither text nor valid audio is dropped instead of being kept empty.
    func endSessionSegment(synchronousMerge: Bool = false) {
        // Shutdown can also run while merely browsing. Never discard a pre-existing session
        // just because its only recording is awaiting recovery or metadata publication.
        guard openSegment != nil else {
            saveActiveSession()
            return
        }
        audioLock.lock()
        let recorder = sessionAudioRecorder
        sessionAudioRecorder = nil
        audioLock.unlock()
        let recordedSegment = activeRecordingAudioSegment
        activeRecordingAudioSegment = nil

        if let index = openSegment, activeMeta.segments.indices.contains(index) { activeMeta.segments[index].endedAtMs = SessionFile.nowMs() }
        openSegment = nil

        var mergeInFlight = false
        if let recorder, let recorded = recordedSegment {
            switch recorder.stop() {
            case .none:
                if recorder.hasRecoverableAudio { recoverableSessionIDs.insert(recorded.sessionID) }
            case .ready(let relPath, let durationMs):
                applyRecordedAudio(sessionID: recorded.sessionID, segmentIndex: recorded.segmentIndex, relativePath: relPath, durationMs: durationMs)
            case .merging(let job):
                if synchronousMerge {
                    do {
                        try SessionAudioMerger.mergeBlocking(urls: job.chunkURLs, to: job.destinationURL, privatePermissions: true)
                        try? FileManager.default.removeItem(at: job.partDirectory)
                        let measured = SessionAudioMerger.audioDurationMs(of: job.destinationURL)
                        let durationMs = measured > 0 ? measured : job.estimatedDurationMs
                        if durationMs > 0 {
                            applyRecordedAudio(sessionID: job.sessionID, segmentIndex: job.segmentIndex, relativePath: job.relativePath, durationMs: durationMs)
                        }
                    } catch {
                        recoverableSessionIDs.insert(recorded.sessionID)
                    }
                } else {
                    mergeInFlight = true
                    let mergeKey = "\(job.sessionID):\(job.segmentIndex)"
                    pendingAudioMerges.insert(mergeKey)
                    Task { @MainActor [weak self] in
                        let result = await SessionAudioRecorder.completeMerge(job)
                        self?.finishBackgroundAudioMerge(job: job, mergeKey: mergeKey, result: result)
                    }
                }
            }
        }

        let hasText = sessionRows().rows.contains { $0.kind == .text }
        let hasPendingMerge = mergeInFlight || pendingAudioMerges.contains { $0.hasPrefix(activeMeta.id + ":") }
        let hasAudio = activeMeta.hasAudio || hasPendingMerge || recoverableSessionIDs.contains(activeMeta.id)
        if !hasText && !hasAudio && !activeMeta.segments.isEmpty {
            if activeSessionSaved { try? sessionLibrary.delete(id: activeMeta.id) }
            activeMeta.segments.removeAll(); recordingSegments.removeAll()
            activeSessionSaved = false; lastSavedSession = nil
            sessionSummaries = sessionLibrary.summaries
            refreshAudioStorageBytes()
            syncSessionAudioPlayer()
            return
        }
        saveActiveSession()
        refreshAudioStorageBytes()
        syncSessionAudioPlayer()
    }

    private func applyRecordedAudio(sessionID: String, segmentIndex: Int, relativePath: String, durationMs: Int64) {
        guard durationMs > 0 else { return }
        if sessionID == activeMeta.id, activeMeta.segments.indices.contains(segmentIndex) {
            activeMeta.segments[segmentIndex].audioFile = relativePath
            activeMeta.segments[segmentIndex].audioDurationMs = durationMs
            activeMeta.segments[segmentIndex].audioMime = SessionFile.audioMimeType
        }
    }

    private func finishBackgroundAudioMerge(
        job: SessionAudioRecorder.MergeJob,
        mergeKey: String,
        result: (relativePath: String, durationMs: Int64)?
    ) {
        pendingAudioMerges.remove(mergeKey)
        if let result, result.durationMs > 0 {
            if job.sessionID == activeSessionID {
                applyRecordedAudio(sessionID: job.sessionID, segmentIndex: job.segmentIndex, relativePath: result.relativePath, durationMs: result.durationMs)
                saveActiveSession()
            } else if var stored = sessionLibrary.load(id: job.sessionID),
                      stored.segments.indices.contains(job.segmentIndex) {
                stored.segments[job.segmentIndex].audioFile = result.relativePath
                stored.segments[job.segmentIndex].audioDurationMs = result.durationMs
                stored.segments[job.segmentIndex].audioMime = SessionFile.audioMimeType
                if !stored.titleEdited {
                    stored.title = SessionExport.defaultTitle(createdAtMs: stored.createdAtMs, rows: stored.rows, hasAudio: stored.hasAudio)
                }
                try? sessionLibrary.save(stored)
                if viewedSession?.id == stored.id { viewedSession = stored }
                sessionSummaries = sessionLibrary.summaries
            }
        } else {
            audioNotice = "本地录音保存失败，实时转写不受影响"
            // The only copy may still be in .part. Keep its session until launch recovery.
            recoverableSessionIDs.insert(job.sessionID)
        }
        refreshAudioStorageBytes()
        syncSessionAudioPlayer()
    }

    private func startSessionAudioRecoveryOnLaunch() {
        guard let store = sessionLibrary.audioStore else { return }
        guard FileManager.default.fileExists(atPath: store.audioRoot.path) else { return }
        recoveringAudio = true
        let existing = Set(sessionSummaries.map(\.id))
        // Fresh sessions can start during recovery. Exclude all of them, even if already stopped.
        SessionAudioRecovery.recoverAsync(store: store, skipSessionIDs: { [weak self] in
            DispatchQueue.main.sync {
                guard let self else { return [] }
                return Set(self.sessionSummaries.map(\.id)).union([self.activeSessionID]).subtracting(existing)
            }
        }) { [weak self] report in
            guard let self else { return }
            self.recoverableSessionIDs.formUnion(report.awaitingRecovery)
            self.recoveringAudio = false
            if report.changed {
                self.refreshSessions()
                if let viewed = self.viewedSession, let updated = self.sessionLibrary.load(id: viewed.id) {
                    self.viewedSession = updated
                }
            }
            self.refreshAudioStorageBytes()
            self.syncSessionAudioPlayer()
        }
    }

    func refreshAudioStorageBytes() {
        guard let store = sessionLibrary.audioStore else {
            audioStorageBytes = 0
            return
        }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let bytes = store.totalAudioBytes()
            DispatchQueue.main.async {
                self?.audioStorageBytes = bytes
            }
        }
    }

    func syncSessionAudioPlayer() {
        sessionAudioPlayer.load(displayedAudioTimeline)
    }

    func canSeekAudio(for item: Transcript) -> Bool {
        !sessionLocked && !item.isBreak && (sessionAudioPlayer.timeline?.hasAudio(forSegment: item.segment) == true)
    }

    func seekAudio(to item: Transcript) {
        guard canSeekAudio(for: item) else { return }
        let offsetMs = Int64((item.seconds * 1000.0).rounded())
        stopReplay()
        _ = sessionAudioPlayer.seek(toSegment: item.segment, offsetMs: offsetMs, autoPlay: true)
    }

    func sessionAudioURLs(for file: SessionFile) -> [URL] {
        let recorded = file.segments.filter(\.hasAudio)
        let urls = recorded.compactMap { seg -> URL? in
            guard seg.hasAudio, let rel = seg.audioFile,
                  let url = sessionLibrary.resolveAudioURL(for: file.id, relativePath: rel),
                  FileManager.default.fileExists(atPath: url.path) else { return nil }
            return url
        }
        return urls.count == recorded.count ? urls : []
    }

    func sessionHasAudio(_ id: String?) -> Bool {
        guard let file = sessionForExport(id), file.hasAudio else { return false }
        return !sessionAudioURLs(for: file).isEmpty
    }

    func exportSessionAudio(_ id: String?) {
        guard !audioStorageBusy else { return }
        guard let file = sessionForExport(id) else { error = "无法读取该会话"; return }
        let urls = sessionAudioURLs(for: file)
        guard !urls.isEmpty else { error = "该会话没有可导出的录音"; return }
        let panel = NSSavePanel()
        panel.title = InterfaceLanguageSettings.shared.string("导出音频")
        panel.allowedContentTypes = [.mpeg4Audio]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.nameFieldStringValue = SessionExport.audioFileName(file)
        let completion: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self, !self.audioStorageBusy, response == .OK, let destURL = panel.url else { return }
            self.exportingAudio = true
            Task {
                do {
                    try await SessionAudioMerger.merge(urls: urls, to: destURL, privatePermissions: false)
                    await MainActor.run { self.exportingAudio = false }
                } catch {
                    await MainActor.run {
                        self.exportingAudio = false
                        self.error = "导出音频失败：\(error.localizedDescription)"
                    }
                }
            }
        }
        if let window = NSApp.keyWindow { panel.beginSheetModal(for: window, completionHandler: completion) }
        else { panel.begin(completionHandler: completion) }
    }

    func prepareAudioForSharing(_ id: String?, completion: @escaping (URL?) -> Void) {
        guard !audioStorageBusy, let store = sessionLibrary.audioStore, let file = sessionForExport(id) else {
            error = "无法读取该会话"
            completion(nil)
            return
        }
        let urls = sessionAudioURLs(for: file)
        guard !urls.isEmpty else {
            error = "该会话没有可分享的录音"
            completion(nil)
            return
        }
        cleanupSharedAudioTempDirectory()
        guard let directory = try? store.prepareAudioDirectory(for: file.id) else {
            error = "无法读取该会话"
            completion(nil)
            return
        }
        let tempDir = directory.appendingPathComponent(".share-\(UUID().uuidString)", isDirectory: true)
        sharedAudioTempDirectory = tempDir
        let targetURL = tempDir.appendingPathComponent(SessionExport.audioFileName(file))
        exportingAudio = true
        Task {
            do {
                try await SessionAudioMerger.merge(urls: urls, to: targetURL, privatePermissions: true)
                await MainActor.run {
                    self.exportingAudio = false
                    completion(targetURL)
                }
            } catch {
                await MainActor.run {
                    self.exportingAudio = false
                    self.cleanupSharedAudioTempDirectory()
                    self.error = "准备分享音频失败：\(error.localizedDescription)"
                    completion(nil)
                }
            }
        }
    }

    func revealSessionAudioInFinder(_ id: String?) {
        guard let file = sessionForExport(id) else { error = "无法读取该会话"; return }
        let urls = sessionAudioURLs(for: file)
        guard !urls.isEmpty else { error = "该会话没有可显示的录音文件"; return }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    func clearAllSessionAudio() {
        guard !sessionLocked, !audioStorageBusy else { return }
        sessionAudioPlayer.stop()
        cleanupSharedAudioTempDirectory()
        recoverableSessionIDs.removeAll()
        do {
            let removedIDs = try sessionLibrary.clearAllAudio()
            for idx in activeMeta.segments.indices {
                activeMeta.segments[idx].audioFile = nil
                activeMeta.segments[idx].audioDurationMs = nil
                activeMeta.segments[idx].audioMime = nil
            }
            if removedIDs.contains(activeSessionID) || (!activeMeta.hasContent && finalText.isEmpty && activeSessionSaved) {
                stopReplay(); replayCache.clear(); replayRevision = replayCache.revision; partial = ""
                installActiveSession(nil)
            } else if activeSessionSaved, let updated = sessionLibrary.load(id: activeSessionID) {
                activeMeta = updated; activeMeta.rows = []
                lastSavedSession = updated
            }
            if let viewed = viewedSession {
                if removedIDs.contains(viewed.id) {
                    viewedSession = nil
                } else {
                    viewedSession = sessionLibrary.load(id: viewed.id)
                }
            }
            sessionSummaries = sessionLibrary.summaries
            refreshAudioStorageBytes()
            syncSessionAudioPlayer()
        } catch {
            self.error = "清理录音失败：\(error.localizedDescription)"
        }
    }

    private func cleanupSharedAudioTempDirectory() {
        if let dir = sharedAudioTempDirectory {
            try? FileManager.default.removeItem(at: dir)
            sharedAudioTempDirectory = nil
        }
    }

    private func retireActiveSession() {
        let index = saveActiveSession()
        if activeSessionSaved {
            for item in finalText where item.translating {
                guard let row = index[item.id] else { continue }
                orphanTranslations[item.id] = OrphanTranslation(sessionID: activeMeta.id, rowIndex: row, transcript: item)
            }
        }
        stopReplay(); replayCache.clear(); replayRevision = replayCache.revision
        partial = ""
    }

    /// Makes `file` (or a new empty session) the one that owns `finalText` and receives recordings.
    func installActiveSession(_ file: SessionFile?) {
        let now = SessionFile.nowMs()
        let next = file ?? SessionFile(id: SessionFile.newID(), title: "", createdAtMs: now, updatedAtMs: now)
        activeMeta = next; activeMeta.rows = []
        activeSessionSaved = file != nil; lastSavedSession = file
        recordingSegments.removeAll(); openSegment = nil; finalizedRows.removeAll()
        var restored = file.map(Self.transcripts(from:)) ?? []
        rows.removeAll()
        for (id, orphan) in orphanTranslations where orphan.sessionID == next.id && restored.indices.contains(orphan.rowIndex) {
            // Keeps its original id, so the pending translation lands on this row again.
            restored[orphan.rowIndex] = orphan.transcript
            rows[id] = orphan.rowIndex
            orphanTranslations[id] = nil
        }
        finalText = restored
        activeSessionID = next.id
        viewedSession = nil
        sessionSummaries = sessionLibrary.summaries
        syncSessionAudioPlayer()
    }

    func updateOrphanTranslation(_ id: String, _ change: (inout Transcript) -> Void) {
        guard var orphan = orphanTranslations[id] else { return }
        change(&orphan.transcript)
        guard !orphan.transcript.translating else { orphanTranslations[id] = orphan; return }
        orphanTranslations[id] = nil
        guard var file = sessionLibrary.load(id: orphan.sessionID), file.rows.indices.contains(orphan.rowIndex),
              file.rows[orphan.rowIndex].translation != orphan.transcript.translation else { return }
        file.rows[orphan.rowIndex].translation = orphan.transcript.translation
        file.updatedAtMs = max(file.updatedAtMs, SessionFile.nowMs())
        do { try sessionLibrary.save(file) } catch { self.error = "会话记录保存失败：\(error.localizedDescription)" }
        if viewedSession?.id == file.id { viewedSession = file }
        sessionSummaries = sessionLibrary.summaries
    }

    // MARK: Session actions (sidebar, settings)

    func refreshSessions() { sessionLibrary.reload(); sessionSummaries = sessionLibrary.summaries }

    func newSession() {
        guard !sessionLocked else { return }
        viewedSession = nil
        guard activeSessionSaved || !finalText.isEmpty else { return }
        retireActiveSession()
        installActiveSession(nil)
    }

    /// While recording, another session opens read-only; otherwise it becomes the active one,
    /// so the next recording continues it.
    func selectSession(_ id: String?) {
        guard !recoveringAudio else { return }
        guard let id, id != activeSessionID else { viewedSession = nil; return }
        guard let file = sessionLibrary.load(id: id) else { refreshSessions(); error = "无法读取该会话"; return }
        if sessionLocked { viewedSession = file; return }
        retireActiveSession()
        installActiveSession(file)
    }

    func renameSession(_ id: String, to title: String) {
        guard !recoveringAudio else { return }
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        if id == activeSessionID {
            activeMeta.title = title; activeMeta.titleEdited = true
            saveActiveSession()
            return
        }
        do {
            let file = try sessionLibrary.rename(id: id, title: title)
            if viewedSession?.id == id { viewedSession = file }
        } catch { self.error = "重命名失败：\(error.localizedDescription)" }
        sessionSummaries = sessionLibrary.summaries
    }

    func canDeleteSession(_ id: String) -> Bool { id != recordingSessionID && !audioStorageBusy }

    func deleteSession(_ id: String) {
        guard canDeleteSession(id) else { return }
        if sessionAudioPlayer.timeline?.sessionID == id { sessionAudioPlayer.stop() }
        do { try sessionLibrary.delete(id: id) } catch { self.error = "删除会话失败：\(error.localizedDescription)"; return }
        recoverableSessionIDs.remove(id)
        orphanTranslations = orphanTranslations.filter { $0.value.sessionID != id }
        if viewedSession?.id == id { viewedSession = nil }
        if id == activeSessionID {
            stopReplay(); replayCache.clear(); replayRevision = replayCache.revision; partial = ""
            installActiveSession(nil)
        }
        sessionSummaries = sessionLibrary.summaries
        refreshAudioStorageBytes()
        syncSessionAudioPlayer()
    }

    func deleteAllSessions() {
        guard !sessionLocked, !audioStorageBusy else { return }
        sessionAudioPlayer.stop()
        cleanupSharedAudioTempDirectory()
        recoverableSessionIDs.removeAll()
        do { try sessionLibrary.deleteAll() } catch { self.error = "清空会话失败：\(error.localizedDescription)" }
        orphanTranslations.removeAll()
        stopReplay(); replayCache.clear(); replayRevision = replayCache.revision; partial = ""
        installActiveSession(nil)
        refreshAudioStorageBytes()
        syncSessionAudioPlayer()
    }

    /// The finalized text of a session; nil means the one on screen.
    func sessionForExport(_ id: String?) -> SessionFile? {
        let id = id ?? viewedSession?.id ?? activeSessionID
        return id == activeSessionID ? activeSessionFile() : sessionLibrary.load(id: id)
    }

    func exportSession(_ id: String?, format: SessionExportFormat, content: SessionExportContent) {
        guard let file = sessionForExport(id) else { error = "无法读取该会话"; return }
        TextExport.save(SessionExport.render(file, format: format, content: content),
                        fileName: SessionExport.fileName(file, format: format),
                        fileExtension: format.fileExtension, title: "导出会话") { [weak self] message in self?.error = message }
    }
}

// MARK: - Local error log (docs/ERROR-LOG.md)

extension AppModel {
    /// Service metadata, transport facts and the message the user saw; never transcript text, audio or keys
    /// (the keys in use are passed as `secrets` so the redactor can remove any echo of them).
    func recordLiveError(_ category: String, configuration: LiveTranslateConfiguration, message: String,
                         diagnostics: LiveEndDiagnostics = .init(), detail: String = "", draftKey: String = "") {
        var event = ErrorLogEvent(category: category)
        let speechOutput = configuration.speechOutputActive
        var params = ["targetLanguage": configuration.language, "audioOutput": String(speechOutput),
                      "audioSource": audioSource]
        if configuration.provider == .hyLocal {
            event.profileID = "hy-local"; event.protocolID = "hy-simulmt"; event.authMode = "none"
        } else {
            let profile = configuration.profile
            let key = ((try? liveKeyReader(configuration.keyAccount)) ?? nil) ?? ""
            let draft = draftKey.trimmingCharacters(in: .whitespacesAndNewlines)
            event.secrets = [key, draft]
            event.profileID = profile.id; event.protocolID = profile.protocolID; event.version = profile.version
            event.endpoint = profile.endpoint; event.modelID = profile.modelID
            if profile.isVolcAst {
                event.authMode = "x-api-key"
                if !profile.sourceLanguage.isEmpty { params["sourceLanguage"] = profile.sourceLanguage }
                params["mode"] = speechOutput ? "s2s" : "s2t"
            } else if profile.isGeminiLive {
                let url = try? configuration.url(allowLocalhost: liveAllowLocalhost)
                event.authMode = url.map { GeminiLiveProtocol.usesBearerAuth(url: $0, key: draft.isEmpty ? key : draft) } == true
                    ? "authorization-bearer" : "x-goog-api-key"
            } else {
                event.authMode = "authorization-bearer"
            }
        }
        if speechOutput { params["playbackTiming"] = configuration.playbackTiming.rawValue }
        event.sessionParams = params
        event.httpStatus = diagnostics.httpStatus; event.wsCloseCode = diagnostics.closeCode
        event.serviceCode = diagnostics.serviceCode; event.traceID = diagnostics.traceID
        event.userMessage = InterfaceLanguageSettings.shared.localizeMessage(message)
        event.detail = [diagnostics.reason, detail].filter { !$0.isEmpty }.joined(separator: " · ")
        recordError(event)
    }

    /// Microphone, system audio, file input and translated-speech playback failures.
    func recordAudioError(_ message: String, detail: String = "") {
        var event = ErrorLogEvent(category: "audio_error", protocolID: "audio-input", authMode: "none")
        event.sessionParams = ["audioSource": audioSource]
        if liveEnabled { event.sessionParams["mode"] = liveConfiguration.provider == .hyLocal ? "hy-simulmt" : liveConfiguration.profile.protocolID }
        event.userMessage = InterfaceLanguageSettings.shared.localizeMessage(message)
        event.detail = detail
        recordError(event)
    }

    /// Local backend (ASR/translation engines) and Hy-SimulMT load or runtime failures.
    func recordEngineError(_ message: String, protocolID: String = "local-backend") {
        var event = ErrorLogEvent(category: "engine_error", protocolID: protocolID, authMode: "none")
        event.modelID = protocolID == "hy-simulmt" ? "" : activeModelID
        event.userMessage = InterfaceLanguageSettings.shared.localizeMessage(message)
        if protocolID == "local-backend", asrProvider == "api" {
            event.secrets = [((try? APIKeyStore.read(endpoint: "asr:" + asrAPIBaseURL)) ?? nil) ?? ""]
        }
        recordError(event)
    }

    /// Domain and code only: an error's description or user info can carry file names and paths.
    static func errorSummary(_ error: Error) -> String {
        let error = error as NSError
        return "\(error.domain) \(error.code)"
    }

    /// The same failure surfaced twice within 2 s (e.g. a helper crash ends the session and the load) is kept once.
    private func recordError(_ event: ErrorLogEvent) {
        guard let errorLog else { return }
        var event = event
        // Messages about audio files or capture can name a path in the user's home folder.
        let home = NSHomeDirectory()
        if home.count > 1 {
            event.userMessage = event.userMessage.replacingOccurrences(of: home, with: "~")
            event.detail = event.detail.replacingOccurrences(of: home, with: "~")
        }
        let key = event.protocolID + "\u{1F}" + event.userMessage
        let now = Date()
        if let last = lastErrorLogged, last.key == key, now.timeIntervalSince(last.at) < 2 { return }
        lastErrorLogged = (key, now)
        errorLog.record(event)
    }
}
