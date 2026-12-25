import Foundation

/// Binary WebSocket transport for Volcengine / BytePlus Seed-LiveInterpret 2.0 (`volc-ast`).
/// Wire framing: raw Protobuf `TranslateRequest` / `TranslateResponse` per binary WebSocket frame.
/// All transport state lives on one serial queue; audio producers only enqueue bounded data.
final class SeedLiveInterpretClient: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    private(set) var endKind = LiveCloudEndKind.other
    private(set) var endDiagnostics = LiveEndDiagnostics()
    var onSlowService: ((Bool) -> Void)?
    var onReady: (() -> Void)?
    var onResponse: ((VolcAstTranslateResponse) -> Void)?
    var onEnd: ((String?) -> Void)?

    private let queue = DispatchQueue(label: "recorder.seed-liveinterpret")
    private var session: URLSession?
    private var socket: URLSessionWebSocketTask?
    private var pendingStartFrame: Data?
    private var pending: [(Data, Int)] = []
    private var buffered = 0
    var queuedAudioBytes: Int { queue.sync { buffered } }
    private var sending = false
    private var ready = false
    private var finishing = false
    private var closed = false
    private var sessionID = ""
    private var connectionID = ""
    private var sequence: Int32 = 0
    private var deadline: DispatchWorkItem?
    private var windowStart: TimeInterval = 0
    private var windowQueue = 0
    private var windowBytes = 0
    private var slow = false
    private let finishTimeout: TimeInterval
    private let allowLocalhost: Bool
    private let uptime: () -> TimeInterval

    init(finishTimeout: TimeInterval = 30, allowLocalhost: Bool = false,
         uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.finishTimeout = finishTimeout
        self.allowLocalhost = allowLocalhost
        self.uptime = uptime
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        queue.async { [weak self] in
            guard let self, !self.closed, self.socket === webSocketTask,
                  let frame = self.pendingStartFrame else { return }
            self.pendingStartFrame = nil
            self.enqueue(frame, bytes: 0)
        }
    }

    func connect(configuration: LiveTranslateConfiguration, key: String, allowLocalhost: Bool = false) throws {
        guard !key.isEmpty else { throw AIError.message(tr("err_missing_api_key")) }
        guard key.utf8.allSatisfy({ (33...126).contains($0) }) else { throw AIError.message(tr("err_invalid_api_key_format")) }
        let url = try configuration.url(allowLocalhost: allowLocalhost || self.allowLocalhost)
        let profile = configuration.profile
        let connID = UUID().uuidString
        let sid = UUID().uuidString

        var request = URLRequest(url: url)
        request.setValue(profile.modelID, forHTTPHeaderField: "X-Api-Resource-Id")
        request.setValue(connID, forHTTPHeaderField: "X-Api-Connect-Id")
        request.setValue(key, forHTTPHeaderField: "X-Api-Key")

        let startRequest = Self.buildStartSessionRequest(
            sessionID: sid,
            connectionID: connID,
            configuration: configuration
        )

        let settings = URLSessionConfiguration.ephemeral
        settings.urlCache = nil; settings.httpCookieStorage = nil; settings.urlCredentialStorage = nil
        settings.timeoutIntervalForRequest = 20

        queue.sync {
            self.sessionID = sid
            self.connectionID = connID
            self.sequence = 1
            self.pendingStartFrame = startRequest.encode()
            let session = URLSession(configuration: settings, delegate: self, delegateQueue: nil)
            self.session = session
            let socket = session.webSocketTask(with: request)
            socket.maximumMessageSize = 4_000_000
            self.socket = socket
            socket.resume()
            armTimeout(20, message: tr("err_connect_timeout"))
            receive()
        }
    }

    static func buildStartSessionRequest(
        sessionID: String,
        connectionID: String,
        configuration: LiveTranslateConfiguration
    ) -> VolcAstTranslateRequest {
        let profile = configuration.profile
        let mode = configuration.audioOutput ? "s2s" : "s2t"
        let sourceLanguage = profile.resolvedSourceLanguage(targetLanguage: configuration.language)
        // Official Volcengine AST 2.0 demo uses format="wav" for 16 kHz mono PCM16 uplink chunks.
        let sourceAudio = VolcAstAudio(format: "wav", rate: 16_000, bits: 16, channel: 1)
        // Per Volcengine / BytePlus AST 2.0 spec, target_audio format="pcm" at rate=24000 always
        // outputs mono 32-bit IEEE 754 little-endian float PCM ([-1.0, 1.0]); omit bits to match
        // official AST 2.0 requests and convert Float32 LE -> Int16 LE before playback.
        let targetAudio: VolcAstAudio? = configuration.audioOutput
            ? VolcAstAudio(format: "pcm", rate: 24_000, channel: 1)
            : nil
        return VolcAstTranslateRequest(
            requestMeta: VolcAstRequestMeta(
                resourceID: profile.modelID,
                connectionID: connectionID,
                sessionID: sessionID,
                sequence: 1
            ),
            event: .startSession,
            user: VolcAstUser(uid: "shengjian_ios", did: "shengjian_ios"),
            sourceAudio: sourceAudio,
            targetAudio: targetAudio,
            request: VolcAstReqParams(
                mode: mode,
                sourceLanguage: sourceLanguage,
                targetLanguage: configuration.language
            ),
            denoise: false
        )
    }

    func append(_ data: Data) -> Bool {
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
                let callback = onSlowService
                DispatchQueue.main.async { callback?(nextSlow) }
            }
            guard buffered + data.count <= 320_000 else { return false }
            windowBytes += data.count
            sequence += 1
            let request = VolcAstTranslateRequest(
                requestMeta: VolcAstRequestMeta(sessionID: sessionID, sequence: sequence),
                event: .taskRequest,
                sourceAudio: VolcAstAudio(format: "wav", rate: 16_000, bits: 16, channel: 1, binaryData: data)
            )
            enqueue(request.encode(), bytes: data.count)
            return true
        }
    }

    func finish() {
        queue.async {
            guard self.ready, !self.closed, !self.finishing else { return }
            self.finishing = true
            self.armTimeout(self.finishTimeout, message: tr("err_finish_timeout"))
            self.sequence += 1
            let request = VolcAstTranslateRequest(
                requestMeta: VolcAstRequestMeta(sessionID: self.sessionID, sequence: self.sequence),
                event: .finishSession
            )
            self.enqueue(request.encode(), bytes: 0)
        }
    }

    func cancel() { queue.sync { end(nil, notify: false) } }

    private func armTimeout(_ seconds: TimeInterval, message: String) {
        deadline?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.end(message) }
        deadline = work
        queue.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func enqueue(_ payload: Data, bytes: Int) {
        buffered += bytes
        pending.append((payload, bytes))
        sendNext()
    }

    private func sendNext() {
        guard !closed, !sending, !pending.isEmpty, let socket else { return }
        sending = true
        let (payload, bytes) = pending.removeFirst()
        socket.send(.data(payload)) { [weak self] error in
            guard let self else { return }
            self.queue.async {
                guard !self.closed else { return }
                self.sending = false
                self.buffered -= bytes
                if error != nil { self.end(self.connectionError()) } else { self.sendNext() }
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
                    self.end(self.connectionError())
                case .success(let message):
                    let raw: Data
                    switch message {
                    case .data(let bytes): raw = bytes
                    case .string(let text): raw = Data(text.utf8)
                    @unknown default:
                        self.end(tr("err_invalid_server_data")); return
                    }
                    guard let response = try? VolcAstTranslateResponse.decode(raw) else {
                        self.end(tr("err_invalid_server_data")); return
                    }
                    if self.handle(response) {
                        self.receive()
                    }
                }
            }
        }
    }

    /// Returns false if the session has terminated.
    private func handle(_ response: VolcAstTranslateResponse) -> Bool {
        if response.hasErrorStatus {
            let code = response.responseMeta?.statusCode ?? 0
            let message = response.responseMeta?.message ?? ""
            recordServiceStatus(code: code, message: message)
            endKind = Self.classifyStatus(code: code, detail: message)
            end(endKind.message ?? Self.serviceError(code: code, detail: message))
            return false
        }
        switch response.event {
        case .sessionStarted, .connectionStarted:
            if let returnedID = response.responseMeta?.sessionID, !returnedID.isEmpty {
                sessionID = returnedID
            }
            if !ready {
                ready = true
                deadline?.cancel()
                windowStart = uptime()
                let callback = onReady
                DispatchQueue.main.async { callback?() }
            }
        case .sessionFinished, .connectionFinished:
            end(finishing ? nil : tr("err_session_ended_unexpectedly"))
            return false
        case .sessionFailed, .connectionFailed, .sessionCanceled:
            let code = response.responseMeta?.statusCode ?? 0
            let message = response.responseMeta?.message ?? ""
            recordServiceStatus(code: code, message: message)
            endKind = Self.classifyStatus(code: code, detail: message)
            end(endKind.message ?? Self.serviceError(code: code, detail: message))
            return false
        default:
            guard ready else {
                end(tr("err_invalid_session_order"))
                return false
            }
            let callback = onResponse
            DispatchQueue.main.async { callback?(response) }
        }
        return true
    }

    /// Upstream status for the error log; the handshake's `X-Tt-Logid` is kept as the trace ID.
    private func recordServiceStatus(code: Int32, message: String) {
        var diagnostics = LiveEndDiagnostics.socket(socket)
        diagnostics.serviceCode = code == 0 ? "" : String(code)
        diagnostics.reason = message
        endDiagnostics = diagnostics
    }

    private func connectionError() -> String {
        let status = (socket?.response as? HTTPURLResponse)?.statusCode
        let reason = socket?.closeReason.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        endDiagnostics = .socket(socket)
        endKind = .classify(code: status == 429 ? status : socket?.closeCode.rawValue, detail: reason)
        if let message = endKind.message { return message }
        switch status {
        case 401, 403:
            return tr("err_auth")
        case 429:
            return tr("err_http_429")
        default:
            return tr("err_connection_lost")
        }
    }

    static func classifyStatus(code: Int32, detail: String) -> LiveCloudEndKind {
        if code == 11_301 || code == 11_303 || code == 429 { return .rateLimited }
        return LiveCloudEndKind.classify(code: Int(code), detail: detail)
    }

    static func serviceError(code: Int32, detail: String) -> String {
        let lower = detail.lowercased()
        if code == 11_200 || code == 401 || code == 403 || code == 45000010 || code == 45000030
            || lower.contains("auth") || lower.contains("key") || lower.contains("permission")
            || lower.contains("unauthorized") || lower.contains("forbidden") || lower.contains("resource") {
            return tr("err_auth")
        }
        if code == 11_301 || code == 11_302 || code == 11_303 || code == 429
            || lower.contains("limit") || lower.contains("quota") || lower.contains("balance") || lower.contains("arrears") {
            return tr("err_quota_or_limit")
        }
        return tr("err_service_failed")
    }

    private func end(_ error: String?, notify: Bool = true) {
        guard !closed else { return }
        closed = true; ready = false; deadline?.cancel(); deadline = nil
        pendingStartFrame = nil; pending.removeAll(); buffered = 0
        socket?.cancel(with: .normalClosure, reason: nil); socket = nil
        session?.invalidateAndCancel(); session = nil
        if notify {
            let callback = onEnd
            DispatchQueue.main.async { callback?(error) }
        }
    }
}

