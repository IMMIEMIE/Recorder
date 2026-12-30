import Foundation
import Network

/// One recording owns one capture clock and one or two independently recoverable connections.
/// All callbacks from the provider adapters are delivered on the main queue.
@MainActor
final class TranslationEngine {
    enum State { case idle, connecting, recording, reconnecting, finishing }
    typealias SessionFactory = (LiveServiceProfile) throws -> LiveTranslationSession

    var onChange: (() -> Void)?
    var onPCM: ((Data) -> Void)?
    var onStopPlayback: (() -> Void)?
    var onDiagnostic: ((LiveServiceProfile, LiveEndDiagnostics, String) -> Void)?
    var onTestDiagnostic: ((LiveServiceProfile, LiveEndDiagnostics, String, String) -> Void)?
    private(set) var state: State = .idle
    private(set) var rows: [LiveRow] = []
    private(set) var trimmed = false
    private(set) var notice = ""
    private(set) var error = ""
    private(set) var status = ""
    private(set) var slowNetwork = false
    private(set) var slowService = false

    #if DEBUG
    static let allowLocalhost = true
    #else
    static let allowLocalhost = false
    #endif

    private final class Lane {
        let side: Int
        let dialogue: DialogueTurns?
        var config: LiveTranslateConfiguration
        var transport: LiveTranslationSession?
        var epoch = UUID().uuidString
        var state: State = .connecting
        var retryAt: Int64?
        var connectedAt: Int64?
        var attempts = 0
        var limits = 0
        var reason = ""
        var slow = false
        var timeline = AudioTimeline()
        var pressure = UploadPressure()
        var gap: LiveHandoffAudio
        var blockedSince: Int64?
        var speaking = Set<String>()
        var targets: [String: String] = [:]
        var targetOrder: [String] = []
        var awaitingLanguage: String?
        var ackDeadline: Int64 = 0
        var switchMarker = false
        var finishAfterGap = false

        init(side: Int, dialogue: DialogueTurns?, config: LiveTranslateConfiguration, planned: Bool) {
            self.side = side
            self.dialogue = dialogue
            self.config = config
            self.gap = LiveHandoffAudio(planned ? .languageSwitch : .recovery)
        }

        func close() {
            transport?.cancel()
            transport = nil
            retryAt = nil
            state = .idle
            slow = false
            speaking.removeAll()
            targets.removeAll()
            targetOrder.removeAll()
            blockedSince = nil
            awaitingLanguage = nil
            pressure = UploadPressure()
        }

        // The final text of the current utterance may come after a language-change ACK.
        func bindTarget(_ id: String) {
            guard targets[id] == nil else { return }
            targets[id] = config.language
            targetOrder.append(id)
            if targetOrder.count > 200 {
                let oldest = targetOrder.removeFirst()
                targets[oldest] = nil
                speaking.remove(oldest)
            }
        }
    }

    private let factory: SessionFactory
    private let uptime: () -> Int64
    private let monitorNetwork: Bool
    private var lanes: [Lane] = []
    private var retiring: [Lane] = []
    private var budget = ConnectionBudget()
    private var config = LiveTranslateConfiguration()
    private var key = ""
    private var reconnect = true
    private var muted = false
    private var pair: (String, String)?
    private var captured = 0
    private var recordingStart: Int64 = 0
    private var playbackDeadline: Int64?
    var pendingDialogueSpeechCount: Int { lanes.first?.dialogue?.pendingCount ?? 0 }
    private var languageDue: Int64?
    private var monitor: NWPathMonitor?
    private var route: [NWInterface.InterfaceType]?
    private var offlineSince: Int64?
    private var timer: Task<Void, Never>?

    init(monitorNetwork: Bool = true,
         uptime: @escaping () -> Int64 = { Int64(ProcessInfo.processInfo.systemUptime * 1000) },
         factory: SessionFactory? = nil) {
        self.monitorNetwork = monitorNetwork
        self.uptime = uptime
        self.factory = factory ?? { profile in
            try profile.makeSession(clientFactory: { LiveTranslateClient(allowLocalhost: Self.allowLocalhost) },
                                    allowLocalhost: Self.allowLocalhost)
        }
    }

    deinit {
        timer?.cancel()
        monitor?.cancel()
        (lanes + retiring).forEach { $0.close() }
    }

