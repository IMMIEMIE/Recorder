import Foundation

/// Provider-neutral cumulative text. Revisions belong to one segment within one session.
struct LiveTranslationUpdate: Equatable {
    var segmentID: String
    var startSample: Int
    var endSample: Int
    var source: String?
    var translation: String
    var revision: Int
    var sourceDone: Bool
    var translationDone: Bool
    var committed: Bool
    var incomplete = false
}

enum LiveTranslationSessionEvent {
    case update(LiveTranslationUpdate)
    case pendingTranslation(id: String, text: String?)
    case speech(item: String, started: Bool)
    case audio(Data)
    case audioPending
    case replayClip(segmentID: String, pcm: Data)
    case playbackWarning(String)
    case slowService(Bool)
    case untranslatedAudio(startSample: Int, endSample: Int)
}

/// Transport facts about why a cloud connection ended, for the local error log only (docs/ERROR-LOG.md).
/// `reason` is raw server or transport text and must go through ErrorLogRedactor before it is stored.
struct LiveEndDiagnostics: Equatable {
    var httpStatus: Int?
    var closeCode: Int?
    var serviceCode = ""
    var traceID = ""
    var reason = ""

    /// The handshake response's status, trace header and the socket's close code and reason.
    static func socket(_ socket: URLSessionWebSocketTask?) -> LiveEndDiagnostics {
        let response = socket?.response as? HTTPURLResponse
        let code = socket?.closeCode.rawValue ?? 0
        let trace = ["X-Tt-Logid", "X-Request-Id", "X-Dashscope-Request-Id", "X-Goog-Request-Id"]
            .lazy.compactMap { response?.value(forHTTPHeaderField: $0) }.first ?? ""
        return LiveEndDiagnostics(httpStatus: response?.statusCode, closeCode: code == 0 ? nil : code, traceID: trace,
                                  reason: socket?.closeReason.flatMap { String(data: $0, encoding: .utf8) } ?? "")
    }
}

/// Control and callbacks are main-thread-owned; audio append is safe on the capture queue.
protocol LiveTranslationSession: AnyObject {
    var queuedAudioBytes: Int { get }
    var endKind: LiveCloudEndKind { get }
    var endDiagnostics: LiveEndDiagnostics { get }
    var onReady: (() -> Void)? { get set }
    var onEvent: ((LiveTranslationSessionEvent) -> Void)? { get set }
    var onEnd: ((String?) -> Void)? { get set }
    func start(configuration: LiveTranslateConfiguration, key: String, sessionID: String) throws
    func append(_ pcm: Data) -> Bool
    func finish()
    func cancel()
    func stopAutomaticPlayback()
    func updateLanguage(_ configuration: LiveTranslateConfiguration, completion: @escaping (Bool) -> Void) -> Bool
}

extension LiveTranslationSession {
    var endKind: LiveCloudEndKind { .other }
    var endDiagnostics: LiveEndDiagnostics { .init() }
    func stopAutomaticPlayback() {}
    func updateLanguage(_ configuration: LiveTranslateConfiguration, completion: @escaping (Bool) -> Void) -> Bool { false }
}

/// Keeps the cloud wire protocol and its source/output association rules out of AppModel.
final class QwenLiveTranslationSession: LiveTranslationSession {
    var queuedAudioBytes: Int { client.queuedAudioBytes }
    func updateLanguage(_ configuration: LiveTranslateConfiguration, completion: @escaping (Bool) -> Void) -> Bool {
        client.update(configuration, completion: completion)
    }
    var onReady: (() -> Void)?
    var onEvent: ((LiveTranslationSessionEvent) -> Void)?
    var onEnd: ((String?) -> Void)?
    var endKind: LiveCloudEndKind { client.endKind }
    var endDiagnostics: LiveEndDiagnostics { client.endDiagnostics }
    private let client: LiveTranslateClient
    private var events = LiveTranslateEvents()
    private var playback = LiveTranslatePlaybackQueue(timing: .streaming)
    private var replay = LiveTranslateReplayCache()
    private var revision = 0
    private var previousUpdates: [String: LiveTranslationUpdate] = [:]
    private var pending: [String: String] = [:]
    private var audioEnabled = false
    private var playbackFailed = false
    private var active = false

    init(client: LiveTranslateClient = LiveTranslateClient()) { self.client = client }

