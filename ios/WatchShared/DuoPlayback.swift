import AVFoundation
import Foundation

@MainActor
protocol DuoReading: AnyObject {
    func speak(_ text: String, language: String) -> Bool
    func stop()
}

/// Only the receiving device speaks. The synthesizer's FIFO stays independent
/// of the other device's capture and the phone's next translation request.
@MainActor
final class DuoVoice: DuoReading {
    private let speaker = AVSpeechSynthesizer()
    private var voice: AVSpeechSynthesisVoice?
    private var currentLanguage: String?

    init() { speaker.usesApplicationAudioSession = false }

    func speak(_ text: String, language: String) -> Bool {
        if currentLanguage != language || voice == nil {
            let locale = ["zh": "zh-CN", "en": "en-US", "ja": "ja-JP", "ko": "ko-KR", "fr": "fr-FR",
                          "de": "de-DE", "es": "es-ES", "ru": "ru-RU"][language] ?? language
            voice = AVSpeechSynthesisVoice(language: locale)
            currentLanguage = language
        }
        guard let voice, !text.isEmpty else { return false }
        let item = AVSpeechUtterance(string: text)
        item.voice = voice
        // Catch up gently when consecutive sentences arrive during playback.
        if speaker.isSpeaking { item.rate = AVSpeechUtteranceDefaultSpeechRate * 1.1 }
        speaker.speak(item)
        return true
    }

    func stop() { speaker.stopSpeaking(at: .immediate) }
}

/// A recognizer revision can turn a finished row back into a draft or remove
/// it from the visible page. Remember delivery by row ID across those changes,
/// including muted updates and wake baselines. Manual replay bypasses this.
struct DuoPlaybackHistory {
    private var sessionID: UUID?
    private var consumed = Set<UUID>()
    private var order: [UUID] = []

    mutating func claim(_ line: DuoLine, sessionID: UUID) -> Bool {
        guard line.hasTranslation else { return false }
        if self.sessionID != sessionID {
            self.sessionID = sessionID
            consumed.removeAll(keepingCapacity: true)
            order.removeAll(keepingCapacity: true)
        }
        guard consumed.insert(line.id).inserted else { return false }
        // Cover both the 200-row phone history and the 32-row Watch window
        // without retaining any spoken text or growing with a long session.
        if order.count == 256 { consumed.remove(order.removeFirst()) }
        order.append(line.id)
        return true
    }

    /// Process every accepted Watch snapshot, even when speech is disabled.
    /// A nil previous page means the connection is establishing a baseline.
    mutating func incoming(_ page: DuoSnapshot, after previous: DuoSnapshot?) -> [String] {
        guard page.stage != .inactive else { return [] }
        let live = previous?.sessionID == page.sessionID && page.speaker != .watch
        let old = previous?.lines ?? []
        let prior = Set(old.map(\.id))
        let lastKnown = page.lines.lastIndex { prior.contains($0.id) } ?? -1
        let unfinished = Set(old.filter { !$0.hasTranslation }.map(\.id))
        var result: [String] = []
        for (index, line) in page.lines.enumerated() where line.speaker == .phone {
            guard claim(line, sessionID: page.sessionID), live else { continue }
            // Older history can reappear when the wire byte budget changes.
            if index > lastKnown || unfinished.contains(line.id) { result.append(line.translation) }
        }
        return result
    }
}

private extension DuoLine {
    var hasTranslation: Bool { final && failed != true && !translation.isEmpty }
}

extension DuoSnapshot {
    func incomingTranslations(after previous: Self) -> [String] {
        var history = DuoPlaybackHistory()
        return history.incoming(self, after: previous)
    }
}