    /// A new, independently stopped recording with the same transport adapters.
    /// In a Watch conversation only the person holding the microphone sends audio.
    func newRecording() -> TranslationEngine {
        TranslationEngine(monitorNetwork: monitorNetwork, uptime: uptime, factory: factory)
    }

    func start(configuration: LiveTranslateConfiguration, key: String, autoReconnect: Bool = true,
               dialogue: (String, String)? = nil) {
        guard state == .idle else { return }
        rows = []
        trimmed = false
        error = ""
        notice = ""
        do {
            if let dialogue, !validPair(dialogue) { throw AIError.message(tr("err_invalid_endpoint_or_language")) }
            config = try configuration.normalized(allowLocalhost: Self.allowLocalhost).withProviderCapabilities()
            guard !key.isEmpty else { throw AIError.message(tr("err_missing_api_key")) }
        } catch {
            self.error = error.localizedDescription
            onChange?()
            return
        }
        self.key = key
        pair = dialogue
        reconnect = autoReconnect
        captured = 0
        recordingStart = uptime()
        playbackDeadline = nil
        muted = false
        languageDue = nil
        state = .connecting
        onStopPlayback?()
        if monitorNetwork { watchNetwork() }
        startGroup(planned: false)
        guard state != .idle else { return }
        timer?.cancel()
        timer = Task { [weak self] in
            while !Task.isCancelled {
                guard let delay = self?.nextTick else { return }
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                self?.tick()
            }
        }
    }

    func stop() {
        guard accepting else { return }
        state = .finishing
        languageDue = nil
        if let dialogue = lanes.first?.dialogue {
            dialogue.finish(allowTail: playbackDeadline == nil)
            settleDrafts(dialogue, all: true)
        }
        for lane in lanes {
            if lane.gap.reason == .languageSwitch, lane.gap.count > 0 {
                if lane.transport != nil, offlineSince == nil {
                    lane.finishAfterGap = true
                } else {
                    error = tr("err_handoff_stopped_early")
                    lane.close()
                }
            } else {
                finish(lane)
            }
        }
        publish()
    }

    func clear() {
        guard state == .idle else { return }
        rows.removeAll()
        trimmed = false
        dismissMessages()
    }

    func stopPlayback() {
        playbackDeadline = nil
        muted = true
        for lane in lanes {
            lane.transport?.stopAutomaticPlayback()
            lane.dialogue?.clearAudio()
        }
        onStopPlayback?()
    }

    func dismissMessages() {
        notice = ""
        error = ""
        onChange?()
    }

    func captureInterrupted(_ message: String) {
        guard accepting else { return }
        error = message
        stopPlayback()
        stop()
    }

    func switchLanguage(_ language: String) {
        guard accepting, pair == nil, LiveTranslateConfiguration.languages.contains(where: { $0.0 == language }) else { return }
        config.language = language
        languageDue = uptime() + 1000
    }

    func configureDialogue(_ next: (String, String)?) {
        guard accepting else { return }
        if let next, !validPair(next) { return }
        guard next?.0 != pair?.0 || next?.1 != pair?.1 else { return }
        let marking = pair != nil && next != nil
        pair = next
        notice = next.map { tr("marker_dialogue_mode", name($0.0), name($0.1)) }
            ?? tr("marker_one_way_mode", config.languageName)
        startGroup(planned: true, markLanguage: marking)
    }

    func swapDialogueLanguages() {
        guard let pair else { return }
        configureDialogue((pair.1, pair.0))
    }

    func setDialogueAudio(_ enabled: Bool) {
        var next = config
        next.audioOutput = enabled
        updatePreferences(configuration: next, key: key, autoReconnect: reconnect)
    }

    func updatePreferences(configuration: LiveTranslateConfiguration, key: String, autoReconnect: Bool) {
        guard accepting else { return }
        guard !key.isEmpty else { notice = tr("err_missing_api_key"); onChange?(); return }
        do {
            let next = try configuration.normalized(allowLocalhost: Self.allowLocalhost).withProviderCapabilities()
            let profileChanged = next.profile.id != config.profile.id
            let restart = next.profile != config.profile || key != self.key || next.audioOutput != config.audioOutput
                || (next.audioOutput && next.playbackTiming != config.playbackTiming)
            let targetChanged = next.language != config.language && pair == nil
            if profileChanged { marker(tr("profile_switch", next.profile.name), serviceChange: true) }
            if next.audioOutput != config.audioOutput || profileChanged { muted = !next.audioOutput }
            reconnect = autoReconnect
            config = next
            self.key = key
            if restart {
                startGroup(planned: true, markLanguage: targetChanged)
            } else if targetChanged {
                switchLanguage(next.language)
            }
        } catch {
            notice = error.localizedDescription
            onChange?()
        }
    }

