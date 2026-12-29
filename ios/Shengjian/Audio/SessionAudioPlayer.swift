import AVFoundation
import Foundation
import Observation

/// Multi-segment continuous audio player for recorded sessions.
/// Stitches recorded segments on a unified virtual timeline (`SessionAudioTimeline`),
/// supports play/pause, seeking, variable speed (0.75x–2.0x), caption tap-to-seek,
/// and properly manages `AVAudioSession` interruptions and route changes.
@MainActor @Observable
final class SessionAudioPlayer {
    static let supportedRates: [Float] = [0.75, 1.0, 1.25, 1.5, 2.0]

    private(set) var sessionID: String?
    private(set) var timeline = SessionAudioTimeline(entries: [])
    private(set) var isPlaying = false
    private(set) var currentTimeMs: Int64 = 0
    private(set) var rate: Float = 1.0
    var error: String?

    var totalDurationMs: Int64 { timeline.totalDurationMs }
    var hasPlayableAudio: Bool { !timeline.isEmpty }

    // Recheck at the point of use in case an old seek gesture or delegate callback arrives
    // after a recording has started. Switching AVAudioSession categories would stop capture.
    @ObservationIgnored var canPlay: () -> Bool = { true }

    /// Called right before playback activates so the app can stop conflicting speech output.
    @ObservationIgnored var onWillPlay: (() -> Void)?

    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var currentEntryIndex: Int = 0
    @ObservationIgnored private var progressTask: Task<Void, Never>?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var sessionActive = false
    @ObservationIgnored private var delegateBridge: DelegateBridge?

    private final class DelegateBridge: NSObject, AVAudioPlayerDelegate {
        let onFinish: @MainActor (ObjectIdentifier, Bool) -> Void
        let onDecodeError: @MainActor (ObjectIdentifier) -> Void

        init(onFinish: @escaping @MainActor (ObjectIdentifier, Bool) -> Void, onDecodeError: @escaping @MainActor (ObjectIdentifier) -> Void) {
            self.onFinish = onFinish
            self.onDecodeError = onDecodeError
        }

        nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
            let id = ObjectIdentifier(player)
            Task { @MainActor in self.onFinish(id, flag) }
        }

        nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
            let id = ObjectIdentifier(player)
            Task { @MainActor in self.onDecodeError(id) }
        }
    }

    init() {
        delegateBridge = DelegateBridge(
            onFinish: { [weak self] id, success in
                guard let self, self.player.map(ObjectIdentifier.init) == id else { return }
                self.handleSegmentFinished(successfully: success)
            },
            onDecodeError: { [weak self] id in
                guard let self, self.player.map(ObjectIdentifier.init) == id else { return }
                self.stop()
                self.error = tr("audio_playback_failed")
            }
        )
    }

    /// Loads or refreshes the timeline for `session`. Preserves current playback if unchanged.
    func load(session: SessionRecord, store: SessionStore) {
        guard canPlay() else { unload(); return }
        let nextTimeline = SessionAudioTimeline(session: session, store: store, checkFileExists: true)
        if sessionID == session.id && timeline == nextTimeline { return }
        stop()
        sessionID = session.id
        timeline = nextTimeline
        currentEntryIndex = 0
        currentTimeMs = 0
        error = nil
    }

    func togglePlayPause() {
        if isPlaying {
            pause()
        } else {
            play()
        }
    }

    func play() {
        guard canPlay(), !timeline.isEmpty else { return }
        error = nil
        if currentTimeMs >= totalDurationMs && player == nil {
            currentTimeMs = 0
            currentEntryIndex = 0
        }
        onWillPlay?()
        do {
            try activateSession()
            if player == nil {
                guard let loc = timeline.location(forGlobalMs: currentTimeMs) else { return }
                try preparePlayer(entryIndex: loc.entryIndex, localOffsetMs: loc.localOffsetMs)
            }
            guard let player else { return }
            player.enableRate = true
            player.rate = rate
            guard player.play() else {
                stop()
                error = tr("audio_playback_failed")
                return
            }
            isPlaying = true
            startProgressPolling()
        } catch {
            stop()
            self.error = tr("audio_playback_failed")
        }
    }

    func pause() {
        guard isPlaying || player != nil else { return }
        if let player, timeline.entries.indices.contains(currentEntryIndex) {
            let entry = timeline.entries[currentEntryIndex]
            currentTimeMs = min(totalDurationMs, entry.startMs + Int64((player.currentTime * 1000.0).rounded()))
            player.pause()
        }
        isPlaying = false
        progressTask?.cancel()
        progressTask = nil
        deactivateSession()
    }

    func seek(toMs ms: Int64, autoPlay: Bool? = nil) {
        guard canPlay(), !timeline.isEmpty else { return }
        let clamped = min(max(0, ms), totalDurationMs)
        let shouldPlay = autoPlay ?? isPlaying
        guard let loc = timeline.location(forGlobalMs: clamped) else { return }

        error = nil
        do {
            if player == nil || loc.entryIndex != currentEntryIndex {
                try preparePlayer(entryIndex: loc.entryIndex, localOffsetMs: loc.localOffsetMs)
            } else if let player {
                player.currentTime = min(Double(loc.localOffsetMs) / 1000.0, max(0, player.duration - 0.01))
            }
            currentTimeMs = clamped
            if shouldPlay {
                play()
            }
        } catch {
            stop()
            self.error = tr("audio_playback_failed")
        }
    }

    /// Seeks to the global virtual timeline offset for a transcript row and starts playback.
    /// Returns `false` if the row's segment has no playable audio.
    @discardableResult
    func seekToRow(segment: Int, offsetMs: Int64) -> Bool {
        guard canPlay(), let targetMs = timeline.seekMs(forRowSegment: segment, offsetMs: offsetMs) else { return false }
        seek(toMs: targetMs, autoPlay: true)
        return true
    }

    func setRate(_ newRate: Float) {
        guard Self.supportedRates.contains(newRate) else { return }
        rate = newRate
        if let player {
            player.enableRate = true
            player.rate = newRate
        }
    }

    func stop() {
        progressTask?.cancel()
        progressTask = nil
        player?.stop()
        player = nil
        isPlaying = false
        currentEntryIndex = 0
        currentTimeMs = 0
        deactivateSession()
    }

    func unload() {
        stop()
        sessionID = nil
        timeline = SessionAudioTimeline(entries: [])
        error = nil
    }

    private func preparePlayer(entryIndex: Int, localOffsetMs: Int64) throws {
        guard timeline.entries.indices.contains(entryIndex) else { return }
        let entry = timeline.entries[entryIndex]
        player?.stop()
        let next = try AVAudioPlayer(contentsOf: entry.url)
        next.delegate = delegateBridge
        next.enableRate = true
        next.rate = rate
        next.prepareToPlay()
        let clampedSeconds = min(max(0.0, Double(localOffsetMs) / 1000.0), max(0.0, next.duration - 0.01))
        next.currentTime = clampedSeconds
        player = next
        currentEntryIndex = entryIndex
    }

    private func handleSegmentFinished(successfully: Bool) {
        guard isPlaying else { return }
        guard canPlay(), successfully else {
            stop()
            return
        }
        let nextIndex = currentEntryIndex + 1
        if nextIndex < timeline.entries.count {
            do {
                try preparePlayer(entryIndex: nextIndex, localOffsetMs: 0)
                if let player, player.play() {
                    currentTimeMs = timeline.entries[nextIndex].startMs
                    return
                }
            } catch {
                self.error = tr("audio_playback_failed")
            }
            stop()
        } else {
            progressTask?.cancel()
            progressTask = nil
            player?.stop()
            player = nil
            isPlaying = false
            currentTimeMs = totalDurationMs
            deactivateSession()
        }
    }

    private func startProgressPolling() {
        progressTask?.cancel()
        progressTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                guard let self, self.isPlaying,
                      let player = self.player,
                      self.timeline.entries.indices.contains(self.currentEntryIndex) else { return }
                let entry = self.timeline.entries[self.currentEntryIndex]
                let elapsed = Int64((player.currentTime * 1000.0).rounded())
                self.currentTimeMs = min(self.totalDurationMs, entry.startMs + max(0, elapsed))
            }
        }
    }

    private func activateSession() throws {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .default)
        try session.setActive(true)
        sessionActive = true
        observeAudioSession()
        #endif
    }

    private func deactivateSession() {
        #if os(iOS)
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
        if sessionActive {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            sessionActive = false
        }
        #endif
    }

    private func observeAudioSession() {
        #if os(iOS)
        guard observers.isEmpty else { return }
        let session = AVAudioSession.sharedInstance()
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: session,
            queue: .main
        ) { [weak self] note in
            let typeValue = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            if typeValue == AVAudioSession.InterruptionType.began.rawValue {
                MainActor.assumeIsolated { self?.pause() }
            }
        })
        observers.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: session,
            queue: .main
        ) { [weak self] note in
            let reasonValue = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            if reasonValue == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue {
                MainActor.assumeIsolated { self?.pause() }
            }
        })
        observers.append(center.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.stop() }
        })
        #endif
    }
}
