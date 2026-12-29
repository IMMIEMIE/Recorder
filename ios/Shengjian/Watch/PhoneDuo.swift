import Foundation
import Observation

/// The paired phone grants exactly one microphone a turn. Its identity determines the
/// language direction, even if the recognizer hears just a name or a number.
@MainActor @Observable
final class PhoneDuo {
    private let link: DuoLink
    private let speech: ContinuousSpeech
    private let audio = TranslationAudio()
    private let defaults: UserDefaults
    private let capture: (@MainActor () async throws -> Void)?
    private let library: SessionLibrary
    private let reader: DuoReading
    private var playback = DuoPlaybackHistory()
    private let translator: DuoTranslating?
    @ObservationIgnored var resolveService: (() throws -> DuoService)?
    @ObservationIgnored var makeEngine: () -> TranslationEngine = { TranslationEngine() }
    @ObservationIgnored lazy var playPCM: (Data, Float) -> Bool = { [weak self] data, volume in
        self?.audio.play(data, volume: volume) ?? false
    }
    @ObservationIgnored private var service: DuoService?
    @ObservationIgnored private var live: DuoLiveTurn?
    var startError = ""
    var offline: Bool {
        didSet {
            startError = ""
            defaults.set(offline, forKey: "duo.localOnly")
        }
    }
    private var translationWorker: Task<Void, Never>?
    private var preparation: Task<Void, Never>?
    private var deadline: Task<Void, Never>?
    private var captionFlush: Task<Void, Never>?
    private var audioGap: Task<Void, Never>?
    // Only the current recognition segment can be revised. Earlier segments
    // are already in history and may still have translations in flight.
    // The queue holds line IDs, not copies of evolving speech hypotheses.
    private var segmentStart = 0
    private var carry = ""
    private var submitted = 0
    private var hasCommittedText = false
    private var recognitionDone = false
    private var pending: [UUID] = []
    private var translationDeadline: Task<Void, Never>?

    // Translation can complete before on-device recognition confirms the source. Interrupted
    // drafts can remain visible for the conversation but must not reach session history.
    private var unconfirmedSources = Set<UUID>()
    private var nextPacket = 0
    private var started = Date()
    private var turnOffset: Int64 = 0
    private var lastPublished = Date.distantPast
    private var recentIDs: [UUID] = []
    private(set) var watchStatus: WatchStatus = .checking
    private var suspended = false
    // A change of companion permanently isolates the old conversation. It
    // remains readable on this phone, but a new watch gets an empty session.
    private var isolatedReply: DuoSnapshot?
    var reviewing: Bool { isolatedReply != nil }
    var reachable: Bool { !suspended && !reviewing && watchStatus == .connected }
    var outgoing: DuoSnapshot {
        if let isolatedReply { return isolatedReply }
        if suspended && active { return DuoSnapshot(sessionID: state.sessionID, revision: state.revision) }
        return state
    }
    private(set) var state = DuoSnapshot()
    private(set) var translation: GraphTranslationJob?
    private(set) var level: Float = 0
    var readIncoming: Bool {
        didSet {
            defaults.set(readIncoming, forKey: "duo.readIncoming")
            if !readIncoming {
                reader.stop()
                audio.stopPlayback()
            } else if state.speaker == .watch {
                requestAudio()
            }
        }
    }
    var active: Bool { state.stage != .inactive }
    var listening: Bool { state.stage == .listening }
    // Starting a session still requires a connected watch. A transient loss
    // after handoff must not lock the phone out of its own local recognizer.
    var phoneCanSpeak: Bool { !suspended && !reviewing && state.stage == .ready }

    init(library: SessionLibrary, speech: TurnRecognizer, link: DuoLink,
         translator: DuoTranslating?, defaults: UserDefaults = .standard,
         voice: DuoReading? = nil, capture: (@MainActor () async throws -> Void)? = nil) {
        self.reader = voice ?? DuoVoice()
        self.translator = translator
        self.capture = capture
        self.library = library
        self.speech = ContinuousSpeech(engine: speech)
        self.link = link
        self.defaults = defaults
        offline = defaults.bool(forKey: "duo.localOnly")
        readIncoming = defaults.bool(forKey: "duo.readIncoming")
        link.onWatchStatus = { [weak self] status in self?.connection(status) }
        link.onPacket = { [weak self] message in self?.receive(message) }
        link.replyState = { [weak self] in self?.outgoing }
        link.onWatchAudioChanged = { [weak self] enabled in
            guard let self, self.state.speaker == .phone else { return }
            if enabled { self.requestAudio() }
            else { self.link.discardPlayback() }
        }
        link.onPlaybackFailure = { [weak self] in
            guard let self, self.state.audioTurnID != nil else { return }
            self.live?.playbackFailed = true
            self.state.message = tr("err_audio_incomplete")
            self.publish()
        }
        audio.onPCM = { [weak self] data in
            guard let self, self.state.speaker == .phone, self.listening else { return }
            self.append(data)
        }
        audio.onLevel = { [weak self] value in self?.level = value }
        audio.onError = { [weak self] message in
            guard let self, self.state.speaker == .phone else { return }
            self.interrupt(message)
        }
    }

