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
    var translationA = ""
    var translationADone = false
    var translationB = ""
    var translationBDone = false
    var endMs: Int64?
    // Presentation only. Never commit an unfinished translation to history.
    var dialogueSettled = false
}

struct ScriptProfile: Equatable {
    var han = 0
    var kana = 0
    var hangul = 0
    var cyrillic = 0
    var latin = 0
    var latinWords = 0
    var other = 0

    init() {}

    init(_ text: String) {
        var inLatinWord = false
        for scalar in text.precomposedStringWithCanonicalMapping.unicodeScalars {
            guard CharacterSet.letters.contains(scalar) else {
                inLatinWord = false
                continue
            }
            if Self.isLatinScalar(scalar) {
                latin += 1
                if !inLatinWord {
                    latinWords += 1
                    inLatinWord = true
                }
            } else {
                inLatinWord = false
                if Self.isHanScalar(scalar) {
                    han += 1
                } else if Self.isKanaScalar(scalar) {
                    kana += 1
                } else if Self.isHangulScalar(scalar) {
                    hangul += 1
                } else if Self.isCyrillicScalar(scalar) {
                    cyrillic += 1
                } else {
                    other += 1
                }
            }
        }
    }

    var totalLetters: Int { han + kana + hangul + cyrillic + latin + other }

    var isKanaMatrix: Bool {
        kana > 0 && hangul == 0 && cyrillic == 0 && other == 0
            && (latinWords == 0 || (han + kana) >= latinWords || kana >= 2)
    }

    var isHangulMatrix: Bool {
        hangul > 0 && kana == 0 && cyrillic == 0 && other == 0
            && (latinWords == 0 || (han + hangul) >= latinWords || hangul >= 2)
    }

    var isCyrillicMatrix: Bool {
        cyrillic > 0 && han == 0 && kana == 0 && hangul == 0 && other == 0
            && (latinWords == 0 || cyrillic >= latin)
    }

    var isHanMatrix: Bool {
        guard han > 0 && kana == 0 && hangul == 0 && cyrillic == 0 && other == 0 else { return false }
        if latinWords == 0 { return true }
        let ratio = Double(han) / Double(han + latinWords)
        return (han >= 2 && ratio + 1e-9 >= 0.55) || (han >= 3 && ratio + 1e-9 >= 0.50)
    }

    var isLatinMatrix: Bool {
        guard latin > 0 && cyrillic == 0 && other == 0 else { return false }
        let cjk = han + kana + hangul
        if cjk == 0 { return true }
        return latinWords >= 3 && Double(latinWords) / Double(latinWords + cjk) + 1e-9 >= 0.60
    }

    static func + (lhs: ScriptProfile, rhs: ScriptProfile) -> ScriptProfile {
        var combined = ScriptProfile()
        combined.han = lhs.han + rhs.han
        combined.kana = lhs.kana + rhs.kana
        combined.hangul = lhs.hangul + rhs.hangul
        combined.cyrillic = lhs.cyrillic + rhs.cyrillic
        combined.latin = lhs.latin + rhs.latin
        combined.latinWords = lhs.latinWords + rhs.latinWords
        combined.other = lhs.other + rhs.other
        return combined
    }

    static func isHanScalar(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.value {
        case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x2FA1F: return true
        default: return false
        }
    }

    static func isKanaScalar(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.value {
        case 0x3040...0x30FF, 0x31F0...0x31FF, 0xFF66...0xFF9D: return true
        default: return false
        }
    }

    static func isHangulScalar(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.value {
        case 0xAC00...0xD7AF, 0x1100...0x11FF, 0x3130...0x318F: return true
        default: return false
        }
    }

    static func isCyrillicScalar(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.value {
        case 0x0400...0x04FF, 0x0500...0x052F: return true
        default: return false
        }
    }

    static func isLatinScalar(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.value {
        case 0x0041...0x024F, 0x1E00...0x1EFF: return true
        default: return false
        }
    }
}

