import AVFoundation

struct AudioFailure: LocalizedError {
    let key: String
    init(_ key: String) { self.key = key }
    var errorDescription: String? { tr(key) }
}

/// Independent output graph so stopping the mic does not truncate the last
/// translated sentence. Bound by unplayed frames, including hardware latency.
@MainActor
final class SpeechOutputPlayer {
    private(set) var engine: AVAudioEngine?
    private var node: AVAudioPlayerNode?
    private var queuedFrames = 0
    private var queuedBuffers = 0
    private var rate = 0
    private let stopWhenDrained: Bool
    var playing: Bool { queuedFrames > 0 }

    /// Source-rate position, independent of queued buffers and the hardware sample rate.
    var playedFrames: Int {
        guard let node, let rendered = node.lastRenderTime,
              let time = node.playerTime(forNodeTime: rendered), time.sampleRate > 0 else { return 0 }
        return max(0, Int(Double(time.sampleTime) * Double(rate) / time.sampleRate))
    }

    init(stopWhenDrained: Bool = true) {
        self.stopWhenDrained = stopWhenDrained
    }

    func append(_ pcm: Data, sampleRate: Int, volume: Float, drained: @escaping () -> Void) throws {
        let frames = pcm.count / 2
        guard pcm.count.isMultiple(of: 2), frames > 0, (8_000...96_000).contains(sampleRate),
              let format = AVAudioFormat(standardFormatWithSampleRate: Double(sampleRate), channels: 1)
        else { throw AudioFailure("err_audio_invalid_format") }
        // Also cap callback overhead if a provider sends tiny fragments.
        guard queuedFrames + frames <= sampleRate * 30, queuedBuffers < 1_500
        else { throw AudioFailure("err_audio_backlog_stopped") }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(frames)),
              let output = buffer.floatChannelData?[0] else { throw AudioFailure("err_audio_invalid_format") }
        buffer.frameLength = UInt32(frames)
        pcm.withUnsafeBytes { bytes in
            for frame in 0..<frames {
                let sample = bytes.loadUnaligned(fromByteOffset: frame * 2, as: Int16.self)
                output[frame] = Float(sample) / 32_768
            }
        }
        if engine == nil {
            let engine = AVAudioEngine()
            let player = AVAudioPlayerNode()
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: format)
            engine.prepare()
            try engine.start()
            self.engine = engine
            node = player
            rate = sampleRate
        }
        guard let player = node, rate == sampleRate, engine?.isRunning == true else {
            throw AudioFailure("err_playback_start_failed")
        }
        setVolume(volume)
        queuedFrames += frames
        queuedBuffers += 1
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self, weak player] _ in
            DispatchQueue.main.async {
                guard let self, let player, player === self.node else { return }
                self.queuedFrames -= frames
                self.queuedBuffers -= 1
                if self.queuedFrames == 0 {
                    if self.stopWhenDrained { self.stop() }
                    drained()
                }
            }
        }
        if !player.isPlaying {
            #if compiler(>=6.4)
            if #available(iOS 27, watchOS 27, *) { try player.playAudio() }
            else { player.play() }
            #else
            player.play()
            #endif
        }
    }

    func setVolume(_ volume: Float) {
        node?.volume = volume.isFinite ? min(1, max(0, volume)) : 0
    }

    func stop() {
        node?.stop()
        node = nil
        engine?.stop()
        engine = nil
        queuedFrames = 0
        queuedBuffers = 0
    }
}
