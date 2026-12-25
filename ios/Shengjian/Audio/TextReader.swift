import AVFoundation
import Observation

// On-demand system read-aloud, independent of the live voice audio session.
@MainActor @Observable final class TextReader: NSObject, AVSpeechSynthesizerDelegate {
    private let speaker = AVSpeechSynthesizer()
    private(set) var original: Bool?
    private var current: AVSpeechUtterance?

    func read(_ text: String, language: String, original: Bool) -> Bool {
        let code = language.isEmpty ? GraphLanguages.detect(text) ?? "" : language
        let locale = ["zh-Hans": "zh-CN", "zh-Hant": "zh-TW"][code] ?? code
        guard !locale.isEmpty, let voice = AVSpeechSynthesisVoice(language: locale) else { return false }
        speaker.delegate = self
        let item = AVSpeechUtterance(string: text)
        item.voice = voice
        current = item
        self.original = original
        speaker.speak(item)
        return true
    }

    func stop() {
        speaker.stopSpeaking(at: .immediate)
        current = nil
        original = nil
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            if self?.current === utterance { self?.stop() }
        }
    }
}