/// Stateful per-turn decoder for Volcengine / BytePlus Seed-LiveInterpret 2.0 24 kHz PCM output.
///
/// Official AST 2.0 `target_audio` (`format: "pcm", rate: 24000`) streams mono 32-bit IEEE 754
/// little-endian floating-point PCM (`[-1.0, 1.0]`). This decoder:
/// - Rejects compressed Ogg containers (`"OggS"`) at the start of a turn, even across <4-byte splits,
///   without false positives once PCM decoding has started.
/// - Reassembles arbitrary 1..3 byte leftovers across `TTS_RESPONSE` frames onto 4-byte sample boundaries.
/// - Converts each IEEE 754 Float32 LE sample into signed 16-bit little-endian PCM matching
///   `LiveTranslateAudioDecoder.buffer` (`Int16 / 32768.0` symmetry, `NaN -> 0`, clamped to `[-1.0, 1.0]`).
struct VolcAstFloat32PCMDecoder {
    enum ConsumeResult: Equatable {
        case pcm(Data)
        case invalidFormat
    }

    private static let oggMagic: [UInt8] = [0x4F, 0x67, 0x67, 0x53] // "OggS"

    private var tail = Data()
    private var headerChecked = false
    private var invalidFormat = false

    var hasIncompleteBytes: Bool { !tail.isEmpty }

