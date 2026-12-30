import Foundation

enum AIError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let text): return text }
    }
}

enum LiveTranslatePlaybackTiming: String, Codable, CaseIterable {
    case streaming
    case afterFinal
    var title: String { self == .streaming ? tr("streaming_playback") : tr("final_playback") }
}

struct LiveTranslateConfiguration: Codable, Equatable {
    static let languages = [("zh", "中文"), ("en", "English"), ("ja", "日本語"), ("ko", "한국어"),
                            ("fr", "Français"), ("de", "Deutsch"), ("es", "Español"), ("ru", "Русский")]
    var enabled = true
    var catalog = LiveServiceCatalog()
    var profile: LiveServiceProfile { catalog.selected }
    var endpoint: String {
        get { profile.endpoint }
        set { var edited = profile; edited.endpoint = newValue; catalog.use(edited) }
    }
    var language = "zh"
    var audioOutput = false
    var volume: Float = 0.8
    var playbackTiming: LiveTranslatePlaybackTiming = .streaming
    var outputModalities: [String] { audioOutput ? ["text", "audio"] : ["text"] }
    /// The saved preference applies only where the selected service can produce translated speech.
    var speechOutputActive: Bool { audioOutput && profile.supportsSpeechOutput }
    func withProviderCapabilities() -> Self {
        var result = self
        if !speechOutputActive { result.audioOutput = false }
        return result
    }
    /// Derive one direction without changing the user's saved one-way language
    /// or overwriting the service's custom endpoint and resource identifier.
    func directed(from source: String, to target: String) -> Self {
        var result = self
        result.language = target
        if profile.isVolcAst {
            var service = profile
            let keepZhen = service.sourceLanguage.trimmingCharacters(in: .whitespacesAndNewlines) == "zhen"
                && Set([source, target]) == ["zh", "en"]
            service.sourceLanguage = keepZhen ? "zhen" : source
            result.catalog.use(service)
        }
        return result
    }
    var supportedLanguages: [(String, String)] { Self.languages }
    var modelName: String { profile.name }
    enum CodingKeys: String, CodingKey { case enabled, catalog, language, audioOutput, volume, playbackTiming }
    init(enabled: Bool = true, endpoint: String = "wss://maas.qianwenaiapi.com/api-ws/v1/realtime", language: String = "zh",
         audioOutput: Bool = false, volume: Float = 0.8, playbackTiming: LiveTranslatePlaybackTiming = .streaming) {
        self.enabled = enabled; self.endpoint = endpoint; self.language = language
        self.audioOutput = audioOutput; self.volume = volume; self.playbackTiming = playbackTiming
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        if let saved = try c.decodeIfPresent(LiveServiceCatalog.self, forKey: .catalog) {
            catalog = saved
        } else {
            enum LegacyKeys: CodingKey { case endpoint }
            let legacy = try decoder.container(keyedBy: LegacyKeys.self)
            endpoint = try legacy.decode(String.self, forKey: .endpoint)
        }
        language = try c.decode(String.self, forKey: .language)
        audioOutput = try c.decodeIfPresent(Bool.self, forKey: .audioOutput) ?? false
        volume = try c.decodeIfPresent(Float.self, forKey: .volume) ?? 0.8
        playbackTiming = try c.decodeIfPresent(LiveTranslatePlaybackTiming.self, forKey: .playbackTiming) ?? .streaming
    }
    var languageName: String { Self.languages.first { $0.0 == language }?.1 ?? language }
    // Separate namespace from both ASR credentials and Chat Completions profiles.
    var keyAccount: String { "livetranslate:" + endpoint }