    func activate() { link.activate() }

    func retryConnection() {
        guard !suspended, !reviewing else { return }
        link.requestUpdate(force: true)
    }

    func suspend() {
        guard !suspended else { return }
        suspended = true
        guard active, !reviewing else { return }
        stopOutput()
        if listening { finishSpeaking() }
        else if state.stage == .preparing { abort() }
        else { publish() }
    }

    func resume() {
        guard suspended else { return }
        suspended = false
        if active && !reviewing { publish() }
    }

    func connection(_ ready: Bool) {
        connection(ready ? .connected : .waiting)
    }

    func connection(_ status: WatchStatus) {
        guard status != watchStatus else { return }
        let previouslyConnected = reachable
        watchStatus = status
        if reachable {
            publish()
        } else if active && (status == .checking || status == .unpaired || status == .unsupported) {
            guard !reviewing else { return }
            if state.lines.isEmpty { close(); return }
            isolatedReply = DuoSnapshot()
            stopOutput()
            if listening { finishSpeaking() }
            else if state.stage == .preparing { abort() }
        } else if active && previouslyConnected {
            if state.speaker == .watch && state.stage != .processing { interrupt(tr("w_dropped")) }
            stopOutput()
        }
    }

    func begin(watch: String, phone: String) {
        let supported = LiveTranslateConfiguration.languages.map(\.0)
        guard !active, reachable, watch != phone, supported.contains(watch), supported.contains(phone),
              library.recordingID == nil else { return }
        startError = ""
        do {
            if offline { service = nil }
            else {
                guard let resolveService else { throw AIError.message(tr("err_missing_api_key")) }
                service = try resolveService()
            }
        } catch {
            startError = error.localizedDescription
            return
        }
        state = DuoSnapshot(watchLanguage: watch, phoneLanguage: phone, stage: .ready)
        state.serviceName = service?.configuration.profile.name
        state.providerAudio = service?.configuration.profile.supportsSpeechOutput
        started = Date()
        recentIDs = []
        publish()
    }

    func close() {
        guard active else { return }
        if service == nil, !recognitionDone, state.turnID != nil { save(state.lines.dropFirst(segmentStart).filter(\.final)) }
        resetTurn()
        service = nil
        translator?.cancel()
        stopOutput()
        library.finish()
        let endedID = reviewing ? nil : state.sessionID
        isolatedReply = nil
        unconfirmedSources.removeAll()
        state = DuoSnapshot(endedSessionID: endedID)
        publish()
    }

    func tapPhone() {
        if listening && state.speaker == .phone { finishSpeaking() }
        else if phoneCanSpeak { start(.phone, id: UUID()) }
    }

    func receive(_ packet: DuoPacket) {
        guard reachable else { return }
        switch packet {
        case .hello:
            break // The transport replies with the latest snapshot.
        case .start(let id):
            guard state.stage == .ready, !recentIDs.contains(id) else { publish(); return }
            start(.watch, id: id)
        case .audio(let id, let sequence, let data):
            guard ownsWatchTurn(id), listening else { return }
            // A lost ACK can cause a whole batch to be sent twice.
            if sequence >= 0 && sequence < nextPacket { return }
            guard sequence == nextPacket, !data.isEmpty, data.count.isMultiple(of: 2),
                  data.count <= 8_000 else { interrupt(tr("w_dropped")); return }
            nextPacket += 1
            monitorAudio(id)
            append(data)
        case .end(let id, let count):
            guard ownsWatchTurn(id), listening else { return }
            guard count == nextPacket, nextPacket > 0 else { interrupt(tr("w_dropped")); return }
            finishSpeaking()
        case .cancel(let id):
            guard ownsWatchTurn(id), state.stage != .processing else { return }
            abort()
        case .snapshot, .playback:
            break
        }
    }