    mutating func reset() {
        tail.removeAll(keepingCapacity: false)
        headerChecked = false
        invalidFormat = false
    }

    /// Consumes a raw `TTS_RESPONSE` payload chunk and returns any complete 16-bit LE PCM samples.
    mutating func consume(_ raw: Data) -> ConsumeResult {
        if invalidFormat { return .invalidFormat }
        guard !raw.isEmpty else { return .pcm(Data()) }

        let combined: Data
        if tail.isEmpty {
            combined = raw
        } else {
            var merged = Data(capacity: tail.count + raw.count)
            merged.append(tail)
            merged.append(raw)
            tail.removeAll(keepingCapacity: true)
            combined = merged
        }

        if !headerChecked {
            if combined.count < 4 {
                tail = combined
                return .pcm(Data())
            }
            headerChecked = true
            let isOgg = combined.withUnsafeBytes { ptr in
                ptr[0] == Self.oggMagic[0]
                    && ptr[1] == Self.oggMagic[1]
                    && ptr[2] == Self.oggMagic[2]
                    && ptr[3] == Self.oggMagic[3]
            }
            if isOgg {
                invalidFormat = true
                tail.removeAll(keepingCapacity: false)
                return .invalidFormat
            }
        }

        let completeBytes = (combined.count / 4) * 4
        if completeBytes < combined.count {
            tail = Data(combined.suffix(combined.count - completeBytes))
        }
        guard completeBytes > 0 else { return .pcm(Data()) }

        return .pcm(Self.convertAlignedFloat32LEToInt16LE(combined, byteCount: completeBytes))
    }