    func url(allowLocalhost: Bool = false) throws -> URL {
        try profile.validate()
        guard var parts = URLComponents(string: endpoint.trimmingCharacters(in: .whitespacesAndNewlines)),
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil, parts.fragment == nil,
              parts.scheme == "wss" || (allowLocalhost && parts.scheme == "ws" && host == "127.0.0.1"),
              (parts.port.map { (1...65535).contains($0) } ?? true),
              !parts.path.isEmpty, parts.path != "/",
              volume.isFinite, (0...1).contains(volume),
              Self.languages.contains(where: { $0.0 == language }) else {
            throw AIError.message(tr("err_invalid_endpoint_or_language"))
        }
        if profile.isGeminiLive || profile.isVolcAst || profile.isSoniox {
            guard parts.query == nil else {
                throw AIError.message(tr("err_invalid_endpoint_or_language"))
            }
            guard let url = parts.url else { throw AIError.message(tr("err_invalid_endpoint_or_language")) }
            return url
        }
        guard (parts.queryItems ?? []).allSatisfy({ $0.name == "model" }) else {
            throw AIError.message(tr("err_invalid_endpoint_or_language"))
        }
        parts.queryItems = [URLQueryItem(name: "model", value: profile.modelID)]
        // Common server query decoders treat a literal plus as a space.
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = parts.url else { throw AIError.message(tr("err_invalid_endpoint_or_language")) }
        return url
    }
    func normalized(allowLocalhost: Bool = false) throws -> Self {
        var result = self
        guard var parts = URLComponents(url: try url(allowLocalhost: allowLocalhost), resolvingAgainstBaseURL: false)
        else { throw AIError.message(tr("err_invalid_endpoint_or_language")) }
        parts.query = nil; parts.host = parts.host?.lowercased()
        if parts.scheme == "wss" && parts.port == 443 { parts.port = nil }
        guard let url = parts.url else { throw AIError.message(tr("err_invalid_endpoint_or_language")) }
        result.endpoint = url.absoluteString
        return result
    }
    static func load(defaults: UserDefaults = .standard) -> Self {
        guard let data = defaults.data(forKey: "livetranslate.configuration.v1"),
              let value = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return value
    }
    func save(defaults: UserDefaults = .standard, allowLocalhost: Bool = false) throws {
        defaults.set(try JSONEncoder().encode(try normalized(allowLocalhost: allowLocalhost)), forKey: "livetranslate.configuration.v1")
    }
    var sessionUpdate: [String: Any] {
        var audio: [String: Any] = ["input": ["format": ["type": profile.inputFormat, "sample_rate": 16000],
            "turn_detection": profile.detectionParameters]]
        if audioOutput { audio["output"] = ["format": ["type": "pcm", "sample_rate": 24000]] }
        return ["type": "session.update", "session": [
            "output_modalities": outputModalities, "translation": ["language": language], "audio": audio]]
    }

}

/// Source and translation arrive independently. Join by IDs, never by text or arrival order.
struct LiveTranslateEvents {
    struct Part {
        var text = ""
        var done = false
    }
    struct Row {
        var id: String
        var source = Part()
        var seconds: Double = 0
        var endSample = 0
        var outputs: [String] = []
    }
    private(set) var rows: [String: Row] = [:]
    private(set) var order: [String] = []
    private(set) var outputs: [String: Part] = [:]
    private var events = RecentIDs()
    private var retired = RecentIDs()

    private mutating func ensure(_ id: String) {
        guard rows[id] == nil else { return }
        if order.count >= 200 {
            let oldest = order.removeFirst()
            retired.insert(oldest)
            for output in rows.removeValue(forKey: oldest)?.outputs ?? [] {
                outputs.removeValue(forKey: output)
                retired.insert(output)
            }
        }
        rows[id] = Row(id: id)
        order.append(id)
    }
    mutating func apply(_ event: [String: Any]) {
        if let id = event["event_id"] as? String, !events.insert(id) { return }
        let type = event["type"] as? String ?? ""
        if type == "conversation.item.created", let item = event["item"] as? [String: Any],
           item["role"] as? String == "assistant", let output = item["id"] as? String,
           let source = event["previous_item_id"] as? String,
           !retired.contains(output), !retired.contains(source) {
            ensure(source)
            if !rows[source]!.outputs.contains(output) { rows[source]!.outputs.append(output) }
        }
        guard let id = event["item_id"] as? String, !retired.contains(id) else { return }
        switch type {
        case "input_audio_buffer.speech_started":
            let offset = min(86_400_000, max(0, event["audio_start_ms"] as? Int ?? 0))
            ensure(id); rows[id]!.seconds = Double(offset) / 1000
        case "input_audio_buffer.speech_stopped":
            if let ms = event["audio_end_ms"] as? Int, ms > 0 {
                ensure(id); rows[id]!.endSample = min(86_400_000, ms) * 16
            }
        case "conversation.item.input_audio_transcription.delta":
            ensure(id)
            if !rows[id]!.source.done { rows[id]!.source.text += event["delta"] as? String ?? "" }
        case "conversation.item.input_audio_transcription.completed":
            ensure(id); rows[id]!.source = Part(text: event["transcript"] as? String ?? "", done: true)
        case "response.text.delta", "response.audio_transcript.delta":
            var part = outputs[id] ?? Part()
            if !part.done { part.text += event["delta"] as? String ?? "" }
            outputs[id] = part
        case "response.text.done", "response.audio_transcript.done":
            outputs[id] = Part(text: (event["text"] ?? event["transcript"]) as? String ?? "", done: true)
        default: break
        }
    }
    func translation(for row: Row) -> Part {
        Part(text: row.outputs.compactMap { outputs[$0]?.text }.joined(separator: " "),
             done: !row.outputs.isEmpty && row.outputs.allSatisfy { outputs[$0]?.done == true })
    }
    var unmatchedOutputs: [(String, Part)] {
        let matched = Set(rows.values.flatMap(\.outputs))
        return outputs.filter { !matched.contains($0.key) && !$0.value.text.isEmpty }.sorted { $0.key < $1.key }
    }
    var hasUnmatchedOutput: Bool { !unmatchedOutputs.isEmpty }
}