    private func ownsWatchTurn(_ id: UUID) -> Bool { state.speaker == .watch && state.turnID == id }

    private func start(_ side: DuoSide, id: UUID) {
        if side == .phone {
            reader.stop()
            audio.stopPlayback()
        }
        link.discardPlayback()
        state.audioTurnID = side == .phone && state.providerAudio == true ? id : nil
        state.message = ""
        state.speaker = side
        state.turnID = id
        segmentStart = state.lines.count
        state.stage = .preparing
        recentIDs.append(id)
        if recentIDs.count > 100 { recentIDs.removeFirst() }
        turnOffset = Int64(max(0, Date().timeIntervalSince(started)) * 1000)
        nextPacket = 0
        publish()
        let language = side == .watch ? state.watchLanguage : state.phoneLanguage
        setDeadline(id, seconds: 35)
        if let service {
            startLive(service, side: side, id: id)
            return
        }
        preparation = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.speech.start(language: language, partial: { [weak self] text in
                    guard let self else { return }
                    self.update(id, text: text, progress: self.speech.usesModelFinals ? .modelDraft : .draft)
                }, committed: { [weak self] text, durationMs, boundary in
                    guard let self, self.state.turnID == id else { return }
                    switch boundary {
                    case .model: self.update(id, text: text, progress: .modelFinal)
                    case .recognition: self.update(id, text: text, progress: .segment)
                    case .rollover: self.update(id, text: text, progress: .rollover)
                    }
                    self.turnOffset += durationMs
                    self.publish()
                }, ended: { [weak self] result in
                    self?.recognized(id, result)
                })
                try await self.openMicrophone(side, id: id)
            } catch {
                guard self.state.turnID == id, !Task.isCancelled else { return }
                self.abort(error.localizedDescription)
            }
        }
    }

    private func openMicrophone(_ side: DuoSide, id: UUID) async throws {
        try Task.checkCancellation()
        guard state.turnID == id, state.stage == .preparing else { return }
        if side == .phone {
            if let capture { try await capture() }
            else { try await audio.start(source: .microphone, bluetooth: false, speech: false) }
        }
        try Task.checkCancellation()
        guard state.turnID == id, state.stage == .preparing else { return }
        state.stage = .listening
        deadline?.cancel()
        deadline = nil
        if side == .watch { monitorAudio(id) }
        publish()
    }

    private func append(_ pcm: Data) {
        if let live { live.engine.append(pcm) }
        else { speech.append(pcm) }
    }

    // Reachability may stay true if the watch sleeps or loses the start reply.
    // Only missing packets time out. Silence still produces valid PCM frames.
    private func monitorAudio(_ id: UUID) {
        audioGap?.cancel()
        audioGap = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(9)) } catch { return }
            guard let self, self.ownsWatchTurn(id), self.listening else { return }
            self.interrupt(tr("w_dropped"))
        }
    }

    private func setDeadline(_ id: UUID, seconds: Int) {
        deadline?.cancel()
        deadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            guard let self, self.state.turnID == id else { return }
            if self.live != nil { self.abort(tr("duo_timeout")) }
            else if self.state.stage == .processing {
                self.recognized(id, .failure(AIError.message(tr("duo_timeout"))))
            } else { self.interrupt(tr("duo_timeout")) }
        }
    }

    private enum Progress { case modelDraft, modelFinal, draft, segment, rollover, end }

    private func update(_ id: UUID, text: String, progress: Progress) {
        guard state.turnID == id, let side = state.speaker, !recognitionDone else { return }
        let finished = progress != .draft && progress != .modelDraft
        let old = Array(state.lines.dropFirst(segmentStart))
        let chunks: (lines: [String], readyCount: Int)
        if progress == .modelDraft || progress == .modelFinal {
            // Volatile punctuation in the long-form model is preview-only.
            // The model's final phrase is one translation job.
            chunks = ([DuoSentences.join(carry, text)], progress == .modelFinal ? 1 : 0)
        } else {
            var source = text.isEmpty ? "" : DuoSentences.join(carry, text)
            // Dictation may add a period only because we ended its input
            // at the request limit. Carry the unfinished tail across that cut.
            if progress == .rollover, let prior = old.last, submitted < old.count,
               let last = source.last, ".。".contains(last), prior.original.last != last,
               DuoSentences.sameContent(old.map(\.original).joined(separator: " "), source) {
                source.removeLast()
            }
            chunks = DuoSentences.segment(source, finished: finished && progress != .rollover,
                                          provisionalEnding: progress == .draft && speech.provisionalEnding)
        }
        var lines = old
        if !chunks.lines.isEmpty {
            lines = chunks.lines.enumerated().map { index, sentence in
                let previous = index < old.count ? old[index] : nil
                if var previous, index < chunks.readyCount,
                   DuoSentences.sameContent(previous.original, sentence) {
                    previous.original = sentence
                    return previous
                }
                return DuoLine(id: previous?.id ?? UUID(), speaker: side, original: sentence,
                               translation: "", final: false, turnID: id)
            }
        }
        let readyCount = chunks.lines.isEmpty && finished && progress != .rollover
            ? lines.count : chunks.readyCount
        guard finished || (!chunks.lines.isEmpty && (old != lines || readyCount != submitted)) else { return }
        submitted = finished ? 0 : readyCount
        state.lines.replaceSubrange(segmentStart..., with: lines)
        if !chunks.lines.isEmpty {
            unconfirmedSources.subtract(old.map(\.id))
            // A real rollover confirms its text even when its last sentence needs more context.
            if !finished { unconfirmedSources.formUnion(lines.map(\.id)) }
        }
        recognitionDone = progress == .end
        // Recompute just the revisable tail. A new segment must not cancel
        // an earlier translation even if recognition is several rows ahead.
        let currentIDs = Set(old.map(\.id))
        let previousJobs = pending.prefix { !currentIDs.contains($0) }
        let queue = lines.prefix(readyCount).filter { !$0.final && $0.failed != true }
        if previousJobs.isEmpty, let job = translation,
           queue.first?.id != pending.first ||
            !DuoSentences.sameContent(queue.first?.original ?? "", job.texts.first ?? "") {
            clearJob()
        }
        pending = Array(previousJobs) + queue.map(\.id)
        if finished {
            // As in the Mac translation planner, an audio window ending
            // mid-sentence leaves its tail open under the same subtitle ID.
            let sealed = Array(lines.prefix(readyCount))
            save(sealed)
            if !sealed.isEmpty { hasCommittedText = true }
            segmentStart += sealed.count
            carry = lines.dropFirst(readyCount).first?.original ?? ""
            trimHistory()
        }
        advanceQueue()
        if !finished { publishDraft(id) }
    }

    // Coalesce rapid partials, including the last one before a pause. A poll
    // for the same revision only returns a short acknowledgement.
    private func publishDraft(_ id: UUID) {
        let delay = 0.20 - Date().timeIntervalSince(lastPublished)
        guard delay > 0 else { publish(); return }
        guard captionFlush == nil else { return }
        captionFlush = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(min(0.20, delay))) } catch { return }
            guard let self, self.state.turnID == id else { return }
            self.publish()
        }
    }

    private func finishSpeaking() {
        guard listening, let id = state.turnID else { return }
        audioGap?.cancel()
        // stopCapture flushes the last partial microphone block to onPCM.
        if state.speaker == .phone { audio.stopCapture() }
        guard state.turnID == id, listening else { return }
        state.stage = .processing
        if let live {
            setDeadline(id, seconds: 30)
            publish()
            live.engine.stop()
            return
        }
        // Stop may coincide with a handover. Allow both recognition
        // requests to return their final text before the watchdog fires.
        setDeadline(id, seconds: 12)
        publish()
        speech.finish()
    }

    private func recognized(_ id: UUID, _ result: Result<String, Error>) {
        guard state.turnID == id, !recognitionDone else { return }
        state.stage = .processing
        deadline?.cancel()
        audioGap?.cancel()
        audio.stop()
        let text: String
        switch result {
        case .failure(let error):
            guard hasCommittedText || state.lines.count > segmentStart else { abort(error.localizedDescription); return }
            state.message = error.localizedDescription
            text = "" // finish with the last usable hypothesis
        case .success(let value):
            text = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty || hasCommittedText || state.lines.count > segmentStart else { abort(tr("turn_speech_empty")); return }
        }
        update(id, text: text, progress: .end)
        publish()
    }

    private func advanceQueue() {
        guard translation == nil else { return }
        guard let first = pending.first else {
            guard recognitionDone else { return } // still listening for the next sentence
            resetTurn()
            return
        }
        guard let line = state.lines.first(where: { $0.id == first }) else { return }
        let from = line.speaker == .watch ? state.watchLanguage : state.phoneLanguage
        let to = line.speaker == .watch ? state.phoneLanguage : state.watchLanguage
        // Distinct attempt IDs reject late callbacks after a correction, timeout or retry.
        let attempt = UUID()
        let job = GraphTranslationJob(id: attempt, texts: [line.original], source: Self.code(from),
                                      target: Self.code(to), ai: false, automatic: true)
        translation = job
        if let translator {
            translationWorker = Task { [weak self] in
                let result: Result<GraphTranslationOutput, Error>
                do { result = .success(try await translator.translate(job)) }
                catch { result = .failure(error) }
                guard !Task.isCancelled, self?.translation?.id == attempt else { return }
                self?.translationWorker = nil
                self?.translated(attempt, result)
            }
        }
        translationDeadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(25)) } catch { return }
            self?.translated(attempt, .failure(AIError.message(tr("duo_timeout"))))
        }
    }

    func translated(_ id: UUID, _ result: Result<GraphTranslationOutput, Error>) {
        guard translation?.id == id, let first = pending.first,
              let index = state.lines.firstIndex(where: { $0.id == first }) else { return }
        clearJob()
        pending.removeFirst()
        do {
            let answer = try result.get()
            guard let text = answer.translations.first?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty else { throw AIError.message(tr("gt_response")) }
            state.lines[index].translation = text
            state.lines[index].final = true
            if state.lines[index].speaker == .watch,
               playback.claim(state.lines[index], sessionID: state.sessionID),
               readIncoming, reachable {
                speak(text)
            }
        } catch {
            let message = error.localizedDescription
            state.lines[index].failed = true
            state.message = [tr("gt_unavailable"), tr("gt_install"), tr("gt_download")].contains(message)
                ? tr("duo_download") : message
        }
        if index < segmentStart || recognitionDone {
            save([state.lines[index]])
            trimHistory()
        }
        advanceQueue()
        publish()
    }

    func retryTranslation(_ id: UUID) {
        guard service == nil, !suspended, !reviewing, state.stage == .ready,
              let index = state.lines.firstIndex(where: { $0.id == id }),
              state.lines[index].failed == true else { return }
        reader.stop()
        state.message = ""
        state.lines[index].failed = nil
        state.stage = .processing
        recognitionDone = true
        pending = [id]
        advanceQueue()
        publish()
    }

    private func clearJob() {
        if let worker = translationWorker {
            worker.cancel()
            translationWorker = nil
            translator?.cancel()
        }
        translationDeadline?.cancel()
        translationDeadline = nil
        translation = nil
    }

    private func save(_ lines: [DuoLine]) {
        let lines = lines.filter { !unconfirmedSources.contains($0.id) }
        guard !lines.isEmpty else { return }
        if library.recordingID == nil {
            library.selectedID = nil
            library.begin(targetLanguage: nil)
        }
        library.update(rows: lines.map { line in
            let incoming = line.speaker == .watch
            return LiveRow(id: line.id.uuidString, startMs: turnOffset, source: line.original,
                           translation: line.translation, sourceDone: true, translationDone: line.final,
                           committed: true, speaker: incoming ? "A" : "B",
                           sourceLanguage: incoming ? state.watchLanguage : state.phoneLanguage,
                           targetLanguage: incoming ? state.phoneLanguage : state.watchLanguage)
        })
    }

    func replay(_ text: String) {
        guard service == nil, !suspended, state.stage == .ready else { return }
        reader.stop()
        speak(text)
    }

    private func speak(_ text: String) {
        if !reader.speak(text, language: state.phoneLanguage) {
            state.message = tr("graph_no_voice")
        }
    }

    private func interrupt(_ message: String) {
        let hasInput = state.speaker == .watch ? nextPacket > 0 : hasCommittedText || state.lines.count > segmentStart
        guard listening, hasInput else { abort(message); return }
        // Never append across a gap. Finalize only the contiguous prefix received.
        state.message = message
        finishSpeaking()
    }

    func abort(_ message: String = "") {
        guard active else { return }
        stopOutput()
        if let live {
            state.audioTurnID = nil
            state.lines.removeAll { $0.turnID == live.id && !$0.final }
            resetTurn()
            state.message = message
            publish()
            return
        }
        let unresolved = Set(pending)
        for i in 0..<segmentStart where unresolved.contains(state.lines[i].id) {
            state.lines[i].failed = true
        }
        if !recognitionDone, state.turnID != nil {
            let completed = state.lines.dropFirst(segmentStart).filter(\.final)
            state.lines.replaceSubrange(segmentStart..., with: completed)
            save(completed)
        }
        resetTurn()
        state.message = message
        publish()
    }

    // Keep unresolved translations reachable by ID even when the UI window
    // fills up. SessionLibrary retains the full, ordered conversation.
    private func trimHistory() {
        guard state.lines.count > 200 else { return }
        let earliest = pending.first.flatMap { id in state.lines.firstIndex { $0.id == id } }
        let count = min(state.lines.count - 200, segmentStart, earliest ?? segmentStart)
        guard count > 0 else { return }
        unconfirmedSources.subtract(state.lines.prefix(count).map(\.id))
        state.lines.removeFirst(count)
        segmentStart -= count
    }

    private func resetTurn(keepPlayback: Bool = false) {
        live = nil
        state.turnID = nil
        state.speaker = nil
        state.stage = .ready
        preparation?.cancel()
        preparation = nil
        deadline?.cancel()
        deadline = nil
        audioGap?.cancel()
        audioGap = nil
        captionFlush?.cancel()
        captionFlush = nil
        carry = ""
        submitted = 0
        clearJob()
        pending.removeAll()
        recognitionDone = false
        hasCommittedText = false
        if state.lines.count > 200 { state.lines.removeFirst(state.lines.count - 200) }
        segmentStart = state.lines.count
        speech.cancel()
        if keepPlayback { audio.stopCapture() }
        else { audio.stop() }
        level = 0
    }

    private static func code(_ language: String) -> String { language == "zh" ? "zh-Hans" : language }

    private func publish() {
        captionFlush?.cancel()
        captionFlush = nil
        lastPublished = Date()
        state.revision += 1
        if watchStatus == .connected && !reviewing { link.send(.snapshot(outgoing.wireValue)) }
    }
}

