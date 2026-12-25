import Foundation

@MainActor
protocol TurnRecognizer: AnyObject {
    var usesModelFinals: Bool { get }
    var provisionalEnding: Bool { get }
    func start(language: String, partial: @escaping (String) -> Void,
               finalized: @escaping (String, Int64) -> Void,
               ended: @escaping (Result<String, Error>) -> Void) async throws
    func append(_ pcm: Data)
    func finish()
    func cancel()
}

extension TurnSpeech: TurnRecognizer {}

/// A microphone turn can outlive many on-device Speech requests. End each
/// request near a pause, feed the next request only the audio after that cut,
/// and keep the microphone, Watch packet sequence and translation queue alive.
@MainActor
final class ContinuousSpeech {
    enum Boundary { case model, recognition, rollover }
    private enum Phase { case idle, starting, active, draining, waitingForAudio }
    private static let bytesPerSecond = 16_000 * MemoryLayout<Int16>.size
    private let engine: TurnRecognizer
    private var phase = Phase.idle
    private var generation = UUID()
    private var language = ""
    private var partial: ((String) -> Void)?
    private var committed: ((String, Int64, Boundary) -> Void)?
    var usesModelFinals: Bool { engine.usesModelFinals }
    var provisionalEnding: Bool { engine.provisionalEnding }
    private var ended: ((Result<String, Error>) -> Void)?
    private var rotation: Task<Void, Never>?
    private var restart: Task<Void, Never>?
    private var stopping = false
    private var buffered: [Data] = []
    private var bufferedBytes = 0
    private var sentBytes = 0
    private var quietBytes = 0

    init(engine: TurnRecognizer) { self.engine = engine }

    func start(language: String, partial: @escaping (String) -> Void,
               committed: @escaping (String, Int64, Boundary) -> Void,
               ended: @escaping (Result<String, Error>) -> Void) async throws {
        cancel()
        self.language = language
        self.partial = partial
        self.committed = committed
        self.ended = ended
        try await open(generation)
    }

    private func open(_ id: UUID) async throws {
        guard id == generation else { return }
        phase = .starting
        try await engine.start(language: language, partial: { [weak self] text in
            guard let self, self.generation == id else { return }
            self.partial?(text)
            if !self.usesModelFinals, !self.provisionalEnding, self.sentBytes >= 41 * Self.bytesPerSecond,
               let last = text.last, last.isNewline || "。！？.!?".contains(last) {
                self.drain()
            }
        }, finalized: { [weak self] text, durationMs in
            guard let self, self.generation == id else { return }
            self.committed?(text, durationMs, .model)
        }, ended: { [weak self] result in
            self?.received(result, id: id)
        })
        try Task.checkCancellation()
        guard id == generation else { return }
        phase = .active
        // Only a legacy dictation request needs a time-based handover.
        if !usesModelFinals {
            rotation = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(48)) } catch { return }
                guard let self, self.generation == id else { return }
                self.drain()
            }
        }
        let backlog = buffered
        buffered = []
        bufferedBytes = 0
        for frame in backlog {
            guard generation == id else { return }
            feed(frame)
        }
        if stopping { drain() }
    }

    func append(_ pcm: Data) {
        guard phase != .idle, !stopping, !pcm.isEmpty else { return }
        if phase == .active {
            feed(pcm)
            return
        }
        // The old request may still be producing its last words. Never mix a
        // late response with the first hypothesis from the next request.
        guard bufferedBytes + pcm.count <= 8 * Self.bytesPerSecond else {
            complete(.failure(AIError.message(tr("turn_speech_interrupted"))))
            return
        }
        buffered.append(pcm)
        bufferedBytes += pcm.count
        if phase == .waitingForAudio { reopen() }
    }

    private func feed(_ pcm: Data) {
        sentBytes += pcm.count
        engine.append(pcm)
        guard !usesModelFinals, phase == .active, sentBytes >= 41 * Self.bytesPerSecond else { return }
        let quiet = pcm.withUnsafeBytes { bytes in
            bytes.bindMemory(to: Int16.self).allSatisfy { $0.magnitude < 400 }
        }
        quietBytes = quiet ? quietBytes + pcm.count : 0
        if quietBytes >= Self.bytesPerSecond / 4 || sentBytes >= 48 * Self.bytesPerSecond { drain() }
    }

    private func drain() {
        guard phase == .active else { return }
        rotation?.cancel()
        phase = .draining
        engine.finish()
    }

    private func received(_ result: Result<String, Error>, id: UUID) {
        guard generation == id, phase != .idle else { return }
        rotation?.cancel()
        guard !usesModelFinals, case .success(let text) = result, !stopping || !buffered.isEmpty else {
            complete(result)
            return
        }
        let durationMs = Int64(sentBytes) * 1_000 / Int64(Self.bytesPerSecond)
        let boundary: Boundary = phase == .draining ? .rollover : .recognition
        generation = UUID()
        sentBytes = 0
        quietBytes = 0
        phase = .waitingForAudio
        committed?(text, durationMs, boundary)
        if !buffered.isEmpty { reopen() }
    }

    private func reopen() {
        let id = generation
        phase = .starting
        restart = Task { [weak self] in
            guard let self, id == self.generation else { return }
            do { try await self.open(id) }
            catch {
                guard id == self.generation, !Task.isCancelled else { return }
                self.complete(.failure(error))
            }
        }
    }

    func finish() {
        guard phase != .idle, !stopping else { return }
        stopping = true
        if phase == .waitingForAudio { complete(.success("")) }
        else { drain() } // Startup or an in-progress handover drains its tail in open().
    }

    private func complete(_ result: Result<String, Error>) {
        let callback = ended
        cancel()
        callback?(result)
    }

    func cancel() {
        generation = UUID()
        rotation?.cancel()
        rotation = nil
        restart?.cancel()
        restart = nil
        phase = .idle
        stopping = false
        sentBytes = 0
        quietBytes = 0
        buffered = []
        bufferedBytes = 0
        partial = nil
        committed = nil
        ended = nil
        engine.cancel()
    }
}