    /// Finalizes the turn and clears any leftover bytes. Returns `true` if 1..3 incomplete trailing bytes remained.
    mutating func finish() -> Bool {
        let incomplete = !tail.isEmpty
        tail.removeAll(keepingCapacity: false)
        return incomplete
    }

    /// Converts a single IEEE 754 Float32 sample (`[-1.0, 1.0]`) to signed 16-bit PCM.
    /// `NaN -> 0`; values outside `[-1.0, 1.0]` (including `±Inf`) clamp to `[-32768, 32767]`.
    static func floatToInt16(_ sample: Float) -> Int16 {
        guard !sample.isNaN else { return 0 }
        let clamped = min(max(Double(sample), -1.0), 1.0)
        let scaled = (clamped * 32_768.0).rounded(.toNearestOrEven)
        let bounded = min(max(scaled, Double(Int16.min)), Double(Int16.max))
        return Int16(bounded)
    }

    /// Converts `byteCount` bytes (multiple of 4) of Float32 LE PCM to Int16 LE PCM.
    static func convertAlignedFloat32LEToInt16LE(_ data: Data, byteCount: Int? = nil) -> Data {
        let count = byteCount ?? ((data.count / 4) * 4)
        let sampleCount = count / 4
        guard sampleCount > 0 else { return Data() }
        var out = Data(count: sampleCount * 2)
        data.withUnsafeBytes { src in
            out.withUnsafeMutableBytes { dst in
                for i in 0..<sampleCount {
                    let s = i * 4
                    let bits = UInt32(src[s])
                        | (UInt32(src[s + 1]) << 8)
                        | (UInt32(src[s + 2]) << 16)
                        | (UInt32(src[s + 3]) << 24)
                    let int16 = floatToInt16(Float(bitPattern: bits))
                    let u = UInt16(bitPattern: int16)
                    let d = i * 2
                    dst[d] = UInt8(u & 0xFF)
                    dst[d + 1] = UInt8(u >> 8)
                }
            }
        }
        return out
    }
}

/// Maps Seed-LiveInterpret 2.0 subtitle and TTS Protobuf events into the provider-neutral LiveTranslationSession API.
final class SeedLiveInterpretSession: LiveTranslationSession {
    var onReady: (() -> Void)?
    var onEvent: ((LiveTranslationSessionEvent) -> Void)?
    var onEnd: ((String?) -> Void)?
    var endKind: LiveCloudEndKind { client.endKind }
    var queuedAudioBytes: Int { client.queuedAudioBytes }
    var endDiagnostics: LiveEndDiagnostics { client.endDiagnostics }

    private struct TurnState {
        var id: String
        var startMS: Int = 0
        var endMS: Int = 0
        var source = ""
        var sourceDone = false
        var translation = ""
        var translationDone = false
        var audioDone = false
        var audioBytes = Data()
        var audioDecoder = VolcAstFloat32PCMDecoder()
        var audioRejected = false
        var audioReleased = false
        var replayEmitted = false
    }

    private static let maxPendingAudioBytes = 24_000 * 2 * 30

