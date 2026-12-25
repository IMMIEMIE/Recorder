import AVFoundation
import os

/// The tap never starts a network operation. Keep up to four seconds in RAM
/// if watchOS delays the main actor at the wrist-down transition.
private final class WatchAudioBuffer: @unchecked Sendable {
    private struct Storage {
        var bytes = Data()
        var failed = false
    }

    private let lock = OSAllocatedUnfairLock(initialState: Storage())
    private let converter = PCMConverter()

    func capture(_ input: AVAudioPCMBuffer) {
        let pcm = try? converter.convert(input)
        lock.withLock { pending in
            guard !pending.failed else { return }
            guard let pcm, pending.bytes.count + pcm.count <= 4 * 32_000 else {
                pending.failed = true
                pending.bytes.removeAll()
                return
            }
            pending.bytes.append(pcm)
        }
    }

    func take(flush: Bool) throws -> Data {
        try lock.withLock { pending in
            guard !pending.failed else { throw WatchMicrophone.Failure.unavailable }
            let count = flush ? pending.bytes.count : (pending.bytes.count / 8_000) * 8_000
            guard count > 0 else { return Data() }
            let bytes = Data(pending.bytes.prefix(count))
            pending.bytes.removeFirst(count)
            return bytes
        }
    }
}

@MainActor
final class WatchMicrophone {
    enum Failure: Error { case unavailable }
    private let session = AVAudioSession.sharedInstance()
    private var engine: AVAudioEngine?
    private var buffer: WatchAudioBuffer?
    private var observers: [NSObjectProtocol] = []
    private var timer: Task<Void, Never>?

    func start(onChunk: @escaping (Data) -> Void, interrupted: @escaping () -> Void) throws {
        guard engine == nil else { throw Failure.unavailable }
        try session.setCategory(.playAndRecord, mode: .default)
        try session.setActive(true)
        do {
            let engine = AVAudioEngine()
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.channelCount > 0, format.sampleRate > 0,
                  input.inputFormat(forBus: 0).sampleRate > 0 else { throw Failure.unavailable }

            let pipe = WatchAudioBuffer()
            let capture: @Sendable (AVAudioPCMBuffer) -> Void = { pipe.capture($0) }
            #if compiler(>=6.4)
            if #available(watchOS 27, *) {
                try input.installAudioTap(onBus: 0, bufferSize: 1_024, format: nil) { audio, _ in
                    capture(AVAudioPCMBuffer(copying: audio))
                }
            } else {
                input.installTap(onBus: 0, bufferSize: 1_024, format: nil) { audio, _ in capture(audio) }
            }
            #else
            input.installTap(onBus: 0, bufferSize: 1_024, format: nil) { audio, _ in capture(audio) }
            #endif
            self.engine = engine
            self.buffer = pipe
            engine.prepare()
            try engine.start()

            for name in [AVAudioSession.interruptionNotification, AVAudioSession.mediaServicesWereResetNotification] {
                let observer = NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) {
                    [weak self] _ in
                    Task { @MainActor in
                        guard self?.buffer === pipe else { return }
                        interrupted()
                    }
                }
                observers.append(observer)
            }
            timer = Task { [weak self] in
                var lastAudio = ContinuousClock.now
                while !Task.isCancelled {
                    do {
                        try await Task.sleep(for: .milliseconds(70))
                        guard self?.buffer === pipe else { return }
                        let frames = try pipe.take(flush: false)
                        if !frames.isEmpty {
                            lastAudio = .now
                            onChunk(frames)
                        } else if lastAudio.duration(to: .now) > .seconds(2) {
                            interrupted()
                            return
                        }
                    } catch {
                        if !Task.isCancelled { interrupted() }
                        return
                    }
                }
            }
        } catch {
            if engine == nil { try? session.setActive(false) }
            _ = try? stop()
            throw error
        }
    }

    /// Drain only when the user finishes. Cancellation callers discard this tail.
    func stop() throws -> Data {
        timer?.cancel()
        timer = nil
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
        guard let engine else { return Data() }
        self.engine = nil
        let pipe = buffer
        buffer = nil
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        try? session.setActive(false)
        return try pipe?.take(flush: true) ?? Data()
    }
}
