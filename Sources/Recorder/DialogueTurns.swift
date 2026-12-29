import Foundation
import NaturalLanguage

// Allow for Float classifier scores promoted to Double on Android.
private let scoreEpsilon = 1e-7

/// Text from one lane, with its onset on the common capture clock.
/// The original batch API supplies finalized text unless marked otherwise.
struct DialogueUtterance {
    let startMs: Int64
    let source: String
    let translation: String
    let sourceLanguage: String?
    let hypotheses: [String: Double]
    let sourceDone: Bool
    let translationDone: Bool

    init(
        startMs: Int64,
        source: String,
        translation: String,
        sourceLanguage: String?,
        hypotheses: [String: Double] = [:],
        sourceDone: Bool = true,
        translationDone: Bool = true
    ) {
        self.startMs = startMs
        self.source = source
        self.translation = translation
        self.sourceLanguage = sourceLanguage
        self.hypotheses = hypotheses
        self.sourceDone = sourceDone
        self.translationDone = translationDone
    }
}

struct DialogueTurn: Equatable {
    let startMs: Int64
    let speaker: String
    let source: String
    let sourceLanguage: String?
    let sourcesDone: Bool
    let translationA: String
    let translationADone: Bool
    let translationB: String
    let translationBDone: Bool
    let translation: String
    let translationDone: Bool
    let targetLanguage: String?
}

/// Unicode letter script histogram and matrix-language predicates (docs/DIALOGUE.md #87).
struct ScriptProfile: Equatable {
    var han: Int = 0
    var kana: Int = 0
    var hangul: Int = 0
    var cyrillic: Int = 0
    var latin: Int = 0
    var latinWords: Int = 0
    var other: Int = 0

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

    func merged(with other: ScriptProfile) -> ScriptProfile {
        ScriptProfile(
            han: han + other.han,
            kana: kana + other.kana,
            hangul: hangul + other.hangul,
            cyrillic: cyrillic + other.cyrillic,
            latin: latin + other.latin,
            latinWords: latinWords + other.latinWords,
            other: self.other + other.other
        )
    }

    static func isLatinLetter(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        return CharacterSet.letters.contains(scalar) && ((0x0041...0x024F).contains(v) || (0x1E00...0x1EFF).contains(v))
    }

    static func analyze(_ text: String) -> ScriptProfile {
        var profile = ScriptProfile()
        var inLatinWord = false
        for scalar in text.precomposedStringWithCanonicalMapping.unicodeScalars {
            guard CharacterSet.letters.contains(scalar) else {
                inLatinWord = false
                continue
            }
            let v = scalar.value
            if (0x3400...0x4DBF).contains(v) || (0x4E00...0x9FFF).contains(v)
                || (0xF900...0xFAFF).contains(v) || (0x20000...0x2FA1F).contains(v) {
                profile.han += 1
                inLatinWord = false
            } else if (0x3040...0x30FF).contains(v) || (0x31F0...0x31FF).contains(v)
                        || (0xFF66...0xFF9D).contains(v) {
                profile.kana += 1
                inLatinWord = false
            } else if (0xAC00...0xD7AF).contains(v) || (0x1100...0x11FF).contains(v)
                        || (0x3130...0x318F).contains(v) {
                profile.hangul += 1
                inLatinWord = false
            } else if (0x0400...0x04FF).contains(v) || (0x0500...0x052F).contains(v) {
                profile.cyrillic += 1
                inLatinWord = false
            } else if (0x0041...0x024F).contains(v) || (0x1E00...0x1EFF).contains(v) {
                profile.latin += 1
                if !inLatinWord {
                    profile.latinWords += 1
                    inLatinWord = true
                }
            } else {
                profile.other += 1
                inLatinWord = false
            }
        }
        return profile
    }
}

enum DialogueTurns {
    private static let latinLanguages: Set<String> = ["en", "fr", "de", "es"]
    private static let hanLanguages: Set<String> = ["zh", "ja"]