/// Each WebSocket assigns its own segment IDs. Match on the shared capture clock instead.
/// Keep one stable row ID even if the peer, its language or its audio arrives much later.
final class DialogueTurns {
    private final class Turn {
        let id = UUID().uuidString
        let startMs: Int64
        var sides: [LiveRow?] = [nil, nil]
        var hypotheses: [Distribution] = [[:], [:]]
        var played = false
        var nextStart: Int64?
        var firstFinal: Int64?
        var endMs: Int64?
        var changedAt: Int64 = 0
        var settled = false
        let sequence: Int
        var order: (Int64, Int) { (startMs, sequence) }

        init(startMs: Int64, sequence: Int) {
            self.startMs = startMs
            self.sequence = sequence
        }

        func expired(at time: Int64) -> Bool {
            let end = endMs ?? min(nextStart ?? Int64.max, firstFinal ?? Int64.max)
            return end < time - 5_000
        }
    }

    private struct Decision {
        let sender: Int?
        let sourceLanguage: String?
        let awaitingTieBreaker: Bool
    }

    private static let latinLanguageCodes: Set<String> = ["en", "fr", "de", "es"]
    // Allow for Float classifier scores promoted to Double on Android.
    private static let eps = 1e-7

    private let language: [String]
    private var turns: [Turn] = []
    private var byID: [String: Turn] = [:]
    private var clips: [String: Data] = [:]
    private var bytes = 0
    private var sequence = 0
    private var started: (Int64, Int)?
    private var finishing = false
    private var tail: Turn?
    private var pending: [(turn: Turn, id: String)] = []
    var pendingCount: Int { pending.count }
    private let now: () -> Int64

    typealias Hypothesis = (language: String, confidence: Double)
    typealias Distribution = [String: Double]
    private let identify: (String) -> Distribution

    init(_ pair: (String, String), now: (() -> Int64)? = nil,
         identify: @escaping (String) -> Distribution = DialogueTurns.detectLanguages) {
        language = [pair.0, pair.1]
        self.identify = identify
        let origin = ProcessInfo.processInfo.systemUptime
        self.now = now ?? { Int64((ProcessInfo.processInfo.systemUptime - origin) * 1000) }
    }

    convenience init(_ pair: (String, String),
                     identifySingle: @escaping (String) -> Hypothesis?) {
        self.init(pair, identify: { text in
            guard let best = identifySingle(text) else { return [:] }
            return [best.language: best.confidence]
        })
    }

