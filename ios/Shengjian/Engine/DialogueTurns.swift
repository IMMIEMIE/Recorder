import Foundation
import NaturalLanguage

struct LiveRow: Identifiable, Equatable {
    var id: String
    var startMs: Int64
    var source = ""
    var translation = ""
    var sourceDone = false
    var translationDone = false
    var committed = false
    var incomplete = false
    var marker = ""
    var serviceChange = false
    var speaker: String?
    var sourceLanguage: String?
    var targetLanguage: String?
    var languageSwitch: String?
}

/// Each WebSocket assigns its own segment IDs. Match on the shared capture clock instead.
/// Keep one stable row ID even if the peer, its language or its audio arrives much later.
final class DialogueTurns {
    private final class Turn {
        let id = UUID().uuidString
        let startMs: Int64
        var sides: [LiveRow?] = [nil, nil]
        var played = false
        init(startMs: Int64) { self.startMs = startMs }
    }
    private let language: [String]
    private var turns: [Turn] = []
    private var byID: [String: Turn] = [:]
    private var clips: [String: Data] = [:]
    private var bytes = 0
    typealias Hypothesis = (language: String, confidence: Double)
    private let identify: (String) -> Hypothesis?

    init(_ pair: (String, String), identify: @escaping (String) -> Hypothesis? = DialogueTurns.detectLanguage) {
        language = [pair.0, pair.1]
        self.identify = identify
    }

    func observe(_ update: LiveRow, side: Int) -> LiveRow {
        let turn: Turn
        if let known = byID[update.id] {
            turn = known
        } else {
            let candidates = turns.reversed().filter { $0.sides[side] == nil && abs($0.startMs - update.startMs) <= 250 }
            if let match = candidates.min(by: { abs($0.startMs - update.startMs) < abs($1.startMs - update.startMs) }) {
                turn = match
            } else {
                turn = Turn(startMs: update.startMs)
                turns.append(turn)
                if turns.count > 200 {
                    for item in turns.removeFirst().sides.compactMap({ $0 }) {
                        byID.removeValue(forKey: item.id)
                        bytes -= clips.removeValue(forKey: item.id)?.count ?? 0
                    }
                }
            }
            byID[update.id] = turn
        }
        var row = update
        let old = turn.sides[side]
        if row.source == old?.source, row.sourceDone == old?.sourceDone {
            row.sourceLanguage = old?.sourceLanguage
        } else if row.sourceDone {
            // Short greetings often score below .6. Accept a weaker result only if its
            // script uniquely identifies the same side of the selected pair.
            if let best = identify(row.source),
               best.confidence >= 0.6 || (row.source.count <= 24 && best.language == scriptLanguage(row.source)) {
                row.sourceLanguage = best.language
            }
        } else {
            row.sourceLanguage = scriptLanguage(row.source)
        }
        turn.sides[side] = row

        let sender = sender(of: turn)
        let own = sender ?? 0
        let source = turn.sides[own]?.source.isEmpty == false ? turn.sides[own] : turn.sides[1 - own]
        let target = sender.flatMap { turn.sides[1 - $0] }
        return LiveRow(id: turn.id, startMs: turn.startMs, source: source?.source ?? "",
                       translation: target?.translation ?? "", sourceDone: source?.sourceDone == true,
                       translationDone: target?.translationDone == true, committed: target?.committed == true,
                       incomplete: source?.incomplete == true || target?.incomplete == true,
                       speaker: sender.map { $0 == 0 ? "A" : "B" } ?? "unknown",
                       sourceLanguage: sender.map { language[$0] } ?? source?.sourceLanguage,
                       targetLanguage: sender.map { language[1 - $0] })
    }

    private func sender(of turn: Turn) -> Int? {
        let detected = Set(turn.sides.compactMap { $0?.sourceLanguage })
        guard detected.count == 1, let code = detected.first else { return nil }
        return language.firstIndex(of: code)
    }

    /// A clip belongs to the receiving lane. Never leak the other lane's self-translation.
    func store(_ pcm: Data, for id: String) -> Bool {
        guard byID[id]?.played == false, clips[id] == nil else { return true }
        guard bytes + pcm.count <= 24_000 * 2 * 30 else { return false }
        clips[id] = pcm
        bytes += pcm.count
        return true
    }

    func release(healthy: [Bool]) -> [Data] {
        guard !clips.isEmpty else { return [] }
        var output: [Data] = []
        for turn in turns where !turn.played {
            let sides = turn.sides
            guard sides.indices.allSatisfy({ index in
                guard let row = sides[index], !row.source.isEmpty else { return !healthy[index] }
                return row.sourceDone
            }) else { continue }
            let receiverID = sender(of: turn).flatMap { sides[1 - $0]?.id }
            for row in sides.compactMap({ $0 }) where row.id != receiverID {
                bytes -= clips.removeValue(forKey: row.id)?.count ?? 0
            }
            if let id = receiverID, let clip = clips.removeValue(forKey: id) {
                output.append(clip)
                turn.played = true
                bytes -= clip.count
            }
        }
        return output
    }

    func clearAudio() {
        clips.removeAll()
        bytes = 0
    }

    static func detectLanguage(_ source: String) -> Hypothesis? {
        guard source.unicodeScalars.contains(where: CharacterSet.letters.contains) else { return nil }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(source)
        guard let best = recognizer.languageHypotheses(withMaximum: 1).first,
              let code = best.key.rawValue.components(separatedBy: "-").first else { return nil }
        return (code, best.value)
    }

    /// A script by itself is only enough for provisional display, never for releasing audio.
    private func scriptLanguage(_ text: String) -> String? {
        let letters = text.unicodeScalars.filter { CharacterSet.letters.contains($0) }
        guard !letters.isEmpty else { return nil }
        let candidates = language.filter { code in
            letters.allSatisfy { letter in
                switch letter.value {
                case 0x4E00...0x9FFF: return ["zh", "ja", "ko"].contains(code)
                case 0x3040...0x30FF: return code == "ja"
                case 0xAC00...0xD7AF: return code == "ko"
                case 0x0400...0x04FF: return code == "ru"
                case 0x0041...0x024F: return ["en", "es", "fr", "de"].contains(code)
                default: return false
                }
            }
        }
        return candidates.count == 1 ? candidates.first : nil
    }
}