    /// Normalizes a BCP-47 / locale code to its lowercase ISO-639-1 base code (e.g. "zh-Hans" -> "zh").
    static func normalizeLanguageCode(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return "" }
        return trimmed.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? trimmed
    }

    /// Removes Latin letters from non-Latin matrix utterances so the system language classifier is not
    /// overwhelmed by embedded English terms (e.g. "用 React 写页面" -> "用 写页面").
    static func nonLatinSlice(_ text: String) -> String {
        var scalars: [Unicode.Scalar] = []
        var previousSpace = false
        for scalar in text.precomposedStringWithCanonicalMapping.unicodeScalars {
            if ScriptProfile.isLatinLetter(scalar) {
                if !previousSpace && !scalars.isEmpty {
                    scalars.append(" ")
                    previousSpace = true
                }
                continue
            }
            if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                if !previousSpace && !scalars.isEmpty {
                    scalars.append(" ")
                    previousSpace = true
                }
            } else {
                scalars.append(scalar)
                previousSpace = false
            }
        }
        while scalars.last == " " { scalars.removeLast() }
        return String(String.UnicodeScalarView(scalars))
    }

    static func scriptLanguage(_ text: String, languageA: String, languageB: String) -> String? {
        scriptDecision(profile: ScriptProfile.analyze(text), languageA: languageA, languageB: languageB)?.language
    }

    static func isNonLatinMatrixScript(_ text: String, languageA: String, languageB: String) -> Bool {
        scriptDecision(profile: ScriptProfile.analyze(text), languageA: languageA, languageB: languageB)?.nonLatinExclusive == true
    }

    private static func scriptDecision(
        profile: ScriptProfile,
        languageA: String,
        languageB: String
    ) -> (language: String, nonLatinExclusive: Bool)? {
        guard profile.totalLetters > 0 else { return nil }
        let a = normalizeLanguageCode(languageA)
        let b = normalizeLanguageCode(languageB)
        let pair = a == b ? [a] : [a, b]
        if profile.isKanaMatrix {
            return pair.contains("ja") ? ("ja", true) : nil
        }
        if profile.isHangulMatrix {
            return pair.contains("ko") ? ("ko", true) : nil
        }
        if profile.isCyrillicMatrix {
            return pair.contains("ru") ? ("ru", true) : nil
        }
        if profile.isHanMatrix {
            let matches = pair.filter { hanLanguages.contains($0) }
            return matches.count == 1 ? (matches[0], true) : nil
        }
        if profile.isLatinMatrix {
            let matches = pair.filter { latinLanguages.contains($0) }
            return matches.count == 1 ? (matches[0], false) : nil
        }
        return nil
    }

    private static func hasPairExclusiveMatrix(profile: ScriptProfile, languageA: String, languageB: String) -> Bool {
        let pair: Set<String> = [normalizeLanguageCode(languageA), normalizeLanguageCode(languageB)]
        if pair.contains("ja") && profile.isKanaMatrix { return true }
        if pair.contains("ko") && profile.isHangulMatrix { return true }
        if pair.contains("ru") && profile.isCyrillicMatrix { return true }
        if (pair.contains("zh") || pair.contains("ja")) && profile.isHanMatrix { return true }
        return false
    }

    private static func rawLanguageHypotheses(_ text: String) -> [String: Double] {
        guard text.unicodeScalars.contains(where: CharacterSet.letters.contains) else { return [:] }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        var dist: [String: Double] = [:]
        for (lang, prob) in recognizer.languageHypotheses(withMaximum: 5) {
            guard prob.isFinite, prob > 0 else { continue }
            let code = normalizeLanguageCode(lang.rawValue)
            guard !code.isEmpty, code != "und" else { continue }
            dist[code] = min(1.0, (dist[code] ?? 0.0) + prob)
        }
        return dist
    }

    /// Full language probability distribution (top 5, base ISO-639-1 codes merged & capped at 1.0),
    /// with non-Latin matrix slicing to counter Latin character bias on code-switched utterances.
    static func detectLanguageHypotheses(_ source: String) -> [String: Double] {
        let profile = ScriptProfile.analyze(source)
        guard profile.totalLetters > 0 else { return [:] }
        if (profile.isHanMatrix || profile.isKanaMatrix || profile.isHangulMatrix) && profile.latinWords > 0 {
            let slice = nonLatinSlice(source)
            let sliceDist = rawLanguageHypotheses(slice)
            if let best = sliceDist.values.max(), best + scoreEpsilon >= 0.60 {
                return sliceDist
            }
        }
        return rawLanguageHypotheses(source)
    }

    static func detectLanguage(_ source: String) -> String? {
        let dist = detectLanguageHypotheses(source)
        guard let best = bestEntry(in: dist), best.value + scoreEpsilon >= 0.60 else { return nil }
        return best.key
    }

    /// TTS anti-crosstalk rule (#86): only allow translated audio playback for settled turns with a
    /// resolved speaker ("A" -> Lane 1, "B" -> Lane 0). Never play audio for "unknown" turns.
    static func playbackLane(for turn: DialogueTurn) -> Int? {
        guard turn.sourcesDone else { return nil }
        switch turn.speaker {
        case "A": return 1
        case "B": return 0
        default: return nil
        }
    }

    static func shouldPlayAudio(
        for turn: DialogueTurn,
        lane: Int? = nil,
        allHealthySourcesDone: Bool = true
    ) -> Bool {
        guard allHealthySourcesDone, let allowed = playbackLane(for: turn) else { return false }
        if let lane { return lane == allowed }
        return true
    }

    /// Gradually extend the settled window; start a new one whenever the A/B language pair changes.
    static func align(_ a: [DialogueUtterance], _ b: [DialogueUtterance], languageA: String, languageB: String) -> [DialogueTurn] {
        let langA = normalizeLanguageCode(languageA)
        let langB = normalizeLanguageCode(languageB)
        precondition(langA != langB)
        let left = a.sorted { $0.startMs < $1.startMs }
        let right = b.sorted { $0.startMs < $1.startMs }
        var i = 0, j = 0
        var turns: [DialogueTurn] = []
        while i < left.count || j < right.count {
            let x = i < left.count ? left[i] : nil
            let y = j < right.count ? right[j] : nil
            let takeLeft = y == nil || (x != nil && x!.startMs <= y!.startMs)
            let first = takeLeft ? x! : y!
            let other = takeLeft ? y : x
            let next = takeLeft ? left.dropFirst(i + 1).first : right.dropFirst(j + 1).first
            let match = other.map { other in
                let distance = other.startMs - first.startMs
                return distance <= 250 && (next.map { abs($0.startMs - other.startMs) >= distance } ?? true)
            } ?? false
            let fromA = takeLeft || match ? x : nil
            let fromB = !takeLeft || match ? y : nil
            let resolved = resolveTurn(fromA: fromA, fromB: fromB, languageA: langA, languageB: langB)
            let own = resolved.speaker == "B" ? fromB : fromA
            let source = [own, fromA, fromB]
                .compactMap { $0?.source }
                .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? ""
            let translationA = fromA?.translation ?? ""
            let translationB = fromB?.translation ?? ""
            let doneA = fromA?.translationDone == true
            let doneB = fromB?.translationDone == true
            let (translation, translationDone, targetLanguage) = primaryTranslation(
                speaker: resolved.speaker,
                translationA: translationA,
                doneA: doneA,
                translationB: translationB,
                doneB: doneB,
                languageA: languageA,
                languageB: languageB
            )
            turns.append(.init(
                startMs: first.startMs,
                speaker: resolved.speaker,
                source: source,
                sourceLanguage: resolved.sourceLanguage,
                sourcesDone: fromA?.sourceDone != false && fromB?.sourceDone != false,
                translationA: translationA,
                translationADone: doneA,
                translationB: translationB,
                translationBDone: doneB,
                translation: translation,
                translationDone: translationDone,
                targetLanguage: targetLanguage
            ))
            if fromA != nil { i += 1 }
            if fromB != nil { j += 1 }
        }
        return turns
    }

    private static func primaryTranslation(
        speaker: String,
        translationA: String,
        doneA: Bool,
        translationB: String,
        doneB: Bool,
        languageA: String,
        languageB: String
    ) -> (String, Bool, String?) {
        switch speaker {
        case "A":
            return (translationB, doneB, languageB)
        case "B":
            return (translationA, doneA, languageA)
        default:
            if !translationA.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return (translationA, doneA, languageA)
            }
            if !translationB.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return (translationB, doneB, languageB)
            }
            return ("", doneA && doneB, nil)
        }
    }

    private static func effectiveHypotheses(for utterance: DialogueUtterance) -> [String: Double] {
        guard utterance.sourceDone, !utterance.source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return [:]
        }
        if !utterance.hypotheses.isEmpty {
            var normalized: [String: Double] = [:]
            for (rawCode, prob) in utterance.hypotheses where prob.isFinite && prob > 0 {
                let code = normalizeLanguageCode(rawCode)
                guard !code.isEmpty, code != "und" else { continue }
                normalized[code] = min(1.0, (normalized[code] ?? 0.0) + prob)
            }
            return normalized
        }
        if let raw = utterance.sourceLanguage {
            let code = normalizeLanguageCode(raw)
            if !code.isEmpty && code != "und" {
                return [code: 1.0]
            }
        }
        return [:]
    }

    private static func bestEntry(in dist: [String: Double]) -> (key: String, value: Double)? {
        dist.max { lhs, rhs in
            lhs.value == rhs.value ? lhs.key > rhs.key : lhs.value < rhs.value
        }
    }

    /// Strict D0 -> D5 + T1/T2 joint routing decision (docs/DIALOGUE.md #87).
    private static func resolveTurn(
        fromA: DialogueUtterance?,
        fromB: DialogueUtterance?,
        languageA: String,
        languageB: String
    ) -> (speaker: String, sourceLanguage: String?) {
        let dist0 = fromA.map(effectiveHypotheses) ?? [:]
        let dist1 = fromB.map(effectiveHypotheses) ?? [:]
        let activeDists = [dist0, dist1].filter { !$0.isEmpty }
        var fusedDist: [String: Double] = [:]
        if !activeDists.isEmpty {
            let divisor = Double(activeDists.count)
            for dist in activeDists {
                for (k, v) in dist {
                    fusedDist[k, default: 0.0] += v / divisor
                }
            }
        }

        let profile0 = fromA.map { ScriptProfile.analyze($0.source) }
        let profile1 = fromB.map { ScriptProfile.analyze($0.source) }
        let script0 = profile0.flatMap { scriptDecision(profile: $0, languageA: languageA, languageB: languageB) }
        let script1 = profile1.flatMap { scriptDecision(profile: $0, languageA: languageA, languageB: languageB) }

        let hardScriptConflict: Bool
        let scriptVote: String?
        let scriptVoteIsNonLatin: Bool
        if let s0 = script0, let s1 = script1, s0.language != s1.language {
            hardScriptConflict = true
            scriptVote = nil
            scriptVoteIsNonLatin = false
        } else {
            hardScriptConflict = false
            let chosen = script0 ?? script1
            scriptVote = chosen?.language
            scriptVoteIsNonLatin = chosen?.nonLatinExclusive ?? false
        }

        let combinedProfile: ScriptProfile = {
            if hardScriptConflict { return ScriptProfile() }
            switch (profile0, profile1) {
            case (let p0?, let p1?):
                if p0.totalLetters == 0 { return p1 }
                if p1.totalLetters == 0 { return p0 }
                return p0.merged(with: p1)
            case (let p0?, nil): return p0
            case (nil, let p1?): return p1
            case (nil, nil): return ScriptProfile()
            }
        }()

        let pairExclusiveMatrix = !hardScriptConflict
            && hasPairExclusiveMatrix(profile: combinedProfile, languageA: languageA, languageB: languageB)

        let scoreA = fusedDist[languageA] ?? 0.0
        let scoreB = fusedDist[languageB] ?? 0.0
        let pairSum = scoreA + scoreB
        let otherDist = fusedDist.filter { $0.key != languageA && $0.key != languageB }
        let topOther = bestEntry(in: otherDist)
        let topOtherLang = topOther?.key
        let topOtherScore = topOther?.value ?? 0.0
        let topGlobal = bestEntry(in: fusedDist)
        let topLang = topGlobal?.key

        func speakerFor(_ code: String) -> String {
            code == languageA ? "A" : "B"
        }

        // D0: High-confidence two-lane hard conflict protection.
        if !dist0.isEmpty && !dist1.isEmpty,
           let top0 = bestEntry(in: dist0),
           let top1 = bestEntry(in: dist1),
           top0.value + scoreEpsilon >= 0.70, top1.value + scoreEpsilon >= 0.70,
           ((top0.key == languageA && top1.key == languageB) || (top0.key == languageB && top1.key == languageA)) {
            return ("unknown", nil)
        }

        // D1: Confident third-party language protection (hand off to #86 dual-sided display).
        // Pure Han is shared by Chinese and Japanese, so a confident out-of-pair
        // classification of one cannot be assigned to the other solely by script.
        let otherHan = combinedProfile.isHanMatrix && combinedProfile.latinWords == 0
            && (topOtherLang == "zh" || topOtherLang == "ja")
        if let otherLang = topOtherLang, !pairExclusiveMatrix || otherHan,
           ((topOtherScore + scoreEpsilon >= 0.75 && pairSum + scoreEpsilon < 0.25)
            || (topOtherScore + scoreEpsilon >= 0.60 && pairSum + scoreEpsilon < 0.15 && scriptVote == nil)) {
            return ("unknown", otherLang)
        }

        // D2a: Non-Latin pair-exclusive matrix script takes precedence.
        if let sv = scriptVote, scriptVoteIsNonLatin {
            return (speakerFor(sv), sv)
        }

        // D2b: Strong single-language confidence winner.
        if scoreA + scoreEpsilon >= 0.60 && scoreA - scoreB + scoreEpsilon >= 0.15 && scoreA + scoreEpsilon >= topOtherScore {
            return ("A", languageA)
        }
        if scoreB + scoreEpsilon >= 0.60 && scoreB - scoreA + scoreEpsilon >= 0.15 && scoreB + scoreEpsilon >= topOtherScore {
            return ("B", languageB)
        }

        // D3a: Relative advantage within the active pair & cross-script interference resistance.
        if topOtherScore + scoreEpsilon < 0.75 {
            let (hiCode, hiScore, loScore) = scoreA >= scoreB
                ? (languageA, scoreA, scoreB)
                : (languageB, scoreB, scoreA)
            if hiScore + scoreEpsilon >= 0.40
                && hiScore - loScore + scoreEpsilon >= 0.20
                && hiScore + scoreEpsilon >= loScore * 2.0 && hiScore + scoreEpsilon >= topOtherScore {
                return (speakerFor(hiCode), hiCode)
            }
            if pairExclusiveMatrix && hiScore + scoreEpsilon >= 0.20
                && hiScore - loScore + scoreEpsilon >= 0.15
                && hiScore + scoreEpsilon >= loScore * 2.0 {
                return (speakerFor(hiCode), hiCode)
            }
            if pairSum + scoreEpsilon >= 0.65 {
                if let sv = scriptVote {
                    return (speakerFor(sv), sv)
                }
                if hiScore - loScore + scoreEpsilon >= 0.08 {
                    return (speakerFor(hiCode), hiCode)
                }
            }
        }

        // D3b: Short-utterance and classifier-less script fallback.
        if let sv = scriptVote {
            if fusedDist.isEmpty {
                return (speakerFor(sv), sv)
            }
            let primarySource = [fromA?.source, fromB?.source]
                .compactMap { $0 }
                .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? ""
            let scalarCount = primarySource.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars.count
            if scalarCount <= 24 && (topLang == sv || (fusedDist[sv] ?? 0.0) + scoreEpsilon >= topOtherScore) {
                return (speakerFor(sv), sv)
            }
        }

        // D4: Translation divergence tie-breaker (T1 / T2).
        // Translation differences can only resolve ties within the pair. An unrelated
        // script or a stronger third-language candidate must leave both lanes silent.
        let pairScript = pairExclusiveMatrix || (combinedProfile.isLatinMatrix
            && (latinLanguages.contains(languageA) || latinLanguages.contains(languageB)))
        if pairScript, topOtherScore <= max(scoreA, scoreB) + scoreEpsilon,
           (topOtherScore + scoreEpsilon < 0.60 || pairExclusiveMatrix),
           let lane0 = fromA, let lane1 = fromB,
           lane0.sourceDone, lane1.sourceDone, lane0.translationDone, lane1.translationDone {
            if let decided = resolveByTranslationDivergence(
                lane0: lane0,
                lane1: lane1,
                languageA: languageA,
                languageB: languageB,
                scoreA: scoreA,
                scoreB: scoreB
            ) {
                return decided
            }
        }

        // D5: Safe fallback.
        return ("unknown", topOtherScore + scoreEpsilon >= 0.60 ? topOtherLang : nil)
    }

    private static func resolveByTranslationDivergence(
        lane0: DialogueUtterance,
        lane1: DialogueUtterance,
        languageA: String,
        languageB: String,
        scoreA: Double,
        scoreB: Double
    ) -> (speaker: String, sourceLanguage: String?)? {
        let source0 = lane0.source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? lane1.source : lane0.source
        let source1 = lane1.source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? lane0.source : lane1.source
        let source0Norm = normalizeForCompare(source0)
        let source1Norm = normalizeForCompare(source1)
        let trans0Norm = normalizeForCompare(lane0.translation)
        let trans1Norm = normalizeForCompare(lane1.translation)

        let lane0Echo = !trans0Norm.isEmpty
            && (trans0Norm == source0Norm || (!source1Norm.isEmpty && trans0Norm == source1Norm))
        let lane1Echo = !trans1Norm.isEmpty
            && (trans1Norm == source1Norm || (!source0Norm.isEmpty && trans1Norm == source0Norm))

        let lane0Translated = isSubstantiallyTranslated(
            transNorm: trans0Norm,
            transRaw: lane0.translation,
            sourceNorm: source0Norm,
            sourceRaw: source0,
            targetLang: languageA,
            isEcho: lane0Echo
        )
        let lane1Translated = isSubstantiallyTranslated(
            transNorm: trans1Norm,
            transRaw: lane1.translation,
            sourceNorm: source1Norm,
            sourceRaw: source1,
            targetLang: languageB,
            isEcho: lane1Echo
        )

        // T1: Single-sided empty translation (e.g. Gemini echoTargetLanguage: false).
        if trans0Norm.isEmpty && !trans1Norm.isEmpty {
            if lane1Translated && scoreB + scoreEpsilon < 0.60 {
                return ("A", languageA)
            }
            return nil
        }
        if trans1Norm.isEmpty && !trans0Norm.isEmpty {
            if lane0Translated && scoreA + scoreEpsilon < 0.60 {
                return ("B", languageB)
            }
            return nil
        }

        // T2: Source-side echo vs target-side rewrite.
        if !trans0Norm.isEmpty && !trans1Norm.isEmpty {
            if lane0Echo && lane1Translated && !lane1Echo && scoreB + scoreEpsilon < 0.60 {
                return ("A", languageA)
            }
            if lane1Echo && lane0Translated && !lane0Echo && scoreA + scoreEpsilon < 0.60 {
                return ("B", languageB)
            }
        }
        return nil
    }

    private static func normalizeForCompare(_ text: String) -> String {
        let filtered = text.lowercased().precomposedStringWithCanonicalMapping.unicodeScalars.filter {
            !CharacterSet.whitespacesAndNewlines.contains($0)
                && !CharacterSet.punctuationCharacters.contains($0)
        }
        return String(String.UnicodeScalarView(filtered))
    }

    private static func isSubstantiallyTranslated(
        transNorm: String,
        transRaw: String,
        sourceNorm: String,
        sourceRaw: String,
        targetLang: String,
        isEcho: Bool
    ) -> Bool {
        guard !transNorm.isEmpty, !isEcho else { return false }
        if introducedTargetScript(trans: transRaw, source: sourceRaw, targetLang: targetLang) {
            return true
        }
        return charJaccard(sourceNorm, transNorm) < 0.5
    }

    private static func introducedTargetScript(trans: String, source: String, targetLang: String) -> Bool {
        let t = ScriptProfile.analyze(trans)
        let s = ScriptProfile.analyze(source)
        switch normalizeLanguageCode(targetLang) {
        case "ja": return t.kana > 0 && s.kana == 0
        case "ko": return t.hangul > 0 && s.hangul == 0
        case "ru": return t.cyrillic > 0 && s.cyrillic == 0
        case "zh": return t.han > 0 && s.han == 0
        case "en", "fr", "de", "es": return t.latin > 0 && s.latin == 0
        default: return false
        }
    }

    private static func charJaccard(_ a: String, _ b: String) -> Double {
        let setA = Set(a.unicodeScalars)
        let setB = Set(b.unicodeScalars)
        let union = setA.union(setB).count
        guard union > 0 else { return 1.0 }
        return Double(setA.intersection(setB).count) / Double(union)
    }
}
