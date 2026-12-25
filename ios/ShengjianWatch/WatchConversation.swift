import AVFoundation
import Foundation
import Observation
import WatchKit

/// Only a locally requested, phone-accepted turn may own the Watch microphone.
/// Incoming snapshots change the display but can never start recording by themselves.
@Observable @MainActor
final class WatchConversation {
    private enum Phase: Equatable {
        case idle, permission, requesting, recording, sending
    }

    private let link = DuoLink()
    private let microphone = WatchMicrophone()
    private let reader = DuoVoice()
    private let providerVoice = WatchSpeechOutput()
    private var inbox = DuoInbox()
    @ObservationIgnored private var playback = DuoPlaybackHistory()
    @ObservationIgnored private var audioCursor = DuoAudioCursor()
    private var phase: Phase = .idle
    private var turn: UUID?
    private var packetCount = 0
    private var captureStart: ContinuousClock.Instant?
    private var foreground = false
    private var backgroundReadTurn: UUID?
    private var started = false
    private var waited: Task<Void, Never>?
    private var refresh: Task<Void, Never>?
    var online: Bool { inbox.online }
    var snapshot: DuoSnapshot? { inbox.snapshot }
    private var elapsed = 0
    var elapsedText: String {
        if elapsed >= 3600 {
            return String(format: "%d:%02d:%02d", elapsed / 3600, elapsed / 60 % 60, elapsed % 60)
        }
        return String(format: "%d:%02d", elapsed / 60, elapsed % 60)
    }
    private(set) var level: Double = 0
    private(set) var issue = ""
    var readIncoming: Bool = UserDefaults.standard.bool(forKey: "watch.readIncoming") {
        didSet {
            UserDefaults.standard.set(readIncoming, forKey: "watch.readIncoming")
            link.setWantsAudio(readIncoming)
            if !readIncoming {
                backgroundReadTurn = nil
                silence()
            }
        }
    }

    var recording: Bool { phase == .recording }
    private var capturingOrFinishing: Bool { recording || phase == .sending }
    private var handlesMessages: Bool { foreground || capturingOrFinishing || backgroundReadTurn != nil }
    var canCancel: Bool { phase == .recording || phase == .requesting || phase == .permission }
    var canSpeak: Bool { foreground && online && phase == .idle && snapshot?.stage == .ready }
    var status: String {
        if recording { return tr("w_speaking") + " · " + elapsedText }
        if phase == .requesting || phase == .permission { return tr("w_preparing") }
        if phase == .sending || snapshot?.stage == .processing { return tr("w_busy") }
        if snapshot?.speaker == .phone && snapshot?.stage != .ready { return tr("w_wait") }
        return tr(canSpeak ? "w_start" : "w_busy")
    }

    init() {
        link.setWantsAudio(readIncoming)
        link.isCapturing = { [weak self] in self?.capturingOrFinishing == true }
        link.onReachable = { [weak self] ready in self?.connection(ready) }
        link.onSnapshot = { [weak self] value in self?.receive(value) }
        link.onPlayback = { [weak self] sessionID, turnID, sequence, pcm in
            self?.play(sessionID: sessionID, turnID: turnID, sequence: sequence, pcm: pcm)
        }
        providerVoice.interrupted = { [weak self] in self?.issue = tr("w_playback_error") }
        link.onFailure = { [weak self] in
            guard let self, self.handlesMessages else { return }
            self.interrupted()
        }
    }

    func resume() {
        updateElapsed()
        // Raising the wrist can transition directly from inactive to active.
        if foreground {
            if phase == .idle { link.requestUpdate(force: true) }
            return
        }
        // Keep an in-flight PCM stream, but establish a new text baseline on
        // wake so local speech never catches up on a page of missed captions.
        let continuingAudio = backgroundReadTurn != nil && snapshot?.providerAudio == true
        if !capturingOrFinishing && !continuingAudio { inbox.disconnect() }
        backgroundReadTurn = nil
        foreground = true
        refresh = Task { [weak self] in
            while !Task.isCancelled {
                let stage = self?.snapshot?.stage
                let idle = self?.online != true || stage == nil || stage == .inactive || stage == .ready
                do { try await Task.sleep(for: .milliseconds(idle ? 2100 : 650)) } catch { return }
                guard let self, self.foreground else { return }
                if !self.recording { self.link.requestUpdate() }
            }
        }
        if !started {
            started = true
            link.activate()
        } else {
            connection(link.isReachable)
        }
    }