    private var accepting: Bool { state != .idle && state != .finishing }
    private func name(_ code: String) -> String {
        LiveTranslateConfiguration.languages.first { $0.0 == code }?.1 ?? code
    }

    private func validPair(_ pair: (String, String)) -> Bool {
        let codes = LiveTranslateConfiguration.languages.map(\.0)
        return pair.0 != pair.1 && codes.contains(pair.0) && codes.contains(pair.1)
    }

    /// Stop delivering PCM to the old connections immediately, but accept their tail text
    /// until each provider acknowledges its finish request.
    private func startGroup(planned: Bool, markLanguage: Bool = false) {
        languageDue = nil
        let old = lanes
        if let previous = old.first?.dialogue {
            previous.clearAudio()
            settleDrafts(previous, all: true)
        }
        playbackDeadline = nil
        let dialogue = pair.map { DialogueTurns($0, now: { [uptime, recordingStart] in uptime() - recordingStart }) }
        let targets = pair.map { [$0.0, $0.1] } ?? [config.language]
        lanes = targets.enumerated().map { index, target in
            var active = pair.map { config.directed(from: index == 0 ? $0.1 : $0.0, to: target) } ?? config
            active.audioOutput = active.audioOutput && !muted
            let lane = Lane(side: index, dialogue: dialogue, config: active, planned: planned)
            lane.switchMarker = markLanguage
            if planned { lane.state = .reconnecting; lane.reason = tr("status_applying_settings") }
            return lane
        }
        if planned { onStopPlayback?() }
        for lane in old {
            if lane.state == .recording { retiring.append(lane) }
            finish(lane)
        }
        for lane in lanes { open(lane) }
        publish()
    }

    private func finish(_ lane: Lane) {
        lane.finishAfterGap = false
        lane.awaitingLanguage = nil
        if lane.state == .recording {
            lane.state = .finishing
            lane.transport?.finish()
        } else if lane.state != .finishing {
            lane.close()
        }
    }

    private func open(_ lane: Lane) {
        let now = uptime()
        let earliest = budget.earliest(now: now)
        if earliest > now || offlineSince != nil {
            lane.state = .reconnecting
            lane.retryAt = earliest
            return
        }
        lane.retryAt = nil
        lane.epoch = UUID().uuidString
        lane.timeline = AudioTimeline()
        lane.speaking.removeAll()
        do {
            let session = try factory(lane.config.profile)
            lane.transport = session
            session.onReady = { [weak self, weak session, weak lane] in
                guard let self, let lane, let session, lane.transport === session else { return }
                if lane.state == .reconnecting && !lane.reason.isEmpty && lane.gap.reason == .recovery {
                    self.notice = tr("notice_reconnected")
                }
                lane.connectedAt = self.uptime()
                lane.state = .recording
                lane.reason = ""
                self.drain(lane)
                self.publish()
            }
            session.onEvent = { [weak self, weak lane, weak session] event in
                guard let self, let session, let lane, lane.transport === session else { return }
                self.receive(event, lane: lane)
            }
            session.onEnd = { [weak self, weak lane, weak session] message in
                guard let self, let session, let lane, lane.transport === session else { return }
                self.ended(lane, message: message, kind: session.endKind, diagnostics: session.endDiagnostics)
                self.publish()
            }
            try session.start(configuration: lane.config, key: key, sessionID: lane.epoch)
            budget.record(now)
        } catch {
            lane.close()
            self.error = error.localizedDescription
            onDiagnostic?(lane.config.profile, .init(), self.error)
        }
    }

