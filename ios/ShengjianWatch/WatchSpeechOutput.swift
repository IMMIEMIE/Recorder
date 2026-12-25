import AVFoundation

/// Plays provider PCM on the Watch's own route. Capture and playback never
/// own the shared audio session at the same time.
@MainActor
final class WatchSpeechOutput {
    private let session = AVAudioSession.sharedInstance()
    private let player = SpeechOutputPlayer(stopWhenDrained: false)
    private var active = false
    private var release: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []
    var interrupted: () -> Void = {}

    func append(_ pcm: Data) throws {
        guard !pcm.isEmpty, pcm.count.isMultiple(of: 2) else { return }
        release?.cancel()
        if !active {
            try session.setCategory(.playback, mode: .default)
            try session.setActive(true)
            active = true
            for name in [AVAudioSession.interruptionNotification, AVAudioSession.mediaServicesWereResetNotification] {
                let token = NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) {
                    [weak self] note in
                    if note.name == AVAudioSession.interruptionNotification,
                       note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt != AVAudioSession.InterruptionType.began.rawValue {
                        return
                    }
                    MainActor.assumeIsolated {
                        guard let self, self.active else { return }
                        self.stop()
                        self.interrupted()
                    }
                }
                observers.append(token)
            }
        }
        do {
            try player.append(pcm, sampleRate: 24_000, volume: 1) { [weak self] in
                // Reuse the graph across short gaps between WatchConnectivity
                // deliveries. Do not inject silent audio to keep it running.
                self?.release = Task { [weak self] in
                    do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
                    if self?.player.playing == false { self?.stop() }
                }
            }
        } catch {
            stop()
            throw error
        }
    }

    func stop() {
        guard active else { return }
        active = false
        release?.cancel()
        release = nil
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
        player.stop()
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
    }
}