    func retry() {
        guard foreground else { return }
        link.requestUpdate(force: true)
    }

    func suspend() {
        foreground = false
        refresh?.cancel()
        refresh = nil
        // The active AVAudioSession may continue a user-started recording
        // with the display off. Keep its grant and in-flight packets intact.
        if capturingOrFinishing { return }
        if phase == .permission || phase == .requesting { cancel() }
        // Continue only the current opted-in speech while watchOS delivers
        // live messages. Never wake the app with a synthetic audio stream.
        if readIncoming, online, let value = snapshot, !value.captionsOnly,
           let id = value.speaker == .phone ? value.turnID : value.audioTurnID {
            backgroundReadTurn = id
            return
        }
        let finishingSpeech = readIncoming && online && snapshot?.stage == .ready &&
            snapshot?.lines.last?.speaker == .phone
        inbox.disconnect()
        if !finishingSpeech { silence() }
    }

    private func connection(_ ready: Bool) {
        guard handlesMessages else { return }
        if ready {
            // Require a fresh baseline before enabling the microphone again.
            link.requestUpdate(force: true)
        } else {
            disconnected()
        }
    }

    private func disconnected() {
        if turn != nil { issue = tr("w_dropped") }
        backgroundReadTurn = nil
        inbox.disconnect()
        reset()
        link.discardAudio()
        silence()
    }

    func dismissTranscript() {
        inbox.dismiss()
        issue = ""
    }

    private func interrupted() {
        let id = turn
        let count = packetCount
        let wasRequesting = phase == .requesting
        disconnected()
        // Distinguish transmission loss from a user cancelling the utterance.
        // The phone can still finish any contiguous prefix it received.
        if let id, link.isReachable { link.send(wasRequesting ? .cancel(id) : .end(id, count)) }
    }

    private func receive(_ value: DuoSnapshot) {
        guard handlesMessages else { return }
        let cached = snapshot
        let previous = online ? cached : nil
        guard inbox.receive(value) else { return }
        let spoken = playback.incoming(value, after: previous)
        if !foreground, let id = backgroundReadTurn {
            // A cloud stream can still have audio in transit after the
            // translated text is final and the microphone becomes available.
            if value.stage == .ready && value.audioTurnID != id { backgroundReadTurn = nil }
            guard value.sessionID == previous?.sessionID,
                  (value.speaker == .phone && value.turnID == id) ||
                  (value.stage == .ready && (value.audioTurnID == id || value.lines.last?.turnID == id)) else {
                backgroundReadTurn = nil
                inbox.disconnect()
                silence()
                return
            }
        }
        guard let previous, previous.sessionID == value.sessionID, value.stage != .inactive else {
            reset()
            link.discardAudio()
            // A same-session wake is a display baseline. Don't cut a sentence
            // in half, replay missed history or hide a real interruption.
            if value.sessionID != cached?.sessionID || value.stage == .inactive {
                silence()
                issue = ""
            }
            releaseOrphanedGrant(value)
            return
        }

        if let id = turn, phase != .permission {
            if value.turnID == id && value.speaker == .watch && value.stage == .listening {
                if phase == .requesting {
                    beginCapture(id)
                    return
                }
            } else if value.turnID == id && value.stage == .preparing && phase == .requesting {
                // The first session may ask for speech recognition permission on iPhone.
                timeout(id, after: 38)
            } else if value.stage == .ready || value.speaker == .phone ||
                        (value.turnID != nil && value.turnID != id) || value.stage == .processing {
                reset()
                link.discardAudio()
            }
        }

        guard phase == .idle else { return }
        releaseOrphanedGrant(value)
        guard foreground || previous.speaker == .phone else { return }
        if !spoken.isEmpty {
            if foreground { WKInterfaceDevice.current().play(.click) }
            if readIncoming && value.usesSystemSpeech {
                for text in spoken { speak(text, language: value.watchLanguage) }
            }
        }
    }

    // A suspended watch or a lost start reply can leave a grant with no live
    // capture. Release it only after stale audio has been cleared.
    private func releaseOrphanedGrant(_ value: DuoSnapshot) {
        guard value.speaker == .watch, let id = value.turnID else { return }
        if value.stage == .preparing { link.send(.cancel(id)) }
        if value.stage == .listening { link.send(.end(id, 0)) }
    }