    private func receive(_ event: LiveTranslationSessionEvent, lane: Lane) {
        let active = lanes.contains { $0 === lane }
        switch event {
        case .pendingTranslation(let id, let text):
            guard lane.dialogue == nil else { return }
            let key = lane.epoch + ":unmatched:" + id
            if let index = rows.lastIndex(where: { $0.id == key }) {
                if let text { rows[index].translation = text } else { rows.remove(at: index) }
            } else if let text {
                insert(LiveRow(id: key, startMs: Int64(captured / 32), translation: text,
                               incomplete: true, targetLanguage: lane.config.language))
            }
        case .speech(let id, let started):
            if started {
                lane.bindTarget(id)
                lane.speaking.insert(id)
            } else if id.isEmpty {
                lane.speaking.removeAll()
            } else {
                lane.speaking.remove(id)
            }
            return
        case .update(let update):
            lane.bindTarget(update.segmentID)
            if update.sourceDone || update.incomplete {
                lane.speaking.remove(update.segmentID)
            } else if lane.config.profile.protocolID != LiveServiceProfile.qwenProtocolID {
                lane.speaking.insert(update.segmentID)
            }
            let key = lane.epoch + ":" + update.segmentID
            let ms = lane.timeline.milliseconds(for: update.startSample, fallback: captured)
            var row = LiveRow(id: key, startMs: ms, source: update.source ?? "", translation: update.translation,
                              sourceDone: update.sourceDone, translationDone: update.translationDone,
                              committed: update.committed, incomplete: update.incomplete, targetLanguage: lane.targets[update.segmentID])
            if let dialogue = lane.dialogue {
                if update.endSample > update.startSample && update.sourceDone {
                    row.endMs = lane.timeline.milliseconds(for: update.endSample, fallback: captured)
                }
                row = dialogue.observe(row, side: lane.side)
                if !active || state == .finishing { row.dialogueSettled = true }
                guard !row.source.isEmpty || !row.translation.isEmpty || !row.translationA.isEmpty || !row.translationB.isEmpty else { return }
            }
            if let index = rows.lastIndex(where: { $0.id == row.id }) {
                row.startMs = rows[index].startMs
                row.languageSwitch = rows[index].languageSwitch
                if lane.dialogue == nil { row.targetLanguage = rows[index].targetLanguage }
                rows[index] = row
            } else {
                if active, lane.switchMarker, let language = row.targetLanguage, lane.dialogue != nil || language == lane.config.language {
                    row.languageSwitch = name(language)
                    lanes.forEach { $0.switchMarker = false }
                }
                insert(row)
            }
            if let dialogue = lane.dialogue { settleDrafts(dialogue) }
            releaseSpeech()
        case .audio(let pcm):
            if active, !muted, lane.dialogue == nil { onPCM?(pcm) }
            return
        case .replayClip(let id, let pcm):
            guard active, !muted, let dialogue = lane.dialogue else { return }
            if dialogue.store(pcm, for: lane.epoch + ":" + id) {
                releaseSpeech()
                return
            }
            notice = tr("err_dialogue_audio_pending_timeout")
        case .audioPending: return
        case .playbackWarning(let message):
            guard active else { return }
            notice = message
            if lane.dialogue == nil { stopPlayback() }
        case .slowService(let slow): lane.slow = slow
        case .untranslatedAudio(let start, let end):
            marker(tr("marker_congestion", max(1, (end - start) / 16_000)))
        }
        publish()
    }

    private func releaseSpeech() {
        guard !muted, let dialogue = lanes.first?.dialogue else { return }
        let healthy = lanes.map { $0.state != .idle && $0.state != .reconnecting }
        if playbackDeadline != nil {
            dialogue.prepare(healthy: healthy)
        } else if let clip = dialogue.release(healthy: healthy).first {
            playbackDeadline = uptime() + Int64(clip.count / 48) + 2_000
            onPCM?(clip)
        }
    }

    func dialoguePlaybackEnded() {
        guard playbackDeadline != nil else { return }
        playbackDeadline = nil
        if accepting { releaseSpeech() }
    }

    func dialoguePlaybackCancelled() {
        // A route change must not move a headphone queue onto the loudspeaker.
        playbackDeadline = nil
        lanes.first?.dialogue?.clearAudio()
    }

    func dialoguePlaybackFailed() {
        playbackDeadline = nil
        // Retry only on the next event or tick. Never recursively start another failed player.
    }

    @discardableResult
    private func settleDrafts(_ dialogue: DialogueTurns, all: Bool = false) -> Bool {
        let ids = dialogue.settleDrafts(all: all)
        guard !ids.isEmpty else { return false }
        for index in rows.indices where ids.contains(rows[index].id) {
            rows[index].dialogueSettled = true
        }
        return true
    }

    private func marker(_ text: String, serviceChange: Bool = false) {
        if rows.last?.marker == text { return }
        insert(LiveRow(id: UUID().uuidString, startMs: Int64(captured / 32), marker: text, serviceChange: serviceChange))
    }

