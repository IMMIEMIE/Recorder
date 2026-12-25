import Foundation

/// Wire helpers and defaults for Soniox real-time speech-to-text translation (`stt-rt`).
/// One WebSocket carries both the transcript and its translation; there is no translated speech.
/// See https://docs.soniox.com/stt/api-reference/websocket-api
enum SonioxProtocol {
    static let protocolID = "soniox-rt"
    static let version = "1.0"
    static let defaultEndpoint = "wss://stt-rt.soniox.com/transcribe-websocket"
    static let defaultModelID = "stt-rt-v6"
    /// Sent right after the start request; the pong arrives only once the stream has started,
    /// so it confirms the key, model and translation settings before the app sends audio.
    static let readyPingID = 1
    static let endToken = "<end>"
    static let finalizeToken = "<fin>"

    /// App target codes are ISO 639-1 and match Soniox's language codes directly.
    static func targetLanguageCode(for code: String) -> String {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.hasPrefix("zh") { return "zh" }
        return trimmed.isEmpty ? "en" : trimmed
    }

    /// The key goes in the `Authorization` header, never in the start request
    /// (Soniox refuses keys sent only in `api_key` from 2027-01-15).
    static func startRequest(configuration: LiveTranslateConfiguration) -> [String: Any] {
        [
            "model": configuration.profile.modelID.trimmingCharacters(in: .whitespacesAndNewlines),
            "audio_format": "pcm_s16le",
            "sample_rate": 16000,
            "num_channels": 1,
            "enable_endpoint_detection": true,
            "enable_language_identification": true,
            "translation": [
                "type": "one_way",
                "target_language": targetLanguageCode(for: configuration.language),
            ],
        ]
    }

    static func pingRequest() -> [String: Any] { ["type": "ping", "id": readyPingID] }

    /// `error_type` is the stable field; `error_code` is its HTTP status.
    static func classifyError(code: Int?, type: String, message: String) -> (kind: LiveCloudEndKind, message: String) {
        let lowerType = type.lowercased()
        let lower = (type + " " + message).lowercased()
        if code == 429 || lowerType == "limit_exceeded" || lowerType.hasPrefix("max_concurrent") || lower.contains("rate limit") {
            return (.rateLimited, LiveCloudEndKind.rateLimited.message ?? tr("err_rate_limited"))
        }
        if code == 401 || code == 403 || ["unauthenticated", "permission_denied", "temp_api_key_session_expired"].contains(lowerType)
            || lower.contains("api key") {
            return (.other, tr("err_auth"))
        }
        if code == 402 || lowerType.contains("balance") || lowerType.contains("budget") {
            return (.other, tr("err_quota_or_limit"))
        }
        if code == 400 || ["invalid_request", "model_not_available"].contains(lowerType) {
            return (.other, tr("err_service_failed"))
        }
        return (.other, tr("err_connection_lost"))
    }
}

/// Folds Soniox token responses into sentence rows. Final tokens arrive once and accumulate;
/// non-final tokens are rewritten by every response. `<end>` (semantic endpoint) closes a row.
/// Translation tokens follow their source tokens; a final translation token that arrives after
/// `<end>` and before any new speech still belongs to the row that just closed.
struct SonioxTokenReducer {
    private struct Row {
        var index: Int
        var source = ""
        var translation = ""
        var startMS: Int?
        var endMS: Int?
        var isEmpty: Bool { source.isEmpty && translation.isEmpty }
    }

    private var current = Row(index: 1)
    private var closed: Row?
    private var pendingSource = ""
    private var pendingTranslation = ""
    private var pendingStartMS: Int?
    private var lastPublished: (source: String, translation: String)?
    private(set) var revision = 0

    var hasOpenRow: Bool { !current.isEmpty || !pendingSource.isEmpty || !pendingTranslation.isEmpty }