    func tap() {
        if recording { finish(); return }
        guard canSpeak else { return }
        silence()
        issue = ""
        let id = UUID()
        turn = id
        phase = .permission
        Task { [weak self] in
            let allowed = await AVAudioApplication.requestRecordPermission()
            guard let self, self.turn == id, self.phase == .permission else { return }
            guard allowed else {
                self.reset()
                self.issue = tr("w_mic")
                return
            }
            guard self.foreground, self.online, self.snapshot?.stage == .ready else {
                self.reset()
                return
            }
            self.phase = .requesting
            self.timeout(id, after: 10)
            self.link.send(.start(id))
        }
    }

    private func beginCapture(_ id: UUID) {
        guard turn == id, phase == .requesting else { return }
        // A delayed phone grant can't start a recording after the wrist drops.
        guard foreground, online, WKApplication.shared().applicationState == .active else {
            cancel()
            return
        }
        waited?.cancel()
        waited = nil
        silence()
        do {
            try microphone.start(onChunk: { [weak self] bytes in
                self?.send(bytes, for: id)
            }, interrupted: { [weak self] in
                guard let self, self.turn == id else { return }
                self.interrupted()
                self.issue = tr("w_audio")
            })
        } catch {
            cancel()
            issue = tr("w_audio")
            return
        }
        captureStart = .now
        phase = .recording
    }

    private func updateElapsed() {
        guard recording, let captureStart else { return }
        elapsed = Int(captureStart.duration(to: .now).components.seconds)
    }

    private func timeout(_ id: UUID, after seconds: Int) {
        waited?.cancel()
        waited = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            guard let self, self.turn == id else { return }
            self.interrupted()
            self.retry()
        }
    }

    private func send(_ data: Data, for id: UUID) {
        guard turn == id, recording, !data.isEmpty else { return }
        if foreground {
            updateElapsed()
            data.withUnsafeBytes { raw in
                let samples = raw.bindMemory(to: Int16.self)
                let peak = samples.lazy.map { Double($0.magnitude) }.max() ?? 0
                level = min(1, sqrt(peak / 15_000))
            }
        }
        for offset in stride(from: 0, to: data.count, by: 8_000) {
            guard turn == id && recording else { return }
            let frame = data.subdata(in: offset..<min(offset + 8_000, data.count))
            let index = packetCount
            packetCount += 1
            link.send(.audio(id, index, frame))
        }
    }

    private func finish() {
        guard let id = turn, recording else { return }
        do { send(try microphone.stop(), for: id) }
        catch { cancel(); issue = tr("w_audio"); return }
        guard turn == id else { return }
        guard packetCount > 0 else { cancel(); return }
        WKInterfaceDevice.current().play(.stop)
        phase = .sending
        timeout(id, after: 20)
        link.send(.end(id, packetCount))
    }

    private func reset() {
        waited?.cancel()
        waited = nil
        _ = try? microphone.stop()
        turn = nil
        packetCount = 0
        captureStart = nil
        level = 0
        elapsed = 0
        phase = .idle
    }

    func cancel() {
        let previous = phase == .permission ? nil : turn
        reset()
        link.discardAudio()
        if let previous, link.isReachable { link.send(.cancel(previous)) }
    }

    private func silence() {
        reader.stop()
        providerVoice.stop()
    }

    private func play(sessionID: UUID, turnID: UUID, sequence: Int, pcm: Data) {
        let enabled = readIncoming && online && phase == .idle && (foreground || backgroundReadTurn == turnID)
        guard audioCursor.accept(sessionID: sessionID, turnID: turnID, sequence: sequence,
                                 page: snapshot, enabled: enabled) else { return }
        do {
            try providerVoice.append(pcm)
            if issue == tr("w_playback_error") { issue = "" }
        } catch {
            issue = tr("w_playback_error")
        }
    }

    func replay(_ text: String) {
        guard canSpeak, let value = snapshot, value.usesSystemSpeech, !text.isEmpty else { return }
        silence()
        speak(text, language: value.watchLanguage)
    }

    private func speak(_ text: String, language: String) {
        if !reader.speak(text, language: language) {
            issue = tr("w_voice_error")
        } else if issue == tr("w_voice_error") {
            issue = ""
        }
    }
}