    func observe(_ update: LiveRow, side: Int) -> LiveRow {
        let turn: Turn
        if let known = byID[update.id] {
            turn = known
        } else {
            // Equal sample offsets are common for fast consecutive Gemini turns. Pair ties FIFO.
            let candidates = turns.filter { $0.sides[side] == nil && abs($0.startMs - update.startMs) <= 250 }
            if let match = candidates.min(by: { abs($0.startMs - update.startMs) < abs($1.startMs - update.startMs) }) {
                turn = match
            } else {
                turn = Turn(startMs: update.startMs, sequence: sequence)
                sequence += 1
                let index = turns.lastIndex { $0.startMs <= update.startMs }.map { $0 + 1 } ?? 0
                if index > 0 { turns[index - 1].nextStart = update.startMs }
                if index < turns.count { turn.nextStart = turns[index].startMs }
                turns.insert(turn, at: index)
                if turns.count > 200 {
                    let oldest = turns.removeFirst()
                    discardAudio(for: oldest)
                    for item in oldest.sides.compactMap({ $0 }) { byID.removeValue(forKey: item.id) }
                }
            }
            if turns.contains(where: { $0 === turn }) { byID[update.id] = turn }
        }

        let old = turn.sides[side]
        let row = update
        if row.source != old?.source || row.translation != old?.translation { turn.changedAt = now() }
        if row.sourceDone, turn.firstFinal == nil { turn.firstFinal = now() }
        if let end = row.endMs, end > turn.startMs { turn.endMs = min(turn.endMs ?? Int64.max, end) }
        if row.source != old?.source || row.sourceDone != old?.sourceDone {
            if row.sourceDone {
                turn.hypotheses[side] = Self.normalizeDistribution(identify(row.source))
            } else {
                turn.hypotheses[side] = [:]
            }
        }
        turn.sides[side] = row
        // Interrupted Gemini source text will never finalize. Quarantine the whole turn
        // immediately, including clips delivered after this update.
        if row.incomplete {
            turn.settled = true
            if !row.sourceDone { discardAudio(for: turn) }
        }

        let decision = resolve(turn)
        let own = decision.sender ?? 0
        let sourceRow = turn.sides[own]?.source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? turn.sides[own] : turn.sides[1 - own]
        let translationA = turn.sides[0]?.translation ?? ""
        let translationADone = turn.sides[0]?.translationDone == true
        let translationB = turn.sides[1]?.translation ?? ""
        let translationBDone = turn.sides[1]?.translationDone == true

        let primaryTranslation: String
        let primaryTranslationDone: Bool
        let primaryCommitted: Bool
        let primaryTargetLanguage: String?
        if let sender = decision.sender {
            let receiving = turn.sides[1 - sender]
            primaryTranslation = receiving?.translation ?? ""
            primaryTranslationDone = receiving?.translationDone == true
            primaryCommitted = receiving?.committed == true
            primaryTargetLanguage = language[1 - sender]
        } else if !translationA.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            primaryTranslation = translationA
            primaryTranslationDone = translationADone
            primaryCommitted = turn.sides[0]?.committed == true
            primaryTargetLanguage = language[0]
        } else if !translationB.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            primaryTranslation = translationB
            primaryTranslationDone = translationBDone
            primaryCommitted = turn.sides[1]?.committed == true
            primaryTargetLanguage = language[1]
        } else {
            primaryTranslation = ""
            primaryTranslationDone = translationADone && translationBDone
            primaryCommitted = turn.sides.allSatisfy { $0?.committed == true }
            primaryTargetLanguage = nil
        }

        let incomplete = turn.sides.contains { $0?.incomplete == true }
        return LiveRow(
            id: turn.id,
            startMs: turn.startMs,
            source: sourceRow?.source ?? "",
            translation: primaryTranslation,
            sourceDone: sourceRow?.sourceDone == true,
            translationDone: primaryTranslationDone,
            committed: primaryCommitted,
            incomplete: incomplete,
            speaker: decision.sender.map { $0 == 0 ? "A" : "B" } ?? "unknown",
            sourceLanguage: decision.sourceLanguage,
            targetLanguage: primaryTargetLanguage,
            translationA: translationA,
            translationADone: translationADone,
            translationB: translationB,
            translationBDone: translationBDone,
            endMs: turn.endMs,
            dialogueSettled: turn.settled
        )
    }

    /// Return only newly settled row IDs. Late text still updates the original row.
    func settleDrafts(all: Bool = false) -> Set<String> {
        let time = now()
        var ids = Set<String>()
        for turn in turns where !turn.settled {
            guard all || (turn !== turns.last && time - turn.changedAt >= 3_000) else { continue }
            turn.settled = true
            if turn.sides.contains(where: { $0?.translationDone != true }) { ids.insert(turn.id) }
        }
        return ids
    }

    func finish(allowTail: Bool) {
        // Some providers withhold the active utterance until finish(). Never replay an accumulated queue.
        finishing = true
        if allowTail, let last = turns.last, last.sides.contains(where: { $0?.sourceDone == false }) {
            tail = last
            if last.endMs == nil { last.endMs = now() }
        }
        for turn in turns where turn !== tail { discardAudio(for: turn) }
    }

    private func stale(_ turn: Turn) -> Bool {
        (finishing && turn !== tail) || turn.played || turn.expired(at: now()) || (started.map { turn.order <= $0 } ?? false)
    }

    func expireClips() {
        guard !clips.isEmpty else { return }
        for turn in turns where !turn.played && stale(turn) { discardAudio(for: turn) }
    }

    /// Cache only complete clips and shed old ones under memory pressure.
    func store(_ pcm: Data, for id: String) -> Bool {
        guard let turn = byID[id], clips[id] == nil, !pcm.isEmpty else { return true }
        guard !stale(turn) else { discardAudio(for: turn); return true }
        let limit = 24_000 * 2 * 30
        if bytes + pcm.count > limit {
            for older in turns where older.order < turn.order && bytes + pcm.count > limit {
                discardAudio(for: older)
            }
            guard bytes + pcm.count <= limit else { discardAudio(for: turn); return false }
        }
        clips[id] = pcm
        bytes += pcm.count
        return true
    }

    private func discardAudio(for turn: Turn) {
        pending.removeAll { $0.turn === turn }
        for row in turn.sides.compactMap({ $0 }) {
            bytes -= clips.removeValue(forKey: row.id)?.count ?? 0
        }
        turn.played = true
    }

    /// Re-evaluate both lanes before admission and again before playback.
    func prepare(healthy: [Bool]) {
        pending.removeAll(keepingCapacity: true)
        guard !clips.isEmpty else { return }
        for turn in turns where !turn.played {
            let sides = turn.sides
            if stale(turn) {
                discardAudio(for: turn)
                continue
            }
            guard sides.indices.allSatisfy({ index in
                guard let row = sides[index], !row.source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return !healthy[index] }
                return row.sourceDone
            }) else { continue }

            let decision = resolve(turn)
            guard let sender = decision.sender else {
                if decision.awaitingTieBreaker && healthy.allSatisfy({ $0 }) { continue }
                discardAudio(for: turn)
                continue
            }

            if let ownID = sides[sender]?.id { bytes -= clips.removeValue(forKey: ownID)?.count ?? 0 }
            if let id = sides[1 - sender]?.id, clips[id] != nil {
                pending.append((turn, id))
                if pending.count > 2 { discardAudio(for: pending[0].turn) }
            }
        }
    }

    /// Only send one sentence to hardware. Its completion will request the next one.
    func release(healthy: [Bool]) -> [Data] {
        prepare(healthy: healthy)
        guard let next = pending.first, let clip = clips[next.id] else { return [] }
        started = next.turn.order
        for turn in turns where !turn.played && turn.order <= next.turn.order { discardAudio(for: turn) }
        return [clip]
    }

    func clearAudio() {
        for turn in turns { turn.played = true }
        pending.removeAll()
        clips.removeAll()
        bytes = 0
    }

    // MARK: - Joint Decision (D0 -> D5)

    private func resolve(_ turn: Turn) -> Decision {
        let langA = language[0]
        let langB = language[1]
        let side0 = turn.sides[0]
        let side1 = turn.sides[1]
        let text0 = side0?.source.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let text1 = side1?.source.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let dist0 = text0.isEmpty ? [:] : turn.hypotheses[0]
        let dist1 = text1.isEmpty ? [:] : turn.hypotheses[1]

        // D0: Two-lane high-confidence hard conflict protection.
        if !dist0.isEmpty && !dist1.isEmpty,
           let top0 = Self.topHypothesis(dist0),
           let top1 = Self.topHypothesis(dist1) {
            let conflictAB = top0.key == langA && top0.value + Self.eps >= 0.70
                && top1.key == langB && top1.value + Self.eps >= 0.70
            let conflictBA = top0.key == langB && top0.value + Self.eps >= 0.70
                && top1.key == langA && top1.value + Self.eps >= 0.70
            if conflictAB || conflictBA {
                return Decision(sender: nil, sourceLanguage: nil, awaitingTieBreaker: false)
            }
        }

        // Fuse non-empty distributions by averaging per language code.
        let nonEmptyDists = [dist0, dist1].filter { !$0.isEmpty }
        var fusedDist: Distribution = [:]
        if !nonEmptyDists.isEmpty {
            let count = Double(nonEmptyDists.count)
            for dist in nonEmptyDists {
                for (code, score) in dist {
                    fusedDist[code, default: 0.0] += score / count
                }
            }
        }

        let profile0 = text0.isEmpty ? ScriptProfile() : ScriptProfile(text0)
        let profile1 = text1.isEmpty ? ScriptProfile() : ScriptProfile(text1)
        let script0 = text0.isEmpty ? nil : Self.scriptLanguage(profile: profile0, languageA: langA, languageB: langB)
        let script1 = text1.isEmpty ? nil : Self.scriptLanguage(profile: profile1, languageA: langA, languageB: langB)
        let nonLatin0 = text0.isEmpty ? false : Self.isNonLatinMatrixScript(profile: profile0, languageA: langA, languageB: langB)
        let nonLatin1 = text1.isEmpty ? false : Self.isNonLatinMatrixScript(profile: profile1, languageA: langA, languageB: langB)

        let scriptConflict = !text0.isEmpty && !text1.isEmpty && script0 != nil && script1 != nil && script0 != script1
        let scriptVote: String? = scriptConflict ? nil : (script0 ?? script1)
        let scriptVoteIsNonLatin: Bool = scriptConflict ? false : (script0 != nil ? nonLatin0 : nonLatin1)

        let mergedProfile: ScriptProfile
        if scriptConflict {
            mergedProfile = ScriptProfile()
        } else if !text0.isEmpty && !text1.isEmpty {
            mergedProfile = profile0 + profile1
        } else if !text0.isEmpty {
            mergedProfile = profile0
        } else {
            mergedProfile = profile1
        }

        let hasPairExclusiveMatrix = !scriptConflict && (
            (language.contains("ja") && mergedProfile.isKanaMatrix)
            || (language.contains("ko") && mergedProfile.isHangulMatrix)
            || (language.contains("ru") && mergedProfile.isCyrillicMatrix)
            || ((language.contains("zh") || language.contains("ja")) && mergedProfile.isHanMatrix)
        )

        let scoreA = fusedDist[langA] ?? 0.0
        let scoreB = fusedDist[langB] ?? 0.0
        let pairSum = scoreA + scoreB
        let sortedAll = fusedDist.sorted { lhs, rhs in
            lhs.value == rhs.value ? lhs.key < rhs.key : lhs.value > rhs.value
        }
        let topLang = sortedAll.first?.key
        let topOther = sortedAll.first { $0.key != langA && $0.key != langB }
        let topOtherLang = topOther?.key
        let topOtherScore = topOther?.value ?? 0.0

        // D1: Clear third-party language protection -> keep unknown for #86 dual-side display.
        // Pure Han is shared by Chinese and Japanese, so a confident out-of-pair
        // classification of one cannot be assigned to the other solely by script.
        let otherHan = mergedProfile.isHanMatrix && mergedProfile.latinWords == 0
            && (topOtherLang == "zh" || topOtherLang == "ja")
        if let otherLang = topOtherLang, !hasPairExclusiveMatrix || otherHan {
            if (topOtherScore + Self.eps >= 0.75 && pairSum + Self.eps < 0.25)
                || (topOtherScore + Self.eps >= 0.60 && pairSum + Self.eps < 0.15 && scriptVote == nil) {
                return Decision(sender: nil, sourceLanguage: otherLang, awaitingTieBreaker: false)
            }
        }

        // D2a: Non-Latin exclusive matrix script priority.
        if let vote = scriptVote, scriptVoteIsNonLatin, let idx = language.firstIndex(of: vote) {
            return Decision(sender: idx, sourceLanguage: vote, awaitingTieBreaker: false)
        }

        // D2b: Strong single-language confidence.
        if scoreA + Self.eps >= 0.60 && scoreA - scoreB + Self.eps >= 0.15 && scoreA + Self.eps >= topOtherScore {
            return Decision(sender: 0, sourceLanguage: langA, awaitingTieBreaker: false)
        }
        if scoreB + Self.eps >= 0.60 && scoreB - scoreA + Self.eps >= 0.15 && scoreB + Self.eps >= topOtherScore {
            return Decision(sender: 1, sourceLanguage: langB, awaitingTieBreaker: false)
        }

        // D3a: Relative in-pair lead and cross-script interference resistance.
        if topOtherScore + Self.eps < 0.75 {
            let hiIdx = scoreA >= scoreB ? 0 : 1
            let hiCode = language[hiIdx]
            let hiScore = hiIdx == 0 ? scoreA : scoreB
            let loScore = hiIdx == 0 ? scoreB : scoreA

            // 1. Same-script / general relative lead.
            if hiScore + Self.eps >= 0.40
                && hiScore - loScore + Self.eps >= 0.20
                && hiScore + Self.eps >= loScore * 2.0
                && hiScore + Self.eps >= topOtherScore {
                return Decision(sender: hiIdx, sourceLanguage: hiCode, awaitingTieBreaker: false)
            }
            // 2. Cross-script matrix interference resistance.
            if hasPairExclusiveMatrix
                && hiScore + Self.eps >= 0.20
                && hiScore - loScore + Self.eps >= 0.15
                && hiScore + Self.eps >= loScore * 2.0 {
                return Decision(sender: hiIdx, sourceLanguage: hiCode, awaitingTieBreaker: false)
            }
            // 3. Bilingual code-switching vote-split fusion.
            if pairSum + Self.eps >= 0.65 {
                if let vote = scriptVote, let idx = language.firstIndex(of: vote) {
                    return Decision(sender: idx, sourceLanguage: vote, awaitingTieBreaker: false)
                }
                if hiScore - loScore + Self.eps >= 0.08 {
                    return Decision(sender: hiIdx, sourceLanguage: hiCode, awaitingTieBreaker: false)
                }
            }
        }

        // D3b: Short utterance and empty-classifier (streaming / pre-API 29) script fallback.
        if let vote = scriptVote, let idx = language.firstIndex(of: vote) {
            if fusedDist.isEmpty {
                return Decision(sender: idx, sourceLanguage: vote, awaitingTieBreaker: false)
            }
            let isShort = (text0.isEmpty ? text1 : text0).unicodeScalars.count <= 24
            let voteScore = fusedDist[vote] ?? 0.0
            if isShort && (topLang == vote || voteScore + Self.eps >= topOtherScore) {
                return Decision(sender: idx, sourceLanguage: vote, awaitingTieBreaker: false)
            }
        }

        // D4: Translation difference tie-breaker (T1 / T2).
        // Translation differences can only resolve ties within the pair. An unrelated
        // script or a stronger third-language candidate must leave both lanes silent.
        let pairScript = hasPairExclusiveMatrix || (mergedProfile.isLatinMatrix
            && (Self.latinLanguageCodes.contains(langA) || Self.latinLanguageCodes.contains(langB)))
        let tieBreakerEligible = pairScript && topOtherScore <= max(scoreA, scoreB) + Self.eps
            && (topOtherScore + Self.eps < 0.60 || hasPairExclusiveMatrix)
        if tieBreakerEligible, let s0 = side0, let s1 = side1 {
            if s0.sourceDone && s1.sourceDone && s0.translationDone && s1.translationDone {
                if let winner = resolveByTranslations(
                    source0: text0, trans0: s0.translation,
                    source1: text1, trans1: s1.translation,
                    scoreA: scoreA, scoreB: scoreB
                ) {
                    return Decision(sender: winner, sourceLanguage: language[winner], awaitingTieBreaker: false)
                }
            } else {
                return Decision(
                    sender: nil,
                    sourceLanguage: topOtherScore + Self.eps >= 0.60 ? topOtherLang : nil,
                    awaitingTieBreaker: true
                )
            }
        }

        // D5: Safe fallback.
        let fallbackLang = topOtherScore + Self.eps >= 0.60 ? topOtherLang : nil
        return Decision(sender: nil, sourceLanguage: fallbackLang, awaitingTieBreaker: false)
    }

    private func resolveByTranslations(
        source0: String, trans0: String,
        source1: String, trans1: String,
        scoreA: Double, scoreB: Double
    ) -> Int? {
        let langA = language[0]
        let langB = language[1]
        let normS0 = Self.normalizeForComparison(source0)
        let normS1 = Self.normalizeForComparison(source1)
        let normT0 = Self.normalizeForComparison(trans0)
        let normT1 = Self.normalizeForComparison(trans1)

        let effectiveS0 = source0.isEmpty ? source1 : source0
        let effectiveS1 = source1.isEmpty ? source0 : source1
        let effectiveNormS0 = normS0.isEmpty ? normS1 : normS0
        let effectiveNormS1 = normS1.isEmpty ? normS0 : normS1

        // T1: Single-sided empty translation (e.g. Gemini echoTargetLanguage: false).
        if normT0.isEmpty && !normT1.isEmpty {
            let lane1Echo = Self.isEcho(normT1, against: normS1, and: normS0)
            if Self.laneTranslated(
                trans: trans1, normTrans: normT1,
                source: effectiveS1, normSource: effectiveNormS1,
                targetLang: langB, echo: lane1Echo
            ) && scoreB + Self.eps < 0.60 {
                return 0
            }
            return nil
        }
        if normT1.isEmpty && !normT0.isEmpty {
            let lane0Echo = Self.isEcho(normT0, against: normS0, and: normS1)
            if Self.laneTranslated(
                trans: trans0, normTrans: normT0,
                source: effectiveS0, normSource: effectiveNormS0,
                targetLang: langA, echo: lane0Echo
            ) && scoreA + Self.eps < 0.60 {
                return 1
            }
            return nil
        }

        // T2: Source-side echo vs target-side rewrite when both translations are non-empty.
        guard !normT0.isEmpty && !normT1.isEmpty else { return nil }
        let lane0Echo = Self.isEcho(normT0, against: normS0, and: normS1)
        let lane1Echo = Self.isEcho(normT1, against: normS1, and: normS0)
        let lane0Translated = Self.laneTranslated(
            trans: trans0, normTrans: normT0,
            source: effectiveS0, normSource: effectiveNormS0,
            targetLang: langA, echo: lane0Echo
        )
        let lane1Translated = Self.laneTranslated(
            trans: trans1, normTrans: normT1,
            source: effectiveS1, normSource: effectiveNormS1,
            targetLang: langB, echo: lane1Echo
        )

        if lane0Echo && lane1Translated && !lane1Echo && scoreB + Self.eps < 0.60 {
            return 0
        }
        if lane1Echo && lane0Translated && !lane0Echo && scoreA + Self.eps < 0.60 {
            return 1
        }
        return nil
    }

    private static func isEcho(_ normTrans: String, against primary: String, and secondary: String) -> Bool {
        (!primary.isEmpty && normTrans == primary) || (!secondary.isEmpty && normTrans == secondary)
    }

    private static func laneTranslated(
        trans: String,
        normTrans: String,
        source: String,
        normSource: String,
        targetLang: String,
        echo: Bool
    ) -> Bool {
        guard !echo, !normTrans.isEmpty else { return false }
        let transProfile = ScriptProfile(trans)
        let sourceProfile = ScriptProfile(source)
        if introducesTargetScript(transProfile: transProfile, sourceProfile: sourceProfile, targetLang: targetLang) {
            return true
        }
        return charJaccard(normSource, normTrans) < 0.5
    }

    private static func introducesTargetScript(
        transProfile: ScriptProfile,
        sourceProfile: ScriptProfile,
        targetLang: String
    ) -> Bool {
        switch targetLang {
        case "ja": return transProfile.kana > 0 && sourceProfile.kana == 0
        case "ko": return transProfile.hangul > 0 && sourceProfile.hangul == 0
        case "ru": return transProfile.cyrillic > 0 && sourceProfile.cyrillic == 0
        case "zh": return transProfile.han > 0 && sourceProfile.han == 0
        case "en", "fr", "de", "es": return transProfile.latin > 0 && sourceProfile.latin == 0
        default: return false
        }
    }

    private static func normalizeForComparison(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in text.lowercased().precomposedStringWithCanonicalMapping.unicodeScalars {
            if CharacterSet.whitespacesAndNewlines.contains(scalar)
                || CharacterSet.punctuationCharacters.contains(scalar) {
                continue
            }
            scalars.append(scalar)
        }
        return String(scalars)
    }

    private static func charJaccard(_ lhs: String, _ rhs: String) -> Double {
        let a = Set(lhs.unicodeScalars)
        let b = Set(rhs.unicodeScalars)
        let union = a.union(b)
        guard !union.isEmpty else { return 1.0 }
        return Double(a.intersection(b).count) / Double(union.count)
    }

    private static func topHypothesis(_ dist: Distribution) -> (key: String, value: Double)? {
        dist.sorted { lhs, rhs in
            lhs.value == rhs.value ? lhs.key < rhs.key : lhs.value > rhs.value
        }.first
    }

    // MARK: - Language Identification & Script Rules

    static func normalizeLanguageCode(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty, trimmed != "und" else { return nil }
        let base = trimmed.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? ""
        return base.isEmpty ? nil : base
    }

    static func normalizeDistribution(_ raw: Distribution) -> Distribution {
        var result: Distribution = [:]
        for (key, value) in raw where value.isFinite && value > 0 {
            guard let code = normalizeLanguageCode(key) else { continue }
            result[code] = min(1.0, (result[code] ?? 0.0) + value)
        }
        return result
    }

    static func nonLatinSlice(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(text.unicodeScalars.count)
        for scalar in text.precomposedStringWithCanonicalMapping.unicodeScalars {
            if CharacterSet.letters.contains(scalar) && ScriptProfile.isLatinScalar(scalar) {
                continue
            }
            scalars.append(scalar)
        }
        return String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func rawDetectLanguages(_ source: String) -> Distribution {
        guard source.unicodeScalars.contains(where: CharacterSet.letters.contains) else { return [:] }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(source)
        var dist: Distribution = [:]
        for (language, confidence) in recognizer.languageHypotheses(withMaximum: 5) {
            guard language != .undetermined, confidence.isFinite, confidence > 0,
                  let code = normalizeLanguageCode(language.rawValue) else { continue }
            dist[code] = min(1.0, (dist[code] ?? 0.0) + confidence)
        }
        return dist
    }

    static func detectLanguages(_ source: String) -> Distribution {
        let profile = ScriptProfile(source)
        guard profile.totalLetters > 0 else { return [:] }
        let fullDist = rawDetectLanguages(source)
        if (profile.isHanMatrix || profile.isKanaMatrix || profile.isHangulMatrix) && profile.latinWords > 0 {
            let slice = nonLatinSlice(source)
            let sliceDist = rawDetectLanguages(slice)
            if let maxScore = sliceDist.values.max(), maxScore + eps >= 0.60 {
                return sliceDist
            }
        }
        return fullDist
    }

    static func detectLanguage(_ source: String) -> Hypothesis? {
        guard let top = topHypothesis(detectLanguages(source)) else { return nil }
        return (top.key, top.value)
    }

    /// Script-based routing used for streaming pre-detection, matrix-language priority, and fallback.
    static func scriptLanguage(_ text: String, languageA: String, languageB: String) -> String? {
        scriptLanguage(profile: ScriptProfile(text), languageA: languageA, languageB: languageB)
    }

    static func isNonLatinMatrixScript(_ text: String, languageA: String, languageB: String) -> Bool {
        isNonLatinMatrixScript(profile: ScriptProfile(text), languageA: languageA, languageB: languageB)
    }

    private static func scriptLanguage(profile: ScriptProfile, languageA: String, languageB: String) -> String? {
        guard profile.totalLetters > 0 else { return nil }
        let pair = [languageA, languageB]
        if profile.isKanaMatrix {
            return pair.contains("ja") ? "ja" : nil
        }
        if profile.isHangulMatrix {
            return pair.contains("ko") ? "ko" : nil
        }
        if profile.isCyrillicMatrix {
            return pair.contains("ru") ? "ru" : nil
        }
        if profile.isHanMatrix {
            let matches = pair.filter { $0 == "zh" || $0 == "ja" }
            return matches.count == 1 ? matches.first : nil
        }
        if profile.isLatinMatrix {
            let matches = pair.filter { latinLanguageCodes.contains($0) }
            return matches.count == 1 ? matches.first : nil
        }
        return nil
    }

    private static func isNonLatinMatrixScript(profile: ScriptProfile, languageA: String, languageB: String) -> Bool {
        guard profile.totalLetters > 0 else { return false }
        let pair = [languageA, languageB]
        if profile.isKanaMatrix {
            return pair.contains("ja")
        }
        if profile.isHangulMatrix {
            return pair.contains("ko")
        }
        if profile.isCyrillicMatrix {
            return pair.contains("ru")
        }
        if profile.isHanMatrix {
            let matches = pair.filter { $0 == "zh" || $0 == "ja" }
            return matches.count == 1
        }
        return false
    }
}