    mutating func consume(_ tokens: [[String: Any]]) -> [LiveTranslationUpdate] {
        var updates: [LiveTranslationUpdate] = []
        pendingSource = ""; pendingTranslation = ""; pendingStartMS = nil
        var closedChanged = false
        for token in tokens {
            guard let text = token["text"] as? String else { continue }
            let final = (token["is_final"] as? Bool) == true
            if final && (text == SonioxProtocol.endToken || text == SonioxProtocol.finalizeToken) {
                if let update = closeCurrent() { updates.append(update) }
                continue
            }
            guard !text.isEmpty else { continue }
            let translated = (token["translation_status"] as? String) == "translation"
            if translated {
                if !final { pendingTranslation += text; continue }
                if current.source.isEmpty, current.translation.isEmpty, closed != nil {
                    closed!.translation += text; closedChanged = true
                } else {
                    current.translation += text
                }
                continue
            }
            let start = (token["start_ms"] as? NSNumber)?.intValue
            let end = (token["end_ms"] as? NSNumber)?.intValue
            if final {
                current.source += text
                if current.startMS == nil { current.startMS = start }
                if let end { current.endMS = end }
            } else {
                pendingSource += text
                if pendingStartMS == nil { pendingStartMS = start }
            }
        }
        if closedChanged, let row = closed { updates.append(update(for: row, source: row.source, translation: row.translation, done: true)) }
        let source = current.source + pendingSource
        let translation = current.translation + pendingTranslation
        if !source.isEmpty || !translation.isEmpty, lastPublished.map({ $0 != (source, translation) }) ?? true {
            lastPublished = (source, translation)
            var row = current
            if row.startMS == nil { row.startMS = pendingStartMS }
            updates.append(update(for: row, source: source, translation: translation, done: false))
        }
        return updates
    }

    /// The stream finished (or the socket closed after `finish`): whatever is open becomes final.
    mutating func finishAll() -> [LiveTranslationUpdate] {
        current.source += pendingSource
        current.translation += pendingTranslation
        pendingSource = ""; pendingTranslation = ""
        if current.startMS == nil { current.startMS = pendingStartMS }
        return closeCurrent().map { [$0] } ?? []
    }

    private mutating func closeCurrent() -> LiveTranslationUpdate? {
        defer {
            current = Row(index: current.index + (current.isEmpty ? 0 : 1))
            lastPublished = nil
        }
        guard !current.isEmpty else { return nil }
        closed = current
        return update(for: current, source: current.source, translation: current.translation, done: true)
    }

    private mutating func update(for row: Row, source: String, translation: String, done: Bool) -> LiveTranslationUpdate {
        revision += 1
        let start = max(0, min(86_400_000, row.startMS ?? 0)) * 16
        let end = max(0, min(86_400_000, row.endMS ?? 0)) * 16
        return LiveTranslationUpdate(
            segmentID: "soniox-\(row.index)", startSample: start, endSample: max(start, end),
            source: source, translation: translation, revision: revision,
            sourceDone: done, translationDone: done, committed: done)
    }
}

/// LiveTranslate session backed by Soniox real-time translation over WebSocket.
/// Text only: translated speech is never produced. All transport state lives on one serial queue;
/// callbacks are delivered on the main queue.
final class SonioxLiveSession: NSObject, LiveTranslationSession, URLSessionWebSocketDelegate, @unchecked Sendable {
    var onReady: (() -> Void)?
    var onEvent: ((LiveTranslationSessionEvent) -> Void)?
    var onEnd: ((String?) -> Void)?
    private(set) var endKind = LiveCloudEndKind.other
    private(set) var endDiagnostics = LiveEndDiagnostics()

    private enum Outgoing { case text(String), audio(Data) }

    private let queue = DispatchQueue(label: "recorder.soniox-live")
    private let finishTimeout: TimeInterval
    private let allowLocalhost: Bool
    private let uptime: () -> TimeInterval

    private var urlSession: URLSession?
    private var socket: URLSessionWebSocketTask?
    private var configuration = LiveTranslateConfiguration()
    private var pending: [(Outgoing, Int)] = []
    private var buffered = 0
    var queuedAudioBytes: Int { queue.sync { buffered } }
    private var sending = false
    private var startSent = false
    private var ready = false
    private var finishing = false
    private var closed = false
    private var hasSentAudio = false
    private var deadline: DispatchWorkItem?
    private var reducer = SonioxTokenReducer()

    private var windowStart: TimeInterval = 0
    private var windowQueue = 0
    private var windowBytes = 0
    private var slow = false

