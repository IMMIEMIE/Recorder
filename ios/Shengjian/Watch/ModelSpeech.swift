import AVFoundation
import Speech

/// A single on-device analysis session for both phone and Watch PCM. Only
/// the transcriber's final results establish translation boundaries.
@MainActor
final class ModelSpeech {
    private var generation = UUID()
    private var analyzer: SpeechAnalyzer?
    private var input: AsyncStream<AnalyzerInput>.Continuation?
    private var convert: ((AVAudioPCMBuffer?) throws -> [AnalyzerInput])?
    private var results: Task<Void, Never>?
    private var finishing: Task<Void, Never>?
    private var ended: ((Result<String, Error>) -> Void)?

    func start(locale: Locale, draft: @escaping (String) -> Void,
               finalized: @escaping (String, Int64) -> Void,
               ended: @escaping (Result<String, Error>) -> Void) async throws -> Bool {
        cancel()
        let id = generation
        guard SpeechTranscriber.isAvailable,
              let locale = await SpeechTranscriber.supportedLocale(equivalentTo: locale)
        else { return false }
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [],
                                             reportingOptions: [.volatileResults], attributeOptions: [])
        guard await AssetInventory.status(forModules: [transcriber]) == .installed,
              let source = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000,
                                         channels: 1, interleaved: false)
        else { return false }
        let formats = await transcriber.availableCompatibleAudioFormats
        try Task.checkCancellation()
        guard generation == id else { throw CancellationError() }
        let format: AVAudioFormat
        if formats.contains(source) {
            format = source
        } else {
            #if compiler(>=6.4)
            guard #available(iOS 27, *), let target = formats.first else { return false }
            format = target
            let converter = AnalyzerInputConverter(analyzerFormat: target)
            convert = { buffer in
                if let buffer { return try converter.convert(buffer, at: nil) }
                return try converter.flush()
            }
            #else
            return false
            #endif
        }

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .bufferingOldest(64))
        self.analyzer = analyzer
        input = continuation
        do {
            try await analyzer.prepareToAnalyze(in: format)
            try Task.checkCancellation()
            guard generation == id else { throw CancellationError() }
            try await analyzer.start(inputSequence: stream)
            try Task.checkCancellation()
            guard generation == id else { throw CancellationError() }
        } catch {
            guard generation == id else { throw CancellationError() }
            cancel()
            try Task.checkCancellation()
            return false
        }
        self.ended = ended
        results = Task { [weak self] in
            var cursor = Cursor()
            do {
                for try await result in transcriber.results {
                    guard !Task.isCancelled, self?.generation == id else { return }
                    switch cursor.receive(String(result.text.characters), range: result.range, final: result.isFinal) {
                    case .draft(let text): draft(text)
                    case .committed(let text, let ms): finalized(text, ms)
                    case nil: break
                    }
                }
                if self?.finishing == nil {
                    self?.complete(id, .failure(AIError.message(tr("turn_speech_interrupted"))))
                }
            } catch { self?.complete(id, .failure(error)) }
        }
        return true
    }

    func append(_ pcm: Data) {
        guard input != nil, finishing == nil, !pcm.isEmpty else { return }
        guard let buffer = TurnSpeech.audioBuffer(pcm) else {
            complete(generation, .failure(AIError.message(tr("err_mic_unsupported"))))
            return
        }
        do { try enqueue(convert?(buffer) ?? [AnalyzerInput(buffer: buffer)]) }
        catch { complete(generation, .failure(error)) }
    }

    private func enqueue(_ frames: [AnalyzerInput]) throws {
        for frame in frames {
            guard case .enqueued = input?.yield(frame) else {
                throw AIError.message(tr("turn_speech_interrupted"))
            }
        }
    }

    func finish() {
        guard let analyzer, let results, finishing == nil else { return }
        let id = generation
        do { try enqueue(convert?(nil) ?? []) }
        catch { complete(id, .failure(error)); return }
        input?.finish()
        input = nil
        finishing = Task { [weak self] in
            do {
                try await analyzer.finalizeAndFinishThroughEndOfInput()
                // A final phrase may still be awaiting its turn on MainActor.
                await results.value
                self?.complete(id, .success(""))
            } catch { self?.complete(id, .failure(error)) }
        }
    }

    private func complete(_ id: UUID, _ result: Result<String, Error>) {
        guard generation == id else { return }
        let callback = ended
        if case .success = result { analyzer = nil }
        cancel()
        callback?(result)
    }

    func cancel() {
        generation = UUID()
        ended = nil
        results?.cancel()
        results = nil
        finishing?.cancel()
        finishing = nil
        input?.finish()
        input = nil
        convert = nil
        if let analyzer { Task { await analyzer.cancelAndFinishNow() } }
        analyzer = nil
    }

    /// SpeechTranscriber delivers phrases in audio order. Retain only a time
    /// cursor so two genuine occurrences of the same words remain distinct.
    struct Cursor {
        enum Event: Equatable {
            case draft(String)
            case committed(String, Int64)
        }

        private var through = CMTime.zero

        mutating func receive(_ rawText: String, range: CMTimeRange, final: Bool) -> Event? {
            let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, range.start.isNumeric, range.end.isNumeric, range.duration > .zero,
                  range.start >= through else { return nil }
            guard final else { return .draft(text) }
            let lastMs = through.convertScale(1000, method: .default).value
            through = range.end
            return .committed(text, through.convertScale(1000, method: .default).value - lastMs)
        }
    }
}
