import AVFoundation
import Speech

/// Each segment owns a fresh local speech request. Both microphones provide mono
/// 16 kHz PCM through append(), so this class never starts or changes a route.
@MainActor
final class TurnSpeech {
    private var token: UUID?
    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var deadline: Task<Void, Never>?
    private var interruption: NSObjectProtocol?
    private var partial: ((String) -> Void)?
    private var ended: ((Result<String, Error>) -> Void)?
    private var transcript = Transcript()
    private var model: ModelSpeech?
    var usesModelFinals: Bool { model != nil }
    private(set) var provisionalEnding = true
    private var finishing = false

    private static let locales = [
        "zh": "zh-CN", "en": "en-US", "ja": "ja-JP", "ko": "ko-KR",
        "fr": "fr-FR", "de": "de-DE", "es": "es-ES", "ru": "ru-RU"
    ]
    private static let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000,
                                             channels: 1, interleaved: false)

    deinit {
        deadline?.cancel()
        task?.cancel()
        if let interruption { NotificationCenter.default.removeObserver(interruption) }
    }

    func start(language: String, partial: @escaping (String) -> Void,
               finalized: @escaping (String, Int64) -> Void = { _, _ in },
               ended: @escaping (Result<String, Error>) -> Void) async throws {
        cancel()
        try Task.checkCancellation()
        guard let identifier = Self.locales[language] else {
            throw AIError.message(tr("turn_speech_unavailable"))
        }
        let id = UUID()
        token = id
        var status = SFSpeechRecognizer.authorizationStatus()
        if status == .notDetermined {
            status = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
            }
        }
        // Authorization can complete after the user closes or restarts the conversation.
        guard token == id, !Task.isCancelled else { throw CancellationError() }
        guard status == .authorized else { throw AIError.message(tr("turn_speech_permission")) }
        // Use the installed long-form model without triggering downloads. A
        // device with only the dictation pack can still work fully offline.
        let locale = Locale(identifier: identifier)
        let candidate = ModelSpeech()
        model = candidate
        let available = try await candidate.start(locale: locale, draft: partial,
                                                  finalized: finalized, ended: ended)
        guard token == id, !Task.isCancelled else { throw CancellationError() }
        if available { return }
        model = nil
        guard let service = SFSpeechRecognizer(locale: locale),
              service.locale.language.languageCode?.identifier == language,
              service.isAvailable, service.supportsOnDeviceRecognition else {
            throw AIError.message(tr("turn_speech_unavailable"))
        }

        let input = SFSpeechAudioBufferRecognitionRequest()
        input.requiresOnDeviceRecognition = true
        input.shouldReportPartialResults = true
        input.taskHint = .dictation
        input.addsPunctuation = true
        self.partial = partial
        self.ended = ended
        recognizer = service
        request = input
        interruption = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  type == AVAudioSession.InterruptionType.began.rawValue else { return }
            Task { @MainActor in
                guard let self, self.token == id else { return }
                self.complete(.failure(AIError.message(tr("turn_speech_interrupted"))))
            }
        }
        // Consume hypotheses and the final callback in the order Speech delivers them.
        service.queue = .main
        task = service.recognitionTask(with: input) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString ?? ""
            let span = result.flatMap(Transcript.span)
            let provisional = result?.speechRecognitionMetadata == nil
            let final = result?.isFinal == true
            let failed = error != nil
            // Speech can close a request during a long pause. A quiet
            // segment is valid and should not stop a continuous turn.
            let noSpeech = (error as NSError?)?.domain == "kAFAssistantErrorDomain"
                && (error as NSError?)?.code == 1110
            DispatchQueue.main.async { [weak self] in
                guard let self, self.token == id else { return }
                let changed = self.transcript.update(text, span: span)
                if final {
                    self.complete(.success(self.transcript.confirmedText(for: text)))
                } else if noSpeech {
                    self.complete(.success(""))
                } else {
                    // Metadata alone isn't a delimiter. In fallback dictation
                    // it can corroborate punctuation already in the output.
                    if changed || (!provisional && self.provisionalEnding) {
                        self.provisionalEnding = provisional
                        self.partial?(self.transcript.text)
                    }
                    if failed, self.token == id {
                        self.complete(.failure(AIError.message(tr("turn_speech_interrupted"))))
                    }
                }
            }
        }
    }

    func append(_ pcm: Data) {
        if let model { model.append(pcm); return }
        guard let request, !finishing, !pcm.isEmpty else { return }
        guard let buffer = Self.audioBuffer(pcm) else {
            complete(.failure(AIError.message(tr("err_mic_unsupported"))))
            return
        }
        request.append(buffer)
    }

    static func audioBuffer(_ pcm: Data) -> AVAudioPCMBuffer? {
        guard let format, !pcm.isEmpty, pcm.count.isMultiple(of: 2),
              let count = AVAudioFrameCount(exactly: pcm.count / 2),
              let audio = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count),
              let storage = audio.int16ChannelData?[0] else { return nil }
        audio.frameLength = count
        pcm.copyBytes(to: UnsafeMutableRawBufferPointer(start: storage, count: pcm.count))
        return audio
    }

    func finish() {
        if let model { model.finish(); return }
        guard let id = token, let request, !finishing else { return }
        finishing = true
        request.endAudio()
        deadline?.cancel()
        deadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            guard let self, self.token == id else { return }
            self.complete(.failure(AIError.message(tr("turn_speech_interrupted"))))
        }
    }

    func cancel() {
        token = nil
        deadline?.cancel()
        deadline = nil
        if let interruption { NotificationCenter.default.removeObserver(interruption) }
        interruption = nil
        if !finishing { request?.endAudio() }
        task?.cancel()
        task = nil
        request = nil
        recognizer = nil
        finishing = false
        transcript = Transcript()
        provisionalEnding = true
        model?.cancel()
        model = nil
        partial = nil
        ended = nil
    }

    private func complete(_ result: Result<String, Error>) {
        let callback = ended
        cancel()
        callback?(result)
    }

    /// A single local request can roll over to a fresh hypothesis after a pause.
    /// Keep previous utterances immutable, with one revisable tail.
    struct Transcript {
        private var prefix = ""
        private var draft = ""
        private var range: Range<TimeInterval>?
        var text: String { DuoSentences.join(prefix, draft) }
        private static let stops = "。！？.!?"

        static func span(_ result: SFSpeechRecognitionResult) -> Range<TimeInterval>? {
            let segments = result.bestTranscription.segments
            if let first = segments.first, let last = segments.last,
               first.timestamp >= 0, last.timestamp >= first.timestamp, last.duration > 0 {
                return first.timestamp..<(last.timestamp + last.duration)
            }
            if let info = result.speechRecognitionMetadata, info.speechStartTimestamp >= 0,
               info.speechDuration > 0 {
                return info.speechStartTimestamp..<(info.speechStartTimestamp + info.speechDuration)
            }
            return nil
        }

        mutating func update(_ hypothesis: String, span: Range<TimeInterval>? = nil) -> Bool {
            let next = hypothesis.trimmingCharacters(in: .whitespacesAndNewlines)
            guard next.contains(where: Self.spoken) else { return false }
            let previous = text
            let startsLater = if let range, let span { span.lowerBound >= range.upperBound } else { false }
            let resets = if let range, let span {
                span.lowerBound < range.lowerBound ||
                    (span.lowerBound == 0 && span.upperBound < range.upperBound)
            } else { true }
            let sameAudio = !startsLater && !resets
            let cumulative = !prefix.isEmpty && !startsLater && Self.hasPrefix(next, prefix)
                && !Self.hasPrefix(next, draft)
            let expands = Self.hasPrefix(next, previous) && Self.key(next) != Self.key(previous)
            if cumulative || expands {
                // The latest full hypothesis supersedes earlier punctuation.
                prefix = ""
            } else if !sameAudio && !draft.isEmpty {
                if startsLater {
                    preserve(draft)
                } else if let head = droppedSentences(before: next) {
                    preserve(head)
                } else if Self.endsSentence(draft) && !Self.hasPrefix(next, draft) &&
                          (span != nil || Self.endsSentence(next)) {
                    preserve(draft)
                }
            }
            draft = next
            range = span
            return previous != text
        }

        private mutating func preserve(_ part: String) {
            prefix = DuoSentences.join(prefix, part)
            // Nonoverlapping ranges can represent consecutive words. Only an
            // actual sentence end in the transcription justifies a newline.
            if Self.endsSentence(part) { prefix += "\n" }
        }

        private static func hasPrefix(_ text: String, _ prefix: String) -> Bool {
            let target = key(prefix)
            guard !target.isEmpty, key(text).hasPrefix(target) else { return false }
            // Do not match a trailing "I" to the beginning of "I'll" or
            // an isolated "a" to "apple" when the recognition window rolls.
            var n = target.count
            for i in text.indices where spoken(text[i]) {
                n -= 1
                if n == 0 {
                    let next = text.index(after: i)
                    guard next < text.endIndex, text[i].isASCII else { return true }
                    return !(text[next].isASCII && spoken(text[next])) && !"'’".contains(text[next])
                }
            }
            return false
        }

        private static func spoken(_ c: Character) -> Bool { c.isLetter || c.isNumber }
        private static func key(_ text: String) -> String { text.filter(spoken).lowercased() }
        private static func endsSentence(_ text: String) -> Bool {
            guard let last = text.last(where: { !"”’」』\"')）".contains($0) }) else { return false }
            return stops.contains(last)
        }

        /// A rolling window can start at the last *incomplete* sentence of the
        /// previous callback. Only keep the sentences that fell out of the window.
        private func droppedSentences(before next: String) -> String? {
            guard draft.contains(where: { Self.stops.contains($0) }) else { return nil }
            guard !Self.hasPrefix(next, draft) else { return nil }
            for stop in draft.indices where Self.stops.contains(draft[stop]) {
                let tail = String(draft[draft.index(after: stop)...])
                if Self.hasPrefix(next, tail) {
                    return String(draft[...stop])
                }
            }
            return nil
        }

        // An empty final callback can follow a nonempty draft. It confirms no text.
        func confirmedText(for finalHypothesis: String) -> String {
            finalHypothesis.contains(where: Self.spoken) ? text : ""
        }

        var result: Result<String, Error> {
            text.isEmpty ? .failure(AIError.message(tr("turn_speech_empty"))) : .success(text)
        }
    }
}