    private func insert(_ row: LiveRow) {
        let index = rows.lastIndex(where: { $0.startMs <= row.startMs }).map { $0 + 1 } ?? 0
        rows.insert(row, at: index)
        if rows.count > 1000 {
            rows.removeFirst()
            trimmed = true
        }
    }

    /// Accept mono PCM16 at 16 kHz. Both directions receive identical samples, even if one
    /// socket is reconnecting or has started dropping audio due to backpressure.
    func append(_ pcm: Data) {
        guard accepting, !pcm.isEmpty, pcm.count.isMultiple(of: 2) else { return }
        let at = captured
        captured += pcm.count
        for lane in lanes where lane.state != .idle {
            guard lane.state == .recording, lane.awaitingLanguage == nil, lane.gap.count == 0,
                  let session = lane.transport else {
                lane.gap.append(pcm)
                continue
            }
            let wasSlow = lane.pressure.congested
            switch lane.pressure.evaluate(queued: session.queuedAudioBytes, count: pcm.count, now: uptime()) {
            case .send: break
            case .skip:
                if !wasSlow { publish() }
                continue
            case .stalled:
                ended(lane, message: tr("err_upload_stalled_stopped"))
                publish()
                continue
            case .resumed(let seconds):
                marker(tr("marker_congestion", seconds))
                publish()
            }
            if session.append(pcm) {
                lane.timeline.record(bytes: pcm.count, at: at)
            } else {
                // A close callback may already be on the main queue. Keep recently captured audio.
                lane.gap.append(pcm)
            }
        }
    }

    private func drain(_ lane: Lane) {
        guard lane.state == .recording, lane.awaitingLanguage == nil, let session = lane.transport else { return }
        if lane.gap.count > 0 {
            let now = uptime()
            if let blockedSince = lane.blockedSince, now - blockedSince >= 8000 {
                ended(lane, message: tr("err_upload_stalled_stopped"))
                publish()
                return
            }
            let start = captured - lane.gap.count
            guard session.queuedAudioBytes <= 48_000 else {
                if lane.blockedSince == nil { lane.blockedSince = now }
                return
            }
            guard let pcm = lane.gap.poll(nowMs: now) else { return }
            guard session.append(pcm) else {
                if lane.blockedSince == nil { lane.blockedSince = now }
                lane.gap.restore(pcm)
                return
            }
            lane.blockedSince = nil
            lane.timeline.record(bytes: pcm.count, at: start)
        }
        if lane.gap.count == 0 {
            lane.gap = LiveHandoffAudio(.recovery)
            if lane.finishAfterGap { finish(lane) }
        }
    }

    private func tryLanguageChange(_ lane: Lane) {
        guard lane.state == .recording, let session = lane.transport, lane.speaking.isEmpty,
              lane.gap.count == 0, lane.awaitingLanguage == nil else { return }
        languageDue = nil
        guard lane.config.language != config.language else { return }
        let target = config.language
        lane.gap = LiveHandoffAudio(.languageSwitch)
        lane.awaitingLanguage = target
        lane.ackDeadline = uptime() + 2000
        var next = lane.config
        next.language = target
        let sent = session.updateLanguage(next) { [weak self, weak session, weak lane] accepted in
            guard let self, let session, let lane, lane.transport === session, lane.awaitingLanguage == target else { return }
            if accepted {
                lane.awaitingLanguage = nil
                lane.config.language = target
                lane.switchMarker = true
                self.drain(lane)
                self.publish()
            } else {
                self.replaceForLanguage(lane)
            }
        }
        if !sent { replaceForLanguage(lane) }
    }

    private func replaceForLanguage(_ old: Lane) {
        guard let target = old.awaitingLanguage else { return }
        old.awaitingLanguage = nil
        var next = old.config
        next.language = target
        let replacement = Lane(side: 0, dialogue: nil, config: next, planned: true)
        replacement.gap = old.gap
        replacement.finishAfterGap = old.finishAfterGap
        replacement.state = .reconnecting
        replacement.reason = tr("status_switching_language")
        replacement.switchMarker = true
        lanes = [replacement]
        retiring.append(old)
        finish(old)
        open(replacement)
        publish()
    }