    init(finishTimeout: TimeInterval = 15, allowLocalhost: Bool = false,
         uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.finishTimeout = finishTimeout
        self.allowLocalhost = allowLocalhost
        self.uptime = uptime
    }

    // Refuse redirects so credentials never leave the configured host.
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        queue.async { [weak self] in
            guard let self, !self.closed, self.socket === webSocketTask, !self.startSent else { return }
            self.startSent = true
            self.enqueue(json: SonioxProtocol.startRequest(configuration: self.configuration))
            self.enqueue(json: SonioxProtocol.pingRequest())
        }
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        queue.async { [weak self] in
            guard let self, !self.closed, self.socket === webSocketTask else { return }
            self.handleSocketClosed(code: closeCode.rawValue)
        }
    }

    func start(configuration: LiveTranslateConfiguration, key: String, sessionID: String) throws {
        guard !key.isEmpty else { throw AIError.message(tr("err_missing_api_key")) }
        guard key.utf8.allSatisfy({ (33...126).contains($0) }) else { throw AIError.message(tr("err_invalid_api_key_format")) }
        let url = try configuration.url(allowLocalhost: allowLocalhost)
        var request = URLRequest(url: url)
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        let settings = URLSessionConfiguration.ephemeral
        settings.urlCache = nil; settings.httpCookieStorage = nil; settings.urlCredentialStorage = nil
        settings.timeoutIntervalForRequest = 20

        queue.sync {
            self.configuration = configuration
            self.endKind = .other
            self.endDiagnostics = LiveEndDiagnostics()
            self.pending.removeAll(); self.buffered = 0; self.sending = false
            self.startSent = false; self.ready = false; self.finishing = false; self.closed = false
            self.hasSentAudio = false; self.reducer = SonioxTokenReducer()
            self.windowStart = 0; self.windowQueue = 0; self.windowBytes = 0; self.slow = false

            let session = URLSession(configuration: settings, delegate: self, delegateQueue: nil)
            self.urlSession = session
            let task = session.webSocketTask(with: request)
            task.maximumMessageSize = 4_000_000
            self.socket = task
            task.resume()
            self.armTimeout(20, message: tr("err_connect_timeout"))
            self.receive()
        }
    }

    func append(_ pcm: Data) -> Bool {
        queue.sync {
            guard ready, !finishing, !closed else { return false }
            let now = uptime()
            var nextSlow = slow
            if now - windowStart >= 15, windowBytes > 0 {
                nextSlow = Double(windowQueue + windowBytes - buffered) < 0.8 * Double(windowBytes)
                windowStart = now; windowQueue = buffered; windowBytes = 0
            }
            if buffered > 48_000 { nextSlow = true }
            if slow != nextSlow {
                slow = nextSlow
                emit(.slowService(nextSlow))
            }
            guard buffered + pcm.count <= 320_000 else { return false }
            windowBytes += pcm.count
            hasSentAudio = true
            enqueue(.audio(pcm), bytes: pcm.count)
            return true
        }
    }

    func finish() {
        queue.async {
            guard self.ready, !self.closed, !self.finishing else { return }
            self.finishing = true
            // A connection test sends no audio; Soniox would answer an empty stream with "No audio received".
            guard self.hasSentAudio else { self.end(nil); return }
            // An empty text frame ends the stream; the server drains the tail, then sends `finished`.
            self.enqueue(.text(""))
            self.armTimeout(self.finishTimeout, message: tr("err_finish_timeout"))
        }
    }

    func cancel() {
        queue.sync { end(nil, notify: false) }
    }

    private func armTimeout(_ seconds: TimeInterval, message: String?) {
        deadline?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.closed else { return }
            if message != nil { self.flushOpenRow() }
            self.end(message)
        }
        deadline = work
        queue.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func enqueue(json: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: json),
              let text = String(data: data, encoding: .utf8) else {
            end(tr("err_service_failed"))
            return
        }
        enqueue(.text(text))
    }

    private func enqueue(_ message: Outgoing, bytes: Int = 0) {
        buffered += bytes
        pending.append((message, bytes))
        sendNext()
    }

    private func sendNext() {
        guard !closed, !sending, !pending.isEmpty, let socket else { return }
        sending = true
        let (message, bytes) = pending.removeFirst()
        let frame: URLSessionWebSocketTask.Message
        switch message {
        case .text(let text): frame = .string(text)
        case .audio(let pcm): frame = .data(pcm)
        }
        socket.send(frame) { [weak self] error in
            guard let self else { return }
            self.queue.async {
                guard !self.closed else { return }
                self.sending = false
                self.buffered -= bytes
                if error != nil { self.handleTransportFailure() } else { self.sendNext() }
            }
        }
    }

    private func receive() {
        socket?.receive { [weak self] result in
            guard let self else { return }
            self.queue.async {
                guard !self.closed else { return }
                switch result {
                case .failure:
                    self.handleTransportFailure()
                case .success(let message):
                    let data: Data
                    switch message {
                    case .string(let text): data = Data(text.utf8)
                    case .data(let bytes): data = bytes
                    @unknown default:
                        self.end(tr("err_invalid_server_data"))
                        return
                    }
                    guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                        self.end(tr("err_invalid_server_data"))
                        return
                    }
                    self.handleServerMessage(json)
                    if !self.closed { self.receive() }
                }
            }
        }
    }

    private func handleServerMessage(_ json: [String: Any]) {
        if json["error_code"] != nil || json["error_type"] != nil {
            let code = (json["error_code"] as? NSNumber)?.intValue
            let classified = SonioxProtocol.classifyError(
                code: code, type: json["error_type"] as? String ?? "", message: json["error_message"] as? String ?? "")
            endDiagnostics = .socket(socket)
            endDiagnostics.serviceCode = [code.map(String.init) ?? "", json["error_type"] as? String ?? ""].filter { !$0.isEmpty }.joined(separator: ":")
            endDiagnostics.reason = json["error_message"] as? String ?? ""
            endKind = classified.kind
            flushOpenRow()
            end(classified.message)
            return
        }
        if json["type"] as? String == "pong" {
            if !ready, (json["id"] as? NSNumber)?.intValue == SonioxProtocol.readyPingID {
                ready = true
                deadline?.cancel(); deadline = nil
                windowStart = uptime()
                let callback = onReady
                DispatchQueue.main.async { callback?() }
            }
            return
        }
        if let tokens = json["tokens"] as? [[String: Any]] {
            for update in reducer.consume(tokens) { emit(.update(update)) }
        }
        if (json["finished"] as? Bool) == true {
            flushOpenRow()
            end(finishing ? nil : tr("err_session_ended_unexpectedly"))
        }
    }

    private func flushOpenRow() {
        for update in reducer.finishAll() { emit(.update(update)) }
    }

    private func emit(_ event: LiveTranslationSessionEvent) {
        let callback = onEvent
        DispatchQueue.main.async { callback?(event) }
    }

    private func handleSocketClosed(code: Int) {
        flushOpenRow()
        if code == URLSessionWebSocketTask.CloseCode.normalClosure.rawValue {
            end(finishing ? nil : tr("err_session_ended_unexpectedly"))
            return
        }
        let status = (socket?.response as? HTTPURLResponse)?.statusCode
        let classified = SonioxProtocol.classifyError(code: status, type: "", message: "")
        endDiagnostics = .socket(socket); endDiagnostics.closeCode = code
        endKind = classified.kind
        end(classified.message)
    }

    private func handleTransportFailure() {
        let status = (socket?.response as? HTTPURLResponse)?.statusCode
        let closeCode = socket?.closeCode.rawValue ?? 0
        flushOpenRow()
        if finishing && closeCode == URLSessionWebSocketTask.CloseCode.normalClosure.rawValue {
            end(nil)
            return
        }
        let classified = SonioxProtocol.classifyError(code: status, type: "", message: "")
        endDiagnostics = .socket(socket)
        endKind = classified.kind
        end(classified.message)
    }

    private func end(_ error: String?, notify: Bool = true) {
        guard !closed else { return }
        closed = true; ready = false; deadline?.cancel(); deadline = nil
        pending.removeAll(); buffered = 0
        socket?.cancel(with: .normalClosure, reason: nil); socket = nil
        urlSession?.invalidateAndCancel(); urlSession = nil
        if notify {
            let callback = onEnd
            DispatchQueue.main.async { callback?(error) }
        }
    }
}