    func start(configuration: LiveTranslateConfiguration, key: String, sessionID: String) throws {
        active = true; audioEnabled = configuration.audioOutput
        events = LiveTranslateEvents(); replay = LiveTranslateReplayCache()
        playback = LiveTranslatePlaybackQueue(timing: configuration.playbackTiming)
        playbackFailed = false; revision = 0; previousUpdates.removeAll(); pending.removeAll()
        client.onSlowService = { [weak self] slow in self?.onEvent?(.slowService(slow)) }
        client.onReady = { [weak self] in guard let self, self.active else { return }; self.onReady?() }
        client.onEvent = { [weak self] event in self?.consume(event) }
        client.onEnd = { [weak self] message in
            guard let self, self.active else { return }
            self.publishRows()
            for (id, part) in self.events.unmatchedOutputs {
                self.revision += 1
                self.onEvent?(.update(.init(segmentID: "unmatched:" + id, startSample: 0, endSample: 0,
                    source: nil, translation: part.text, revision: self.revision, sourceDone: part.done,
                    translationDone: part.done, committed: part.done, incomplete: true)))
            }
            var error = message
            if error == nil, self.playback.hasIncompleteSample { error = tr("err_audio_incomplete") }
            if error == nil, self.playback.hasPendingAudio { error = tr("err_audio_incomplete") }
            if error == nil, self.events.hasUnmatchedOutput { error = tr("err_translation_incomplete") }
            self.active = false; self.onEnd?(error)
        }
        do { try client.connect(configuration: configuration, key: key) }
        catch { active = false; throw error }
    }

    private func consume(_ event: [String: Any]) {
        guard active else { return }
        if let type = event["type"] as? String {
            let item = event["item_id"] as? String ?? ""
            switch type {
            case "input_audio_buffer.speech_started": onEvent?(.speech(item: item, started: true))
            case "input_audio_buffer.speech_stopped", "conversation.item.input_audio_transcription.completed":
                onEvent?(.speech(item: item, started: false))
            default: break
            }
        }
        let type = event["type"] as? String ?? ""
        if !type.hasPrefix("response.audio.") {
            events.apply(event)
            // Text can arrive before conversation.item.created. Show it without letting
            // the history recorder commit a row that is about to acquire a source ID.
            if type.hasPrefix("response.") || type == "conversation.item.created" {
                let unmatched = Dictionary(uniqueKeysWithValues: events.unmatchedOutputs.map { ($0.0, $0.1.text) })
                for id in pending.keys where unmatched[id] == nil {
                    onEvent?(.pendingTranslation(id: id, text: nil))
                }
                for (id, text) in unmatched where pending[id] != text {
                    onEvent?(.pendingTranslation(id: id, text: text))
                }
                pending = unmatched
            }
            publishRows()
        }
        guard audioEnabled else { return }
        for (id, pcm) in replay.consume(event, transcripts: events) { onEvent?(.replayClip(segmentID: id, pcm: pcm)) }
        guard !playbackFailed else { return }
        do {
            for pcm in try playback.consume(event, transcripts: events) { onEvent?(.audio(pcm)) }
            if playback.hasPendingAudio { onEvent?(.audioPending) }
        }
        catch { playbackFailed = true; onEvent?(.playbackWarning(error.localizedDescription)) }
    }

    private func publishRows() {
        if previousUpdates.count > 256 { previousUpdates = previousUpdates.filter { events.rows[$0.key] != nil } }
        for id in events.order {
            guard let row = events.rows[id] else { continue }
            let translated = events.translation(for: row)
            guard !row.source.text.isEmpty || !translated.text.isEmpty else { continue }
            var update = LiveTranslationUpdate(segmentID: id, startSample: Int(row.seconds * 16000), endSample: row.endSample,
                source: row.source.text, translation: translated.text, revision: 0,
                sourceDone: row.source.done, translationDone: translated.done, committed: translated.done)
            guard previousUpdates[id] != update else { continue }
            previousUpdates[id] = update; revision += 1; update.revision = revision
            onEvent?(.update(update))
        }
    }

    func append(_ pcm: Data) -> Bool { client.append(pcm) }
    func finish() { client.finish() }
    func cancel() { active = false; client.cancel() }
    func stopAutomaticPlayback() {
        playbackFailed = true
        playback = LiveTranslatePlaybackQueue(timing: .streaming)
    }
}