    private func ended(_ lane: Lane, message: String?, kind: LiveCloudEndKind = .other,
                       diagnostics: LiveEndDiagnostics = .init(), immediately: Bool = false) {
        defer {
            if let message { onDiagnostic?(lane.config.profile, diagnostics, message) }
        }
        if retiring.contains(where: { $0 === lane }) {
            retiring.removeAll { $0 === lane }
            lane.close()
            return
        }
        let wasReady = lane.state == .recording
        let firstAttempt = lane.state == .connecting
        let requested = lane.awaitingLanguage
        lane.close()
        if accepting, let dialogue = lane.dialogue {
            dialogue.clearAudio()
            settleDrafts(dialogue, all: true)
        }
        releaseSpeech()
        guard accepting else {
            if let message, error.isEmpty { error = message }
            return
        }
        let failure = message ?? tr("err_session_ended_unexpectedly")
        let now = uptime()
        if kind == .rateLimited {
            let delay: [Int64] = [20_000, 40_000, 80_000, 160_000]
            guard lane.limits < delay.count else { error = tr("err_continuous_rate_limit_stopped"); return }
            budget.limit(until: now + delay[lane.limits])
            lane.limits += 1
        }
        let fatalHTTP = diagnostics.httpStatus.map { (400...499).contains($0) && ![408, 429].contains($0) } ?? false
        let fatalService = [tr("err_auth"), tr("err_quota_or_limit"), tr("err_service_failed"),
                            tr("err_unconfirmed_output_or_language"), tr("err_unconfirmed_pcm_format")].contains(failure)
        guard reconnect, !fatalHTTP, !fatalService, !firstAttempt || lane.dialogue != nil else {
            error = failure
            return
        }
        if let requested {
            lane.config.language = requested
            lane.switchMarker = true
        }
        lane.reason = kind == .noResult ? "" : failure
        if wasReady && kind != .noResult { marker(tr("marker_connection_break")) }
        var delay: Int64 = 0
        if kind == .other, !immediately, offlineSince == nil {
            let retry: [Int64] = [500, 1000, 2000, 4000, 8000]
            guard lane.attempts < retry.count else {
                error = tr("err_reconnect_failed_detail", failure)
                return
            }
            delay = retry[lane.attempts]
            lane.attempts += 1
        }
        lane.connectedAt = nil
        lane.state = .reconnecting
        lane.retryAt = max(now + delay, budget.earliest(now: now))
    }

    private func watchNetwork() {
        let monitor = NWPathMonitor()
        self.monitor = monitor
        monitor.pathUpdateHandler = { [weak self, weak monitor] path in
            let interfaces = [NWInterface.InterfaceType.wifi, .cellular, .wiredEthernet, .loopback, .other]
                .filter { path.usesInterfaceType($0) }
            DispatchQueue.main.async {
                guard let self, let monitor, self.monitor === monitor else { return }
                self.networkChanged(path.status == .satisfied ? interfaces : [])
            }
        }
        monitor.start(queue: DispatchQueue(label: "shengjian.connection.path"))
    }

    private func networkChanged(_ next: [NWInterface.InterfaceType]) {
        guard accepting else { return }
        let previous = route
        route = next
        guard previous != next else { return }
        let now = uptime()
        offlineSince = next.isEmpty && reconnect ? now : nil
        guard reconnect else { return }
        guard previous != nil || next.isEmpty else { return }
        for lane in lanes {
            if lane.state == .reconnecting {
                lane.close()
                lane.state = .reconnecting
                lane.attempts = 0
                lane.retryAt = now
            } else if lane.state == .recording {
                ended(lane, message: tr(next.isEmpty ? "cause_network_lost" : "cause_network_switched"), immediately: true)
            }
        }
        publish()
    }

    /// Only poll at audio cadence while a planned handoff is catching up.
    private var nextTick: Int {
        lanes.contains { $0.state == .recording && $0.gap.count > 0 } ? 20 : 200
    }