/// Bound the event and audio deduplication windows even during multi-hour recordings.
struct RecentIDs {
    private var values = Set<String>()
    private var order: [String] = []
    private var cursor = 0
    func contains(_ id: String) -> Bool { values.contains(id) }
    @discardableResult
    mutating func insert(_ id: String) -> Bool {
        guard values.insert(id).inserted else { return false }
        if order.count == 4096 {
            values.remove(order[cursor])
            order[cursor] = id
            cursor = (cursor + 1) % order.count
        } else {
            order.append(id)
        }
        return true
    }
}

enum LiveCloudEndKind {
    case other, rateLimited, noResult

    static func classify(code: Int? = nil, detail: String) -> Self {
        let value = detail.lowercased()
        if value.contains("no semantic result") { return .noResult }
        if code == 1007 || code == 429 || ["rate limit", "rate_limit", "ratelimit", "throttl"].contains(where: value.contains) {
            return .rateLimited
        }
        return .other
    }
    var message: String? {
        switch self {
        case .rateLimited: return tr("err_rate_limited")
        case .noResult: return tr("err_no_result")
        case .other: return nil
        }
    }
}

/// All transport state lives on one serial queue; audio producers only enqueue bounded data.
final class LiveTranslateClient: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private(set) var endKind = LiveCloudEndKind.other
    private(set) var endDiagnostics = LiveEndDiagnostics()
    var onSlowService: ((Bool) -> Void)?
    private var windowStart: TimeInterval = 0
    private var windowQueue = 0
    private var windowBytes = 0
    private var slow = false
    private var uplinkSlow = false
    private var serviceSlow = false
    private var progressAnchor: (time: TimeInterval, offsetMS: Int)?
    var onReady: (() -> Void)?
    var onEvent: (([String: Any]) -> Void)?
    var onEnd: ((String?) -> Void)?
    private let queue = DispatchQueue(label: "recorder.livetranslate")
    private var session: URLSession?
    private var socket: URLSessionWebSocketTask?
    private var pending: [(String, Int)] = []
    private var buffered = 0
    var queuedAudioBytes: Int { queue.sync { buffered } }
    private var sending = false
    private var ready = false
    private var finishing = false
    private var closed = false
    private var configured = false
    private var languageUpdate: (LiveTranslateConfiguration, (Bool) -> Void)?
    private var deadline: DispatchWorkItem?
    private let finishTimeout: TimeInterval
    private let allowLocalhost: Bool
    private let uptime: () -> TimeInterval

    init(finishTimeout: TimeInterval = 30, allowLocalhost: Bool = false,
         uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.uptime = uptime
        self.finishTimeout = finishTimeout; self.allowLocalhost = allowLocalhost
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }

    func connect(configuration: LiveTranslateConfiguration, key: String, allowLocalhost: Bool = false) throws {
        guard !key.isEmpty else { throw AIError.message(tr("err_missing_api_key")) }
        guard key.utf8.allSatisfy({ (33...126).contains($0) }) else { throw AIError.message(tr("err_invalid_api_key_format")) }
        var request = URLRequest(url: try configuration.url(allowLocalhost: allowLocalhost || self.allowLocalhost))
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        let settings = URLSessionConfiguration.ephemeral
        settings.urlCache = nil; settings.httpCookieStorage = nil; settings.urlCredentialStorage = nil
        settings.timeoutIntervalForRequest = 20
        queue.sync {
            let session = URLSession(configuration: settings, delegate: self, delegateQueue: nil)
            self.session = session
            let socket = session.webSocketTask(with: request)
            socket.maximumMessageSize = 2_000_000
            self.socket = socket
            socket.resume()
            armTimeout(20, message: tr("err_connect_timeout"))
            receive(configuration)
        }
    }
    func append(_ data: Data) -> Bool {
        queue.sync {
            guard ready, !finishing, !closed else { return false }
            let now = uptime()
            var nextSlow = uplinkSlow
            if now - windowStart >= 15, windowBytes > 0 {
                nextSlow = Double(windowQueue + windowBytes - buffered) < 0.8 * Double(windowBytes)
                windowStart = now; windowQueue = buffered; windowBytes = 0
            }
            if buffered > 48_000 { nextSlow = true }
            uplinkSlow = nextSlow
            publishServiceSpeed()
            guard buffered + data.count <= 320_000 else { return false }
            windowBytes += data.count
            enqueue(["type": "input_audio_buffer.append", "audio": data.base64EncodedString()], bytes: data.count)
            return true
        }
    }

    /// The capture owner holds incoming audio until the server confirms the new target.
    func update(_ configuration: LiveTranslateConfiguration, completion: @escaping (Bool) -> Void) -> Bool {
        queue.sync {
            guard ready, !closed, !finishing, languageUpdate == nil else { return false }
            languageUpdate = (configuration, completion)
            enqueue(configuration.sessionUpdate)
            return true
        }
    }
    // VAD timestamps also show a slow reader when the OS has already drained its local send queue.
    private func observeProgress(_ offsetMS: Int) {
        let now = uptime()
        guard let anchor = progressAnchor else { progressAnchor = (now, offsetMS); return }
        let elapsed = now - anchor.time
        guard elapsed >= 15, offsetMS > anchor.offsetMS else { return }
        serviceSlow = Double(offsetMS - anchor.offsetMS) < 800 * elapsed
        progressAnchor = (now, offsetMS)
        publishServiceSpeed()
    }
    private func publishServiceSpeed() {
        let value = uplinkSlow || serviceSlow
        guard slow != value else { return }
        slow = value
        let callback = onSlowService
        DispatchQueue.main.async { callback?(value) }
    }
    func finish() {
        queue.async {
            guard self.ready, !self.closed, !self.finishing else { return }
            self.finishing = true
            self.armTimeout(self.finishTimeout, message: tr("err_finish_timeout"))
            self.enqueue(["type": "session.finish"])
        }
    }
    func cancel() { queue.sync { end(nil, notify: false) } }
    private func armTimeout(_ seconds: TimeInterval, message: String) {
        deadline?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.end(message) }
        deadline = work; queue.asyncAfter(deadline: .now() + seconds, execute: work)
    }
    private func enqueue(_ event: [String: Any], bytes: Int = 0) {
        var value = event; value["event_id"] = UUID().uuidString
        guard let data = try? JSONSerialization.data(withJSONObject: value), let text = String(data: data, encoding: .utf8) else {
            end(tr("err_service_failed")); return
        }
        buffered += bytes; pending.append((text, bytes)); sendNext()
    }
    private func sendNext() {
        guard !closed, !sending, !pending.isEmpty, let socket else { return }
        sending = true
        let (text, bytes) = pending.removeFirst()
        socket.send(.string(text)) { [weak self] error in
            guard let self else { return }
            self.queue.async {
                guard !self.closed else { return }
                self.sending = false; self.buffered -= bytes
                if error != nil { self.end(self.connectionError()) } else { self.sendNext() }
            }
        }
    }
    private func receive(_ configuration: LiveTranslateConfiguration) {
        socket?.receive { [weak self] result in
            guard let self else { return }
            self.queue.async {
                guard !self.closed else { return }
                switch result {
                case .failure: self.end(self.connectionError())
                case .success(let message):
                    let data: Data
                    switch message {
                    case .string(let text): data = Data(text.utf8)
                    case .data(let bytes): data = bytes
                    @unknown default: self.end(tr("err_invalid_server_data")); return
                    }
                    guard let event = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                          let type = event["type"] as? String else { self.end(tr("err_invalid_server_data")); return }
                    switch type {
                    case "input_audio_buffer.speech_started", "input_audio_buffer.speech_stopped":
                        let field = type.hasSuffix("started") ? "audio_start_ms" : "audio_end_ms"
                        if self.ready, let offset = event[field] as? Int { self.observeProgress(offset) }
                    case "session.created":
                        if !self.configured { self.configured = true; self.enqueue(configuration.sessionUpdate) }
                    case "session.updated":
                        guard self.configured else { self.end(tr("err_invalid_session_order")); return }
                        if let (requested, completion) = self.languageUpdate {
                            self.languageUpdate = nil
                            let value = event["session"] as? [String: Any]
                            let output = (value?["audio"] as? [String: Any])?["output"] as? [String: Any]
                            let format = output?["format"] as? [String: Any]
                            // Update ACKs may omit unchanged formats and modalities.
                            let modalities = Set(value?["output_modalities"] as? [String] ?? [])
                            let accepted = (value?["translation"] as? [String: Any])?["language"] as? String == requested.language
                                && (modalities.isEmpty || modalities == Set(requested.outputModalities))
                                && (!requested.audioOutput || format == nil ||
                                    (format?["type"] as? String == "pcm" && format?["sample_rate"] as? Int == 24000))
                            DispatchQueue.main.async { completion(accepted) }
                            self.receive(requested)
                            return
                        }
                        guard let value = event["session"] as? [String: Any],
                              Set(value["output_modalities"] as? [String] ?? []) == Set(configuration.outputModalities),
                              (value["translation"] as? [String: Any])?["language"] as? String == configuration.language else {
                            self.end(tr("err_unconfirmed_output_or_language")); return
                        }
                        if configuration.audioOutput {
                            let output = (value["audio"] as? [String: Any])?["output"] as? [String: Any]
                            let format = output?["format"] as? [String: Any]
                            guard format?["type"] as? String == "pcm", format?["sample_rate"] as? Int == 24000 else {
                                self.end(tr("err_unconfirmed_pcm_format")); return
                            }
                        }
                        if !self.ready {
                            self.ready = true; self.deadline?.cancel(); self.windowStart = self.uptime()
                            let callback = self.onReady; DispatchQueue.main.async { callback?() }
                        }
                    case "session.finished":
                        self.end(self.finishing ? nil : tr("err_session_ended_unexpectedly")); return
                    case "error", "conversation.item.input_audio_transcription.failed":
                        let code = (event["error"] as? [String: Any])?["code"] as? String ?? ""
                        let message = (event["error"] as? [String: Any])?["message"] as? String ?? ""
                        self.endDiagnostics.serviceCode = code; self.endDiagnostics.reason = type + ": " + message
                        self.endDiagnostics.traceID = event["request_id"] as? String ?? (event["event_id"] as? String ?? "")
                        self.endKind = .classify(detail: code + " " + message)
                        if let (_, completion) = self.languageUpdate, self.endKind == .other {
                            self.languageUpdate = nil
                            DispatchQueue.main.async { completion(false) }
                            self.receive(configuration)
                            return
                        }
                        self.end(self.endKind.message ?? Self.serviceError(code)); return
                    case "response.done":
                        let status = (event["response"] as? [String: Any])?["status"] as? String
                        if status != "completed" { self.end(tr("err_translation_incomplete")); return }
                    default: break
                    }
                    let callback = self.onEvent; DispatchQueue.main.async { callback?(event) }
                    self.receive(configuration)
                }
            }
        }
    }
    private func connectionError() -> String {
        let status = (socket?.response as? HTTPURLResponse)?.statusCode
        let reason = socket?.closeReason.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        endDiagnostics = .socket(socket)
        endKind = .classify(code: status == 429 ? status : socket?.closeCode.rawValue, detail: reason)
        if let message = endKind.message { return message }
        switch status {
        case 401, 403: return tr("err_auth")
        case 429: return tr("err_http_429")
        default: return tr("err_connection_lost")
        }
    }
    static func serviceError(_ code: String) -> String {
        let value = code.lowercased()
        if value.contains("auth") || value.contains("key") || value.contains("permission") {
            return tr("err_auth")
        }
        if value.contains("limit") || value.contains("quota") || value.contains("balance") {
            return tr("err_quota_or_limit")
        }
        return tr("err_service_failed")
    }
    private func end(_ error: String?, notify: Bool = true) {
        guard !closed else { return }
        closed = true; ready = false; deadline?.cancel(); deadline = nil
        pending.removeAll(); buffered = 0
        socket?.cancel(with: .normalClosure, reason: nil); socket = nil
        session?.invalidateAndCancel(); session = nil
        if notify { let callback = onEnd; DispatchQueue.main.async { callback?(error) } }
    }
}