    private let client: SeedLiveInterpretClient
    private var active = false
    private var audioEnabled = false
    private var playbackTiming: LiveTranslatePlaybackTiming = .streaming
    private var playbackFailed = false
    private var revision = 0
    private var turns: [Int: TurnState] = [:]
    private var order: [Int] = []
    private var activeSourceTurn: Int?
    private var activeTranslationTurn: Int?
    private var activeTTSTurn: Int?
    private var nextSourceTurn = 0
    private var nextTranslationTurn = 0
    private var nextTTSTurn = 0
    private var previousUpdates: [String: LiveTranslationUpdate] = [:]
    private var pendingPlaybackBytes = 0

    private var hasIncompleteAudioTail: Bool {
        order.contains { turns[$0]?.audioDecoder.hasIncompleteBytes == true }
    }

    init(client: SeedLiveInterpretClient = SeedLiveInterpretClient()) {
        self.client = client
    }

    func start(configuration: LiveTranslateConfiguration, key: String, sessionID: String) throws {
        active = true
        audioEnabled = configuration.audioOutput
        playbackTiming = configuration.playbackTiming
        playbackFailed = false
        revision = 0
        turns.removeAll()
        order.removeAll()
        activeSourceTurn = nil
        activeTranslationTurn = nil
        activeTTSTurn = nil
        nextSourceTurn = 0
        nextTranslationTurn = 0
        nextTTSTurn = 0
        previousUpdates.removeAll()
        pendingPlaybackBytes = 0

        client.onSlowService = { [weak self] slow in self?.onEvent?(.slowService(slow)) }
        client.onReady = { [weak self] in
            guard let self, self.active else { return }
            self.onReady?()
        }
        client.onResponse = { [weak self] response in
            self?.consume(response)
        }
        client.onEnd = { [weak self] message in
            guard let self, self.active else { return }
            if message == nil {
                self.closeActiveTurnsOnCleanEnd()
            }
            self.publishRows()
            self.releaseReadyAudio()
            self.emitReadyReplays()
            var error = message
            if error == nil, !self.playbackFailed, self.hasIncompleteAudioTail {
                error = tr("err_audio_incomplete")
            }
            if error == nil, self.pendingPlaybackBytes > 0 {
                error = tr("err_audio_incomplete")
            }
            self.active = false
            self.onEnd?(error)
        }

        do {
            try client.connect(configuration: configuration, key: key)
        } catch {
            active = false
            throw error
        }
    }

    func append(_ pcm: Data) -> Bool { client.append(pcm) }
    func finish() { client.finish() }
    func cancel() {
        active = false
        pendingPlaybackBytes = 0
        turns.removeAll()
        order.removeAll()
        client.cancel()
    }
    func stopAutomaticPlayback() {
        playbackFailed = true
        pendingPlaybackBytes = 0
        for index in order {
            turns[index]?.audioBytes.removeAll()
            turns[index]?.audioDecoder.reset()
            if turns[index]?.audioDone == false {
                turns[index]?.audioRejected = true
            }
        }
    }

    private func ensureTurn(_ index: Int) {
        if turns[index] == nil {
            if order.count >= 200, let expired = turns.removeValue(forKey: order.removeFirst()) {
                previousUpdates.removeValue(forKey: expired.id)
                if playbackTiming == .afterFinal && !expired.audioReleased {
                    pendingPlaybackBytes = max(0, pendingPlaybackBytes - expired.audioBytes.count)
                }
            }
            turns[index] = TurnState(id: "ast-\(index)")
            order.append(index)
        }
    }