    func tick() {
        let now = uptime()
        if let deadline = playbackDeadline, now >= deadline {
            playbackDeadline = nil
            onStopPlayback?()
            notice = tr("err_playback_start_failed")
            if accepting { releaseSpeech() }
            onChange?()
        }
        guard state != .idle else {
            if playbackDeadline == nil { timer?.cancel(); timer = nil }
            return
        }
        if let dialogue = lanes.first?.dialogue {
            dialogue.expireClips()
            if playbackDeadline == nil && dialogue.pendingCount > 0 && accepting { releaseSpeech() }
            if settleDrafts(dialogue) { onChange?() }
        }
        if let offlineSince, now - offlineSince >= 60_000, accepting {
            error = tr("err_network_unavailable_stopped")
            lanes.forEach { $0.close() }
            publish()
            return
        }
        for lane in lanes {
            if let due = lane.retryAt, due <= now, offlineSince == nil {
                open(lane)
                publish()
            }
            if lane.state == .recording {
                if let at = lane.connectedAt, now - at >= 30_000 {
                    lane.attempts = 0
                    lane.limits = 0
                    lane.connectedAt = nil
                }
                if lane.awaitingLanguage != nil, now >= lane.ackDeadline {
                    replaceForLanguage(lane)
                } else if lane.gap.count > 0 {
                    drain(lane)
                } else if let languageDue, now >= languageDue, pair == nil {
                    tryLanguageChange(lane)
                }
            }
        }
        if state != .idle, status != currentStatus { publish() }
    }

    private var currentStatus: String {
        switch state {
        case .idle: return ""
        case .connecting: return tr("connecting")
        case .finishing: return tr("status_waiting_final")
        case .recording, .reconnecting:
            if offlineSince != nil { return tr("status_network_waiting") }
            if let lane = lanes.first(where: { $0.state == .reconnecting }) {
                let now = uptime()
                if let due = lane.retryAt, due > now && (due == budget.limitedUntil || due > now + 8000) {
                    return tr(due == budget.limitedUntil ? "status_cooldown_rate_limited" : "status_cooldown_frequent",
                              Int((due - now + 999) / 1000))
                }
                if lane.gap.reason == .languageSwitch { return lane.reason }
                if lane.reason.isEmpty { return tr("status_quiet_renewing") }
                let action = lane.attempts > 0 ? tr("status_reconnecting_attempt", lane.attempts) : tr("status_reconnecting")
                return tr("status_reconnecting_with_cause", action, lane.reason)
            }
            if let pair { return tr("marker_dialogue_mode", name(pair.0), name(pair.1)) }
            if lanes.first?.awaitingLanguage != nil { return tr("status_switching_language") }
            return tr("status_recording_to", lanes.first?.config.languageName ?? config.languageName)
        }
    }

    private func publish() {
        if lanes.allSatisfy({ $0.state == .idle }) {
            if retiring.isEmpty {
                state = .idle
                if playbackDeadline == nil {
                    timer?.cancel()
                    timer = nil
                }
                monitor?.cancel()
                monitor = nil
                offlineSince = nil
                route = nil
                key = ""
                lanes.removeAll()
            } else { state = .finishing }
        } else if state != .finishing {
            if lanes.contains(where: { $0.state == .recording }) { state = .recording }
            else if lanes.contains(where: { $0.state == .reconnecting }) { state = .reconnecting }
            else { state = .connecting }
        }
        slowNetwork = lanes.contains { $0.pressure.congested }
        slowService = lanes.contains { $0.slow }
        status = currentStatus
        onChange?()
    }

    /// This probe owns no capture source. It waits for a confirmed provider handshake and
    /// a clean finish, and explicitly closes the socket on cancellation.
    func test(configuration: LiveTranslateConfiguration, key: String) async throws {
        let effective = try configuration.normalized(allowLocalhost: Self.allowLocalhost).withProviderCapabilities()
        let probe = try factory(effective.profile)
        do {
            try await ConnectionProbe(session: probe).run(configuration: effective, key: key)
        } catch {
            if !(error is CancellationError) {
                onTestDiagnostic?(effective.profile, probe.endDiagnostics, error.localizedDescription, key)
            }
            throw error
        }
    }
}

@MainActor
private final class ConnectionProbe {
    private let session: LiveTranslationSession
    private var continuation: CheckedContinuation<Void, Error>?
    init(session: LiveTranslationSession) { self.session = session }

    func run(configuration: LiveTranslateConfiguration, key: String) async throws {
        defer { session.cancel() }
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                session.onReady = { [weak self] in self?.session.finish() }
                session.onEnd = { [weak self] message in self?.complete(message.map(AIError.message)) }
                do { try session.start(configuration: configuration, key: key, sessionID: UUID().uuidString) }
                catch { complete(error) }
            }
        } onCancel: {
            Task { @MainActor in self.complete(CancellationError()) }
        }
    }

    private func complete(_ error: Error?) {
        let pending = continuation
        continuation = nil
        if let error { pending?.resume(throwing: error) } else { pending?.resume() }
    }
}