// MARK: - Shared live translation service
private extension PhoneDuo {
    func stopOutput() {
        reader.stop()
        audio.stopPlayback()
        link.discardPlayback()
    }

    func startLive(_ service: DuoService, side: DuoSide, id: UUID) {
        let turn = DuoLiveTurn(engine: makeEngine(), id: id, side: side, offset: turnOffset, prefix: state.lines)
        live = turn
        let config = service.direction(side, in: state, readIncoming: side == .phone ? link.watchWantsAudio : readIncoming)
        turn.requestedAudio = config.audioOutput
        turn.engine.onChange = { [weak self, weak turn] in
            guard let self, let turn, self.live === turn else { return }
            self.liveChanged(turn)
        }
        turn.engine.onPCM = { [weak self, weak turn] data in
            guard let self, let turn, self.live === turn, self.reachable,
                  turn.requestedAudio, !turn.playbackFailed else { return }
            if side == .phone {
                self.link.sendPlayback(data, sessionID: self.state.sessionID, turnID: id)
            } else if self.readIncoming, !self.playPCM(data, config.volume) {
                turn.playbackFailed = true
                self.state.message = tr("err_playback_start_failed")
                self.publish()
            }
        }
        turn.engine.onDiagnostic = { [weak turn] profile, details, message in
            guard let turn else { return }
            ErrorLogStore.shared.record(profile: profile, diagnostics: details, secret: service.key,
                category: turn.engine.error.isEmpty ? "session_interrupted" : "session_error",
                message: message, params: ["targetLanguage": config.language,
                                          "audioOutput": String(turn.requestedAudio), "dialogue": "true"])
        }
        turn.engine.start(configuration: config, key: service.key, autoReconnect: service.reconnect)
    }

    // Mute the receiver immediately without interrupting an utterance. Only
    // a change from subtitles-only to speech requires a new provider stream.
    func requestAudio() {
        guard let live, !live.requestedAudio, state.providerAudio == true,
              state.stage == .preparing || listening else { return }
        live.requestedAudio = true
        live.engine.setDialogueAudio(true)
    }

    func liveChanged(_ turn: DuoLiveTurn) {
        turn.update(&state, library: library)
        switch turn.engine.state {
        case .idle:
            if turn.side == .phone { link.finishPlayback() }
            resetTurn(keepPlayback: true)
            publish()
        case .recording where state.stage == .preparing && preparation == nil:
            // A slow handshake must not discard the beginning of a sentence.
            // Grant the microphone only after the provider is ready.
            let id = turn.id, side = turn.side
            preparation = Task { [weak self] in
                guard let self else { return }
                do { try await self.openMicrophone(side, id: id) }
                catch {
                    guard self.state.turnID == id, !Task.isCancelled else { return }
                    self.abort(error.localizedDescription)
                }
            }
        default:
            publishDraft(turn.id)
        }
    }
}