    private func consume(_ response: VolcAstTranslateResponse) {
        guard active, let event = response.event else { return }
        switch event {
        case .sourceSubtitleStart:
            if let prev = activeSourceTurn, turns[prev]?.sourceDone == false {
                turns[prev]?.sourceDone = true
            }
            nextSourceTurn += 1
            activeSourceTurn = nextSourceTurn
            ensureTurn(nextSourceTurn)
            if response.startTime > 0, turns[nextSourceTurn]?.startMS == 0 {
                turns[nextSourceTurn]?.startMS = Int(response.startTime)
            }
            if !response.text.isEmpty {
                let existing = turns[nextSourceTurn]?.source ?? ""
                turns[nextSourceTurn]?.source = VolcAstSubtitleMerger.append(existing: existing, incoming: response.text)
            }
        case .sourceSubtitleResponse:
            let turn: Int
            if let current = activeSourceTurn {
                turn = current
            } else {
                nextSourceTurn += 1
                activeSourceTurn = nextSourceTurn
                turn = nextSourceTurn
                ensureTurn(turn)
            }
            if response.startTime > 0, turns[turn]?.startMS == 0 {
                turns[turn]?.startMS = Int(response.startTime)
            }
            if !response.text.isEmpty {
                let existing = turns[turn]?.source ?? ""
                turns[turn]?.source = VolcAstSubtitleMerger.append(existing: existing, incoming: response.text)
            }
        case .sourceSubtitleEnd:
            let turn: Int
            if let current = activeSourceTurn {
                turn = current
            } else {
                nextSourceTurn += 1
                turn = nextSourceTurn
                ensureTurn(turn)
            }
            if response.startTime > 0, turns[turn]?.startMS == 0 {
                turns[turn]?.startMS = Int(response.startTime)
            }
            if response.endTime > 0 {
                turns[turn]?.endMS = Int(response.endTime)
            }
            if !response.text.isEmpty {
                turns[turn]?.source = response.text
            }
            turns[turn]?.sourceDone = true
            activeSourceTurn = nil

        case .translationSubtitleStart:
            if let prev = activeTranslationTurn, turns[prev]?.translationDone == false {
                turns[prev]?.translationDone = true
            }
            nextTranslationTurn += 1
            activeTranslationTurn = nextTranslationTurn
            ensureTurn(nextTranslationTurn)
            if response.startTime > 0, turns[nextTranslationTurn]?.startMS == 0 {
                turns[nextTranslationTurn]?.startMS = Int(response.startTime)
            }
            if !response.text.isEmpty {
                let existing = turns[nextTranslationTurn]?.translation ?? ""
                turns[nextTranslationTurn]?.translation = VolcAstSubtitleMerger.append(existing: existing, incoming: response.text)
            }
        case .translationSubtitleResponse:
            let turn: Int
            if let current = activeTranslationTurn {
                turn = current
            } else {
                nextTranslationTurn += 1
                activeTranslationTurn = nextTranslationTurn
                turn = nextTranslationTurn
                ensureTurn(turn)
            }
            if response.startTime > 0, turns[turn]?.startMS == 0 {
                turns[turn]?.startMS = Int(response.startTime)
            }
            if !response.text.isEmpty {
                let existing = turns[turn]?.translation ?? ""
                turns[turn]?.translation = VolcAstSubtitleMerger.append(existing: existing, incoming: response.text)
            }
        case .translationSubtitleEnd:
            let turn: Int
            if let current = activeTranslationTurn {
                turn = current
            } else {
                nextTranslationTurn += 1
                turn = nextTranslationTurn
                ensureTurn(turn)
            }
            if response.endTime > 0 {
                turns[turn]?.endMS = Int(response.endTime)
            }
            if !response.text.isEmpty {
                turns[turn]?.translation = response.text
            }
            turns[turn]?.translationDone = true
            activeTranslationTurn = nil

        case .ttsSentenceStart:
            if let prev = activeTTSTurn, turns[prev]?.audioDone == false {
                finishTTSTurn(prev)
            }
            nextTTSTurn += 1
            activeTTSTurn = nextTTSTurn
            ensureTurn(nextTTSTurn)
        case .ttsResponse:
            guard audioEnabled, !response.data.isEmpty else { return }
            let turn: Int
            if let current = activeTTSTurn {
                turn = current
            } else {
                nextTTSTurn += 1
                activeTTSTurn = nextTTSTurn
                turn = nextTTSTurn
                ensureTurn(turn)
            }
            consumeAudioChunk(response.data, turn: turn)
        case .ttsSentenceEnd:
            if let current = activeTTSTurn {
                finishTTSTurn(current)
                activeTTSTurn = nil
            }
        case .ttsEnded:
            if let current = activeTTSTurn {
                finishTTSTurn(current)
                activeTTSTurn = nil
            }
        default:
            return
        }

        publishRows()
        releaseReadyAudio()
        emitReadyReplays()
    }

