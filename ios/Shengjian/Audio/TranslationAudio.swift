import AVFoundation
#if canImport(ScreenCaptureKit)
import ScreenCaptureKit
#endif

/// One owner of AVAudioSession, including the translated speech that may
/// continue after the last captured word. All public callbacks run on main.
@MainActor
final class TranslationAudio {
    var onPCM: (Data) -> Void = { _ in }
    var onNotice: (String) -> Void = { _ in }
    var onError: (String) -> Void = { _ in }
    var onLevel: (Float) -> Void = { _ in }
    var onPlaybackChanged: (Bool) -> Void = { _ in }
    var onPlaybackDrained: () -> Void = {}
    var onPlaybackCancelled: () -> Void = {}
    var onBroadcastPicker: (Bool) -> Void = { _ in }
    var dialogue = false {
        didSet {
            if !dialogue {
                duplex = nil
                speaker.setVolume(userVolume)
            }
        }
    }

    var supportsSystemAudio: Bool {
        #if targetEnvironment(simulator)
        return false
        #else
        if #available(iOS 27, *) {
            #if canImport(ScreenCaptureKit)
            return SCContentSharingPicker.shared.isAvailable
            #else
            return false
            #endif
        }
        return BroadcastSocket.path != nil
        #endif
    }

    var hasHeadphones: Bool {
        session.currentRoute.outputs.contains {
            [.headphones, .bluetoothA2DP, .bluetoothHFP, .bluetoothLE, .usbAudio].contains($0.portType)
        }
    }

    private let session = AVAudioSession.sharedInstance()
    private var sessionActive = false
    private var observers: [NSObjectProtocol] = []
    private var generation = 0
    private var mode: AudioSource?
    private var micEngine: AVAudioEngine?
    private var system: SystemInput?
    private var mixer = AudioMixer()
    private var clock: DispatchSourceTimer?
    private let speaker = SpeechOutputPlayer()
    private var duplex: DuplexAudio?
    private var userVolume: Float = 1
    private var lastSpeech = DispatchTime(uptimeNanoseconds: 0)
    private var wantsBluetooth = false
    private var wantsEchoCancellation = false
    private var inputHasHeadphones = false
    private var starting = false

    func start(source: AudioSource, bluetooth: Bool, speech: Bool) async throws {
        try Task.checkCancellation()
        stop()
        let token = generation
        mode = source
        starting = true
        wantsBluetooth = bluetooth
        wantsEchoCancellation = speech
        do {
            if source.usesMicrophone {
                guard await AVAudioApplication.requestRecordPermission() else { throw AudioFailure("mic_permission_required") }
                try checkCurrent(token)
            }
            if source.usesSystemAudio {
                guard supportsSystemAudio else { throw AudioFailure("err_system_audio_unsupported") }
                let input = makeSystemInput(token: token)
                system = input
                try await input.start()
                try checkCurrent(token)
            }
            if source.usesMicrophone {
                try startMicrophone(announce: true)
            } else {
                // Allow caption Picture in Picture without interrupting the
                // media the user is translating or requesting mic access.
                try activatePlayback()
            }
            if source.usesSystemAudio { startClock() }
            starting = false
            observeAudioChanges()
        } catch {
            if generation == token { stop() }
            throw error
        }
    }

    private func checkCurrent(_ token: Int) throws {
        guard token == generation else { throw CancellationError() }
        try Task.checkCancellation()
    }

    private func makeSystemInput(token: Int) -> SystemInput {
        let chunk: (Data) -> Void = { [weak self] data in
            guard let self, self.generation == token, !self.starting else { return }
            self.receive(data, fromSystem: true)
        }
        let ended: () -> Void = { [weak self] in
            guard let self, self.generation == token else { return }
            self.interrupted("err_system_audio_projection_stopped")
        }
        #if canImport(ScreenCaptureKit)
        if #available(iOS 27, *) { return ScreenInput(onPCM: chunk, onStop: ended) }
        #endif
        return BroadcastInput(showPicker: onBroadcastPicker, onPCM: chunk, onStop: ended)
    }

    /// Enabling voice processing changes the input format on some routes.
    /// Recreate only the microphone graph. Mixed capture, the media picker
    /// and in-flight translations stay attached to the same recording.
    func setSpeechEnabled(_ enabled: Bool) {
        guard enabled != wantsEchoCancellation else { return }
        wantsEchoCancellation = enabled
        if !enabled { stopPlayback() }
        guard let micEngine, !starting else { return }
        if hasHeadphones && inputHasHeadphones && !micEngine.inputNode.isVoiceProcessingEnabled {
            return
        }
        rebuildMicrophone(announce: enabled)
    }

    private func rebuildMicrophone(announce: Bool) {
        releaseMicrophone()
        do { try startMicrophone(announce: announce) }
        catch { interrupted("err_mic_start_failed") }
    }

    private func startMicrophone(announce: Bool) throws {
        do {
            try activateMicrophone(echo: wantsEchoCancellation)
            try installMicrophone(echo: wantsEchoCancellation, announce: announce)
        } catch {
            // A route may advertise voice processing but reject the new
            // render format. Retry with an ordinary tap before ending captions.
            guard wantsEchoCancellation else { throw error }
            releaseMicrophone()
            try activateMicrophone(echo: false)
            try installMicrophone(echo: false, announce: true)
        }
    }

    private func activateMicrophone(echo: Bool) throws {
        var options: AVAudioSession.CategoryOptions = [.mixWithOthers, .allowBluetoothA2DP, .defaultToSpeaker]
        if wantsBluetooth { options.insert(.allowBluetoothHFP) }
        try session.setCategory(.playAndRecord, mode: .default, options: options)
        if session.isEchoCancelledInputAvailable {
            try? session.setPrefersEchoCancelledInput(echo)
        }
        try session.setActive(true)
        sessionActive = true
        let inputs = session.availableInputs ?? []
        let headset = inputs.first { [.bluetoothHFP, .bluetoothLE].contains($0.portType) }
        if wantsBluetooth, let headset,
           (try? session.setPreferredInput(headset)) != nil { return }
        // Leave a wired headset selected by default. Without HFP enabled,
        // Bluetooth headphones remain available for high-quality output.
        let fallback = wantsBluetooth ? inputs.first { $0.portType == .builtInMic } : nil
        try? session.setPreferredInput(fallback)
        if wantsBluetooth { onNotice(tr("notice_bluetooth_fallback")) }
    }

    private func activatePlayback() throws {
        try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try session.setActive(true)
        sessionActive = true
    }

    private func installMicrophone(echo: Bool, announce: Bool) throws {
        let token = generation
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let loudspeaker = wantsEchoCancellation && !hasHeadphones
        if loudspeaker && echo && !session.isEchoCancelledInputEnabled {
            try? input.setVoiceProcessingEnabled(true)
        }
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0,
              input.inputFormat(forBus: 0).sampleRate > 0 else { throw AudioFailure("err_mic_open_permission_or_busy") }

        let converter = PCMConverter()
        let relay = PCMRelay()
        let consume: @Sendable (AVAudioPCMBuffer) -> Void = { [weak self, weak engine] buffer in
            relay.offer(try? converter.convert(buffer)) { [weak self, weak engine] data in
                guard let self, let engine, self.micEngine === engine, self.generation == token else { return }
                guard let data else { self.interrupted("err_mic_unsupported"); return }
                self.receive(data, fromSystem: false)
            }
        }
        #if compiler(>=6.4)
        if #available(iOS 27.0, *) {
            try input.installAudioTap(onBus: 0, bufferSize: 1_024, format: nil) { buffer, _ in
                consume(AVAudioPCMBuffer(copying: buffer))
            }
        } else {
            input.installTap(onBus: 0, bufferSize: 1_024, format: nil) { buffer, _ in consume(buffer) }
        }
        #else
        input.installTap(onBus: 0, bufferSize: 1_024, format: nil) { buffer, _ in consume(buffer) }
        #endif
        micEngine = engine
        engine.prepare()
        try engine.start()
        inputHasHeadphones = hasHeadphones
        guard announce else { return }
        if loudspeaker {
            let echo = input.isVoiceProcessingEnabled || session.isEchoCancelledInputEnabled
            onNotice(tr(echo ? "notice_loudspeaker_echo_cancelled" : "notice_loudspeaker_no_echo_cancel"))
        }
        if mode == .mixed && !hasHeadphones { onNotice(tr("notice_mixed_mode_headphones")) }
    }

    private func releaseMicrophone() {
        guard let engine = micEngine else { return }
        micEngine = nil
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }

    private func receive(_ pcm: Data, fromSystem: Bool) {
        guard !pcm.isEmpty else { return }
        // ReplayKit cannot exclude our app's output. Keep that system-source guard,
        // but always pass the actual microphone samples to the level meter and recorder.
        let muteSystem = fromSystem && system?.includesOwnPlayback == true &&
            (speaker.playing || .now() < lastSpeech + .milliseconds(160))
        mixer.push(muteSystem ? Data(count: pcm.count) : pcm, fromSystem: fromSystem)
        if mode == .microphone {
            while mixer.available >= AudioMixer.chunkBytes { emit(mixer.take()) }
        }
    }

    /// Only the recognition copy is eligible for suppression, after local recording.
    func recognitionPCM(_ pcm: Data) -> Data {
        guard let duplex, userVolume > 0 else { return pcm }
        let audible = speaker.playing || .now() < lastSpeech + .milliseconds(160)
        let previous = duplex.ducking
        let result = duplex.capture(pcm, playedFrames: speaker.playing ? speaker.playedFrames : Int.max,
                                    loudspeaker: audible && !hasHeadphones)
        if previous != duplex.ducking { speaker.setVolume(playbackVolume) }
        if !audible { self.duplex = nil }
        return result
    }

    private var playbackVolume: Float {
        guard dialogue, mode == .microphone, !hasHeadphones else { return userVolume }
        if duplex?.ducking == true { return userVolume * 0.20 }
        let echo = micEngine?.inputNode.isVoiceProcessingEnabled == true || session.isEchoCancelledInputEnabled
        return echo ? userVolume : userVolume * 0.60
    }

    private func startClock() {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        // Allow one extra packet for input tap and resampler jitter.
        timer.schedule(deadline: .now() + .milliseconds(200), repeating: .milliseconds(100))
        timer.setEventHandler { [weak self] in
            guard let self, self.system != nil else { return }
            let reported = self.mixer.reportedSilence
            let data = self.mixer.take()
            if !reported && self.mixer.reportedSilence { self.onNotice(tr("notice_system_audio_silent")) }
            self.emit(data)
        }
        clock = timer
        timer.resume()
    }

    private func emit(_ data: Data) {
        onLevel(AudioMixer.level(data))
        onPCM(data)
    }

    func stopCapture() {
        guard mode != nil else { return }
        generation &+= 1
        starting = false
        mode = nil
        clock?.cancel()
        clock = nil
        system?.stop()
        system = nil
        releaseMicrophone()
        while mixer.available >= 2 { emit(mixer.take(flushing: true)) }
        duplex = nil
        speaker.setVolume(userVolume)
        mixer = AudioMixer()
        onLevel(0)
        deactivateIfIdle()
    }

    /// Returns false if the player cannot start or would exceed the 30 s bound.
    @discardableResult
    func play(_ pcm: Data, sampleRate: Int = 24_000, volume: Float) -> Bool {
        if pcm.isEmpty { return true }
        do {
            if !sessionActive {
                try activatePlayback()
                observeAudioChanges()
            }
            let wasPlaying = speaker.playing
            userVolume = volume
            if !wasPlaying {
                duplex = dialogue && mode == .microphone && sampleRate == 24_000 ? DuplexAudio() : nil
            }
            try speaker.append(pcm, sampleRate: sampleRate, volume: playbackVolume) { [weak self] in
                self?.playbackEnded()
            }
            duplex?.appendPlayback(pcm)
            if !wasPlaying { onPlaybackChanged(true) }
            return true
        } catch {
            // The caller handles a failed start exactly once, via the return value.
            stopPlayback(notifyCancellation: false)
            return false
        }
    }

    func setVolume(_ value: Float) {
        userVolume = value
        speaker.setVolume(playbackVolume)
    }

    func stopPlayback(notifyCancellation: Bool = true) {
        let playing = speaker.playing
        duplex = nil
        speaker.stop()
        if playing { playbackEnded(drained: false) }
        else { deactivateIfIdle() }
        if notifyCancellation { onPlaybackCancelled() }
    }

    private func playbackEnded(drained: Bool = true) {
        lastSpeech = .now()
        onPlaybackChanged(false)
        deactivateIfIdle()
        if drained { onPlaybackDrained() }
    }

    func stop() {
        stopCapture()
        stopPlayback()
    }

    private func deactivateIfIdle() {
        guard mode == nil && !speaker.playing else { return }
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
        if sessionActive {
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            sessionActive = false
        }
    }

    private func interrupted(_ key: String) {
        stop()
        onError(tr(key))
    }

    private func observeAudioChanges() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification,
                                            object: session, queue: .main) { [weak self] note in
            guard note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue else { return }
            MainActor.assumeIsolated { self?.lostAudio() }
        })
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification,
                                            object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.lostAudio() }
        })
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification,
                                            object: session, queue: nil) { [weak self] _ in
            DispatchQueue.main.async {
                // A headset can be unplugged without a sample-rate change.
                // Discard the queued speech when the headphones go away.
                guard let self, self.micEngine != nil, self.wantsEchoCancellation,
                      self.hasHeadphones != self.inputHasHeadphones else { return }
                if self.inputHasHeadphones { self.stopPlayback() }
                self.rebuildMicrophone(announce: true)
                self.speaker.setVolume(self.playbackVolume)
            }
        })
        observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: nil) { [weak self] note in
            guard let engine = note.object as? AVAudioEngine else { return }
            // Rebuild against the actual hardware rate if a headset appears
            // or disconnects. Never reuse the old converter after a route change.
            DispatchQueue.main.async { [weak self] in self?.routeChanged(engine) }
        })
    }

    private func lostAudio() {
        if micEngine != nil { interrupted("err_mic_occupied") }
        else if speaker.playing {
            stopPlayback()
            onNotice(tr("notice_audio_focus_lost"))
        }
    }

    private func routeChanged(_ engine: AVAudioEngine) {
        guard !engine.isRunning else { return }
        if engine === micEngine {
            let changed = inputHasHeadphones != hasHeadphones
            if changed && inputHasHeadphones { stopPlayback() }
            rebuildMicrophone(announce: changed)
        } else if engine === speaker.engine {
            stopPlayback()
            onNotice(tr("notice_audio_focus_lost"))
        }
    }
}