    private func consumeAudioChunk(_ raw: Data, turn: Int) {
        guard var state = turns[turn] else { return }
        let decoded = state.audioDecoder.consume(raw)
        turns[turn] = state

        switch decoded {
        case .invalidFormat:
            turns[turn]?.audioRejected = true
            turns[turn]?.audioBytes.removeAll()
            if !playbackFailed {
                playbackFailed = true
                pendingPlaybackBytes = 0
                onEvent?(.playbackWarning(tr("err_audio_invalid_format")))
            }
            return
        case .pcm(let pcm):
            guard !pcm.isEmpty else { return }

            if turns[turn]?.audioRejected == false {
                let currentSize = turns[turn]?.audioBytes.count ?? 0
                if currentSize + pcm.count > Self.maxPendingAudioBytes {
                    turns[turn]?.audioRejected = true
                    turns[turn]?.audioBytes.removeAll()
                } else {
                    turns[turn]?.audioBytes.append(pcm)
                }
            }

            guard !playbackFailed else { return }
            if playbackTiming == .streaming {
                turns[turn]?.audioReleased = true
                onEvent?(.audio(pcm))
            } else {
                if pendingPlaybackBytes + pcm.count > Self.maxPendingAudioBytes {
                    playbackFailed = true
                    pendingPlaybackBytes = 0
                    onEvent?(.playbackWarning(tr("err_audio_pending_timeout")))
                } else {
                    pendingPlaybackBytes += pcm.count
                    onEvent?(.audioPending)
                }
            }
        }
    }

    private func finishTTSTurn(_ turn: Int) {
        guard var state = turns[turn] else { return }
        state.audioDone = true
        let hadIncompleteTail = state.audioDecoder.finish()
        if hadIncompleteTail {
            state.audioRejected = true
            state.audioBytes.removeAll()
        }
        turns[turn] = state
        if hadIncompleteTail, !playbackFailed {
            playbackFailed = true
            pendingPlaybackBytes = 0
            onEvent?(.playbackWarning(tr("err_audio_incomplete")))
        }
    }

    private func closeActiveTurnsOnCleanEnd() {
        if let turn = activeSourceTurn {
            turns[turn]?.sourceDone = true
            activeSourceTurn = nil
        }
        if let turn = activeTranslationTurn {
            turns[turn]?.translationDone = true
            activeTranslationTurn = nil
        }
        if let turn = activeTTSTurn {
            turns[turn]?.audioDone = true
            if turns[turn]?.audioDecoder.hasIncompleteBytes == true {
                if playbackTiming == .afterFinal, turns[turn]?.audioReleased == false {
                    pendingPlaybackBytes = max(0, pendingPlaybackBytes - (turns[turn]?.audioBytes.count ?? 0))
                }
                turns[turn]?.audioRejected = true
                turns[turn]?.audioBytes.removeAll()
            }
            activeTTSTurn = nil
        }
    }

    private func releaseReadyAudio() {
        guard audioEnabled, !playbackFailed, playbackTiming == .afterFinal else { return }
        for index in order {
            guard var state = turns[index] else { continue }
            if state.audioReleased || state.audioRejected { continue }
            guard state.sourceDone else { break }
            guard state.translationDone else { break }
            if !state.audioDone && !state.audioBytes.isEmpty { break }
            if !state.audioDone && !state.translation.isEmpty { break }
            state.audioReleased = true
            let pcm = state.audioBytes
            turns[index] = state
            if !pcm.isEmpty {
                pendingPlaybackBytes = max(0, pendingPlaybackBytes - pcm.count)
                onEvent?(.audio(pcm))
            }
        }
    }

    private func emitReadyReplays() {
        guard audioEnabled else { return }
        for index in order {
            guard var state = turns[index], !state.replayEmitted,
                  state.sourceDone, state.translationDone, state.audioDone else { continue }
            state.replayEmitted = true
            let pcm = state.audioBytes
            if state.audioReleased || playbackTiming == .streaming {
                state.audioBytes.removeAll()
            }
            turns[index] = state
            if !state.audioRejected, !pcm.isEmpty {
                onEvent?(.replayClip(segmentID: state.id, pcm: pcm))
            }
        }
    }

    private func publishRows() {
        for index in order {
            guard let state = turns[index] else { continue }
            guard !state.source.isEmpty || !state.translation.isEmpty else { continue }
            var update = LiveTranslationUpdate(
                segmentID: state.id,
                startSample: state.startMS * 16,
                endSample: state.endMS * 16,
                source: state.source,
                translation: state.translation,
                revision: 0,
                sourceDone: state.sourceDone,
                translationDone: state.translationDone,
                committed: state.translationDone
            )
            guard previousUpdates[state.id] != update else { continue }
            previousUpdates[state.id] = update
            revision += 1
            update.revision = revision
            onEvent?(.update(update))
        }
    }
}
