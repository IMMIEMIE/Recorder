package com.localrecorder.live

import java.text.Normalizer
import kotlin.math.abs

// TextClassifier reports Float probabilities. Preserve exact boundary cases after promotion.
private const val SCORE_EPSILON = 1e-7

/** A finalized utterance from one lane. startMs is on the shared capture timeline, including after reconnect. */
data class DialogueUtterance(
    val startMs: Long,
    val source: String,
    val translation: String,
    val sourceLanguage: String? = null,
    val hypotheses: Map<String, Double> = emptyMap(),
)

data class DialogueTurn(
    val startMs: Long,
    val speaker: String, // A, B, or unknown. The receiving panel is the other side.
    val source: String,
    val sourceLanguage: String?,
    val translation: String,
    val targetLanguage: String?,
    val translationA: String = "",
    val translationADone: Boolean = false,
    val translationB: String = "",
    val translationBDone: Boolean = false,
)

data class ScriptProfile(
    val han: Int = 0,
    val kana: Int = 0,
    val hangul: Int = 0,
    val cyrillic: Int = 0,
    val latin: Int = 0,
    val latinWords: Int = 0,
    val other: Int = 0,
) {
    operator fun plus(other: ScriptProfile) = ScriptProfile(
        han + other.han, kana + other.kana, hangul + other.hangul, cyrillic + other.cyrillic,
        latin + other.latin, latinWords + other.latinWords, this.other + other.other,
    )

    val totalLetters: Int get() = han + kana + hangul + cyrillic + latin + other

    val isKanaMatrix: Boolean
        get() = kana > 0 && hangul == 0 && cyrillic == 0 && other == 0 &&
            (latinWords == 0 || (han + kana) >= latinWords || kana >= 2)

    val isHangulMatrix: Boolean
        get() = hangul > 0 && kana == 0 && cyrillic == 0 && other == 0 &&
            (latinWords == 0 || (han + hangul) >= latinWords || hangul >= 2)

    val isCyrillicMatrix: Boolean
        get() = cyrillic > 0 && han == 0 && kana == 0 && hangul == 0 && other == 0 &&
            (latinWords == 0 || cyrillic >= latin)

    val isHanMatrix: Boolean
        get() = han > 0 && kana == 0 && hangul == 0 && cyrillic == 0 && other == 0 && (
            latinWords == 0 ||
                (han >= 2 && han.toDouble() / (han + latinWords) + 1e-9 >= 0.55) ||
                (han >= 3 && han.toDouble() / (han + latinWords) + 1e-9 >= 0.50)
            )

    val isLatinMatrix: Boolean
        get() = latin > 0 && cyrillic == 0 && other == 0 && (
            han + kana + hangul == 0 ||
                (latinWords >= 3 && latinWords.toDouble() / (latinWords + han + kana + hangul) + 1e-9 >= 0.60)
            )
}

/** Reconciles a settled window or live dual-lane turn for one fixed pair of languages. */
object DialogueTurns {
    const val ALIGNMENT_WINDOW_MS = 250L
    private val LATIN_LANGUAGES = setOf("en", "fr", "de", "es")
    private const val SHORT_UTTERANCE_MAX_CODEPOINTS = 24

    data class LaneInput(
        val source: String,
        val sourceDone: Boolean = true,
        val translation: String = "",
        val translationDone: Boolean = true,
        val hypotheses: Map<String, Double> = emptyMap(),
    )

    data class TurnDecision(
        val speaker: String, // "A", "B", or "unknown"
        val sourceLanguage: String?,
    )

    internal data class ResolvedTurn(
        val speaker: String,
        val source: String,
        val sourceDone: Boolean,
        val sourceLanguage: String?,
        val translation: String,
        val translationDone: Boolean,
        val targetLanguage: String?,
        val translationA: String,
        val translationADone: Boolean,
        val translationB: String,
        val translationBDone: Boolean,
    )

    fun normalizeLanguageCode(code: String?): String? {
        val trimmed = code?.trim()?.lowercase()?.takeIf { it.isNotEmpty() } ?: return null
        val sep = trimmed.indexOfFirst { it == '-' || it == '_' }
        val base = if (sep >= 0) trimmed.substring(0, sep) else trimmed
        return base.takeIf { it.isNotEmpty() && it != "und" }
    }

    fun normalizeHypotheses(raw: Map<String, Double>): Map<String, Double> {
        if (raw.isEmpty()) return emptyMap()
        val merged = LinkedHashMap<String, Double>()
        for ((key, value) in raw) {
            if (!value.isFinite() || value <= 0.0) continue
            val code = normalizeLanguageCode(key) ?: continue
            merged[code] = minOf(1.0, (merged[code] ?: 0.0) + value)
        }
        return merged
    }

    fun scriptProfile(text: String): ScriptProfile {
        var han = 0
        var kana = 0
        var hangul = 0
        var cyrillic = 0
        var latin = 0
        var latinWords = 0
        var other = 0
        var inLatinWord = false
        val iterator = Normalizer.normalize(text, Normalizer.Form.NFC).codePoints().iterator()
        while (iterator.hasNext()) {
            val cp = iterator.nextInt()
            if (!Character.isLetter(cp)) {
                inLatinWord = false
                continue
            }
            val script = Character.UnicodeScript.of(cp)
            if (script == Character.UnicodeScript.LATIN) {
                latin++
                if (!inLatinWord) {
                    latinWords++
                    inLatinWord = true
                }
            } else {
                inLatinWord = false
                when {
                    script == Character.UnicodeScript.HAN -> han++
                    script == Character.UnicodeScript.HIRAGANA ||
                        script == Character.UnicodeScript.KATAKANA ||
                        cp == 0x30FC || cp == 0xFF70 || cp == 0xFF9E || cp == 0xFF9F -> kana++
                    script == Character.UnicodeScript.HANGUL -> hangul++
                    script == Character.UnicodeScript.CYRILLIC -> cyrillic++
                    script == Character.UnicodeScript.COMMON || script == Character.UnicodeScript.INHERITED -> Unit
                    else -> other++
                }
            }
        }
        return ScriptProfile(han, kana, hangul, cyrillic, latin, latinWords, other)
    }

    /** Strips Latin letters from a non-Latin matrix sentence to neutralize classifier character-count bias. */
    fun nonLatinSlice(text: String): String {
        val sb = StringBuilder(text.length)
        var lastSpace = true
        val iterator = Normalizer.normalize(text, Normalizer.Form.NFC).codePoints().iterator()
        while (iterator.hasNext()) {
            val cp = iterator.nextInt()
            if (Character.isLetter(cp) && Character.UnicodeScript.of(cp) == Character.UnicodeScript.LATIN) {
                if (!lastSpace) {
                    sb.append(' ')
                    lastSpace = true
                }
                continue
            }
            if (Character.isWhitespace(cp)) {
                if (!lastSpace) {
                    sb.append(' ')
                    lastSpace = true
                }
            } else {
                sb.appendCodePoint(cp)
                lastSpace = false
            }
        }
        return sb.toString().trim()
    }

    /**
     * Runs a language classifier and supplements it with [nonLatinSlice] when a Han/Kana/Hangul matrix
     * utterance embeds Latin words. English-matrix sentences with occasional CJK words are never sliced.
     */
    fun classifyWithMatrixSlice(text: String, detect: (String) -> Map<String, Double>): Map<String, Double> {
        val profile = scriptProfile(text)
        if (profile.totalLetters == 0) return emptyMap()
        val full = normalizeHypotheses(detect(text))
        if ((profile.isHanMatrix || profile.isKanaMatrix || profile.isHangulMatrix) && profile.latinWords > 0) {
            val slice = nonLatinSlice(text)
            if (slice.isNotEmpty()) {
                val sliceDist = normalizeHypotheses(detect(slice))
                val bestSlice = sliceDist.values.maxOrNull() ?: 0.0
                if (bestSlice + SCORE_EPSILON >= 0.60) return sliceDist
            }
        }
        return full
    }

    /** Script-based matrix language heuristic (used for streaming preview and Android pre-API 29 fallback). */
    fun scriptLanguage(text: String, languageA: String, languageB: String): String? =
        scriptLanguage(scriptProfile(text), languageA, languageB)

    /** True when [scriptLanguage] uniquely matches a non-Latin matrix script (rules 2–5 in docs/DIALOGUE.md). */
    fun isNonLatinMatrixScript(text: String, languageA: String, languageB: String): Boolean =
        nonLatinMatrixScriptLanguage(scriptProfile(text), languageA, languageB) != null

    private fun scriptLanguage(profile: ScriptProfile, languageA: String, languageB: String): String? {
        if (profile.totalLetters == 0) return null
        val langA = normalizeLanguageCode(languageA) ?: languageA.lowercase()
        val langB = normalizeLanguageCode(languageB) ?: languageB.lowercase()
        val pair = listOf(langA, langB)
        if (profile.isKanaMatrix) return if ("ja" in pair) "ja" else null
        if (profile.isHangulMatrix) return if ("ko" in pair) "ko" else null
        if (profile.isCyrillicMatrix) return if ("ru" in pair) "ru" else null
        if (profile.isHanMatrix) return pair.filter { it == "zh" || it == "ja" }.distinct().singleOrNull()
        if (profile.isLatinMatrix) return pair.filter { it in LATIN_LANGUAGES }.distinct().singleOrNull()
        return null
    }

    private fun nonLatinMatrixScriptLanguage(profile: ScriptProfile, languageA: String, languageB: String): String? {
        if (profile.totalLetters == 0) return null
        val langA = normalizeLanguageCode(languageA) ?: languageA.lowercase()
        val langB = normalizeLanguageCode(languageB) ?: languageB.lowercase()
        val pair = listOf(langA, langB)
        if (profile.isKanaMatrix) return if ("ja" in pair) "ja" else null
        if (profile.isHangulMatrix) return if ("ko" in pair) "ko" else null
        if (profile.isCyrillicMatrix) return if ("ru" in pair) "ru" else null
        if (profile.isHanMatrix) return pair.filter { it == "zh" || it == "ja" }.distinct().singleOrNull()
        return null
    }

    private fun hasPairExclusiveMatrix(profile: ScriptProfile?, langA: String, langB: String): Boolean {
        if (profile == null) return false
        val pair = setOf(langA, langB)
        return ("ja" in pair && profile.isKanaMatrix) ||
            ("ko" in pair && profile.isHangulMatrix) ||
            ("ru" in pair && profile.isCyrillicMatrix) ||
            (("zh" in pair || "ja" in pair) && profile.isHanMatrix)
    }

    private data class TurnAnalysis(
        val langA: String,
        val langB: String,
        val src0: String?,
        val src1: String?,
        val primarySource: String?,
        val pureHan: Boolean,
        val pairScript: Boolean,
        val dist0: Map<String, Double>,
        val dist1: Map<String, Double>,
        val fusedDist: Map<String, Double>,
        val scriptVote: String?,
        val nonLatinScriptVote: String?,
        val hasPairExclusiveMatrix: Boolean,
        val scoreA: Double,
        val scoreB: Double,
        val pairSum: Double,
        val topLang: String?,
        val topScore: Double,
        val topOtherLang: String?,
        val topOtherScore: Double,
        val hardConflict: Boolean,
    )

    private fun analyzeTurn(
        lane0: LaneInput?,
        lane1: LaneInput?,
        languageA: String,
        languageB: String,
    ): TurnAnalysis {
        val langA = normalizeLanguageCode(languageA) ?: languageA.lowercase()
        val langB = normalizeLanguageCode(languageB) ?: languageB.lowercase()
        val src0 = lane0?.source?.takeIf { it.isNotBlank() }
        val src1 = lane1?.source?.takeIf { it.isNotBlank() }
        val profile0 = src0?.let(::scriptProfile)
        val profile1 = src1?.let(::scriptProfile)
        val script0 = profile0?.let { scriptLanguage(it, langA, langB) }
        val script1 = profile1?.let { scriptLanguage(it, langA, langB) }
        val scriptConflict = script0 != null && script1 != null && script0 != script1
        val scriptVote = if (scriptConflict) null else (script0 ?: script1)
        val nonLatin0 = profile0?.let { nonLatinMatrixScriptLanguage(it, langA, langB) }
        val nonLatin1 = profile1?.let { nonLatinMatrixScriptLanguage(it, langA, langB) }
        val nonLatinScriptVote = if (scriptConflict) null else (nonLatin0 ?: nonLatin1)

        val combined = if (profile0 != null && profile1 != null) profile0 + profile1 else profile0 ?: profile1
        val exclusiveMatrix = !scriptConflict && hasPairExclusiveMatrix(combined, langA, langB)

        val dist0 = if (src0 != null) normalizeHypotheses(lane0.hypotheses) else emptyMap()
        val dist1 = if (src1 != null) normalizeHypotheses(lane1.hypotheses) else emptyMap()
        val activeDists = listOf(dist0, dist1).filter { it.isNotEmpty() }
        val fusedDist: Map<String, Double> = when (activeDists.size) {
            0 -> emptyMap()
            1 -> activeDists[0]
            else -> {
                val keys = LinkedHashSet<String>(activeDists[0].size + activeDists[1].size)
                keys.addAll(activeDists[0].keys)
                keys.addAll(activeDists[1].keys)
                keys.associateWith { k -> ((activeDists[0][k] ?: 0.0) + (activeDists[1][k] ?: 0.0)) / 2.0 }
            }
        }

        val scoreA = fusedDist[langA] ?: 0.0
        val scoreB = fusedDist[langB] ?: 0.0
        val pairSum = scoreA + scoreB
        val entryOrder = compareBy<Map.Entry<String, Double>> { it.value }.thenByDescending { it.key }
        val topEntry = fusedDist.entries.maxWithOrNull(entryOrder)
        val topOtherEntry = fusedDist.entries
            .filter { it.key != langA && it.key != langB }
            .maxWithOrNull(entryOrder)

        var hardConflict = false
        if (dist0.isNotEmpty() && dist1.isNotEmpty()) {
            val top0 = dist0.entries.maxWithOrNull(entryOrder)
            val top1 = dist1.entries.maxWithOrNull(entryOrder)
            if (top0 != null && top1 != null && top0.value + SCORE_EPSILON >= 0.70 && top1.value + SCORE_EPSILON >= 0.70) {
                hardConflict = (top0.key == langA && top1.key == langB) || (top0.key == langB && top1.key == langA)
            }
        }

        return TurnAnalysis(
            langA = langA,
            langB = langB,
            src0 = src0,
            src1 = src1,
            primarySource = src0 ?: src1,
            pureHan = combined?.isHanMatrix == true && combined.latinWords == 0,
            pairScript = exclusiveMatrix || (!scriptConflict && combined?.isLatinMatrix == true &&
                (langA in LATIN_LANGUAGES || langB in LATIN_LANGUAGES)),
            dist0 = dist0,
            dist1 = dist1,
            fusedDist = fusedDist,
            scriptVote = scriptVote,
            nonLatinScriptVote = nonLatinScriptVote,
            hasPairExclusiveMatrix = exclusiveMatrix,
            scoreA = scoreA,
            scoreB = scoreB,
            pairSum = pairSum,
            topLang = topEntry?.key,
            topScore = topEntry?.value ?: 0.0,
            topOtherLang = topOtherEntry?.key,
            topOtherScore = topOtherEntry?.value ?: 0.0,
            hardConflict = hardConflict,
        )
    }

    /** Joint dual-lane speaker & source-language decision (rules D0–D5 and T1–T2 in docs/DIALOGUE.md). */
    fun resolveTurn(
        lane0: LaneInput?,
        lane1: LaneInput?,
        languageA: String,
        languageB: String,
    ): TurnDecision {
        val a = analyzeTurn(lane0, lane1, languageA, languageB)
        fun speakerFor(code: String) = if (code == a.langA) "A" else "B"

        // D0: High-confidence opposing classification across lanes.
        if (a.hardConflict) return TurnDecision("unknown", null)

        // D1: Clear third-language protection (hand off to #86 dual-sided display, never TTS).
        // Han alone is shared by Chinese and Japanese. Do not reassign a confident
        // out-of-pair Han language to the other one solely because it is in the pair.
        val otherHan = a.pureHan && (a.topOtherLang == "zh" || a.topOtherLang == "ja")
        if (a.topOtherLang != null && (!a.hasPairExclusiveMatrix || otherHan)) {
            val strongThird = a.topOtherScore + SCORE_EPSILON >= 0.75 && a.pairSum + SCORE_EPSILON < 0.25
            val clearThird = a.topOtherScore + SCORE_EPSILON >= 0.60 && a.pairSum + SCORE_EPSILON < 0.15 && a.scriptVote == null
            if (strongThird || clearThird) return TurnDecision("unknown", a.topOtherLang)
        }

        // D2a: Non-Latin exclusive matrix script priority.
        if (a.nonLatinScriptVote != null) {
            return TurnDecision(speakerFor(a.nonLatinScriptVote), a.nonLatinScriptVote)
        }

        // D2b: Strong single-language win.
        if (a.scoreA + SCORE_EPSILON >= 0.60 && a.scoreA - a.scoreB + SCORE_EPSILON >= 0.15 && a.scoreA + SCORE_EPSILON >= a.topOtherScore) {
            return TurnDecision("A", a.langA)
        }
        if (a.scoreB + SCORE_EPSILON >= 0.60 && a.scoreB - a.scoreA + SCORE_EPSILON >= 0.15 && a.scoreB + SCORE_EPSILON >= a.topOtherScore) {
            return TurnDecision("B", a.langB)
        }

        // D3a: Relative advantage within pair & cross-script interference resistance.
        if (a.topOtherScore + SCORE_EPSILON < 0.75) {
            val aLeads = a.scoreA >= a.scoreB
            val hiCode = if (aLeads) a.langA else a.langB
            val hiSpeaker = if (aLeads) "A" else "B"
            val hiScore = if (aLeads) a.scoreA else a.scoreB
            val loScore = if (aLeads) a.scoreB else a.scoreA
            if (hiScore + SCORE_EPSILON >= 0.40 &&
                hiScore - loScore + SCORE_EPSILON >= 0.20 &&
                hiScore + SCORE_EPSILON >= loScore * 2.0 && hiScore + SCORE_EPSILON >= a.topOtherScore) {
                return TurnDecision(hiSpeaker, hiCode)
            }
            if (a.hasPairExclusiveMatrix && hiScore + SCORE_EPSILON >= 0.20 &&
                hiScore - loScore + SCORE_EPSILON >= 0.15 &&
                hiScore + SCORE_EPSILON >= loScore * 2.0) {
                return TurnDecision(hiSpeaker, hiCode)
            }
            if (a.pairSum + SCORE_EPSILON >= 0.65) {
                if (a.scriptVote != null) return TurnDecision(speakerFor(a.scriptVote), a.scriptVote)
                if (hiScore - loScore + SCORE_EPSILON >= 0.08) return TurnDecision(hiSpeaker, hiCode)
            }
        }

        // D3b: Short utterance & pre-API 29 script fallback.
        if (a.scriptVote != null) {
            if (a.fusedDist.isEmpty()) return TurnDecision(speakerFor(a.scriptVote), a.scriptVote)
            val sample = a.primarySource?.trim().orEmpty()
            val short = sample.isNotEmpty() && sample.codePointCount(0, sample.length) <= SHORT_UTTERANCE_MAX_CODEPOINTS
            val voteScore = a.fusedDist[a.scriptVote] ?: 0.0
            if (short && (a.topLang == a.scriptVote || voteScore + SCORE_EPSILON >= a.topOtherScore)) {
                return TurnDecision(speakerFor(a.scriptVote), a.scriptVote)
            }
        }

        // D4: Translation-difference tie-breaker (T1 empty-echo & T2 echo-vs-rewrite).
        if (canBreakTie(a) &&
            lane0 != null && lane1 != null &&
            lane0.sourceDone && lane1.sourceDone &&
            lane0.translationDone && lane1.translationDone
        ) {
            val tieBreak = translationTieBreaker(a, lane0, lane1)
            if (tieBreak != null) return tieBreak
        }

        // D5: Safe fallback.
        val fallbackLang = if (a.topOtherLang != null && a.topOtherScore + SCORE_EPSILON >= 0.60) a.topOtherLang else null
        return TurnDecision("unknown", fallbackLang)
    }

    /** True when speaker is still unknown solely because finalized translations for D4 haven't both arrived yet. */
    internal fun needsTranslationTieBreaker(
        lane0: LaneInput?,
        lane1: LaneInput?,
        languageA: String,
        languageB: String,
    ): Boolean {
        if (lane0 == null || lane1 == null) return false
        if (!lane0.sourceDone || !lane1.sourceDone) return false
        if (lane0.translationDone && lane1.translationDone) return false
        val a = analyzeTurn(lane0, lane1, languageA, languageB)
        return !a.hardConflict && canBreakTie(a)
    }

    // An echo or an empty lane can only break a tie within the pair. A stronger
    // third-language signal or an unrelated script keeps both audio lanes silent.
    private fun canBreakTie(a: TurnAnalysis): Boolean =
        a.pairScript && a.topOtherScore <= maxOf(a.scoreA, a.scoreB) + SCORE_EPSILON &&
            (a.topOtherScore + SCORE_EPSILON < 0.60 || a.hasPairExclusiveMatrix)

    private fun translationTieBreaker(a: TurnAnalysis, lane0: LaneInput, lane1: LaneInput): TurnDecision? {
        val src0 = a.src0 ?: a.src1.orEmpty()
        val src1 = a.src1 ?: a.src0.orEmpty()
        val normSrc0 = normalizeForCompare(src0)
        val normSrc1 = normalizeForCompare(src1)
        val normTrans0 = normalizeForCompare(lane0.translation)
        val normTrans1 = normalizeForCompare(lane1.translation)

        // T1: One side empty (e.g., Gemini echoTargetLanguage: false) and the other side translated.
        if (normTrans0.isEmpty() && normTrans1.isNotEmpty()) {
            val echoed = normTrans1 == normSrc1 || (normSrc0.isNotEmpty() && normTrans1 == normSrc0)
            if (!echoed && isSubstantiallyTranslated(lane1.translation, normTrans1, src1, normSrc1, a.langB) && a.scoreB + SCORE_EPSILON < 0.60) {
                return TurnDecision("A", a.langA)
            }
            return null
        }
        if (normTrans1.isEmpty() && normTrans0.isNotEmpty()) {
            val echoed = normTrans0 == normSrc0 || (normSrc1.isNotEmpty() && normTrans0 == normSrc1)
            if (!echoed && isSubstantiallyTranslated(lane0.translation, normTrans0, src0, normSrc0, a.langA) && a.scoreA + SCORE_EPSILON < 0.60) {
                return TurnDecision("B", a.langB)
            }
            return null
        }

        // T2: Source-side echo vs target-side rewrite.
        if (normTrans0.isNotEmpty() && normTrans1.isNotEmpty()) {
            val lane0Echo = normTrans0 == normSrc0 || (normSrc1.isNotEmpty() && normTrans0 == normSrc1)
            val lane1Echo = normTrans1 == normSrc1 || (normSrc0.isNotEmpty() && normTrans1 == normSrc0)
            val lane0Translated = !lane0Echo && isSubstantiallyTranslated(lane0.translation, normTrans0, src0, normSrc0, a.langA)
            val lane1Translated = !lane1Echo && isSubstantiallyTranslated(lane1.translation, normTrans1, src1, normSrc1, a.langB)
            if (lane0Echo && lane1Translated && !lane1Echo && a.scoreB + SCORE_EPSILON < 0.60) {
                return TurnDecision("A", a.langA)
            }
            if (lane1Echo && lane0Translated && !lane0Echo && a.scoreA + SCORE_EPSILON < 0.60) {
                return TurnDecision("B", a.langB)
            }
        }
        return null
    }

    internal fun normalizeForCompare(text: String): String {
        val sb = StringBuilder(text.length)
        val it = Normalizer.normalize(text.lowercase(), Normalizer.Form.NFC).codePoints().iterator()
        while (it.hasNext()) {
            val cp = it.nextInt()
            if (Character.isWhitespace(cp) || Character.isSpaceChar(cp) || cp == 0x85) continue
            // Match Foundation punctuationCharacters. Operators in names such as C++ are semantic.
            when (Character.getType(cp)) {
                Character.CONNECTOR_PUNCTUATION.toInt(), Character.DASH_PUNCTUATION.toInt(),
                Character.START_PUNCTUATION.toInt(), Character.END_PUNCTUATION.toInt(),
                Character.INITIAL_QUOTE_PUNCTUATION.toInt(), Character.FINAL_QUOTE_PUNCTUATION.toInt(),
                Character.OTHER_PUNCTUATION.toInt() -> continue
            }
            sb.appendCodePoint(cp)
        }
        return sb.toString()
    }

    private fun introducedTargetScript(translation: String, source: String, targetLang: String): Boolean {
        val tp = scriptProfile(translation)
        val sp = scriptProfile(source)
        return when (targetLang) {
            "ja" -> tp.kana > 0 && sp.kana == 0
            "ko" -> tp.hangul > 0 && sp.hangul == 0
            "ru" -> tp.cyrillic > 0 && sp.cyrillic == 0
            "zh" -> tp.han > 0 && sp.han == 0
            "en", "fr", "de", "es" -> tp.latin > 0 && sp.latin == 0
            else -> false
        }
    }

    private fun charJaccard(normA: String, normB: String): Double {
        if (normA.isEmpty() && normB.isEmpty()) return 1.0
        if (normA.isEmpty() || normB.isEmpty()) return 0.0
        val setA = HashSet<Int>()
        normA.codePoints().forEach { setA.add(it) }
        val setB = HashSet<Int>()
        normB.codePoints().forEach { setB.add(it) }
        var inter = 0
        for (cp in setA) if (cp in setB) inter++
        val union = setA.size + setB.size - inter
        return if (union == 0) 1.0 else inter.toDouble() / union.toDouble()
    }

    private fun isSubstantiallyTranslated(
        translation: String,
        normTrans: String,
        source: String,
        normSource: String,
        targetLang: String,
    ): Boolean {
        if (normTrans.isEmpty() || normTrans == normSource) return false
        return introducedTargetScript(translation, source, targetLang) || charJaccard(normSource, normTrans) < 0.5
    }

    internal fun resolveTurnFields(
        lane0: LaneInput?,
        lane1: LaneInput?,
        languageA: String,
        languageB: String,
    ): ResolvedTurn {
        val decision = resolveTurn(lane0, lane1, languageA, languageB)
        val speaker = decision.speaker
        val own = when (speaker) {
            "B" -> lane1?.takeIf { it.source.isNotBlank() } ?: lane0
            else -> lane0?.takeIf { it.source.isNotBlank() } ?: lane1
        }
        val translationA = lane0?.translation.orEmpty()
        val translationADone = lane0?.translationDone == true
        val translationB = lane1?.translation.orEmpty()
        val translationBDone = lane1?.translationDone == true

        val translation: String
        val translationDone: Boolean
        val targetLanguage: String?
        when (speaker) {
            "A" -> {
                translation = translationB
                translationDone = translationBDone
                targetLanguage = languageB
            }
            "B" -> {
                translation = translationA
                translationDone = translationADone
                targetLanguage = languageA
            }
            else -> when {
                translationA.isNotBlank() -> {
                    translation = translationA
                    translationDone = translationADone
                    targetLanguage = languageA
                }
                translationB.isNotBlank() -> {
                    translation = translationB
                    translationDone = translationBDone
                    targetLanguage = languageB
                }
                else -> {
                    translation = ""
                    translationDone = translationADone && translationBDone
                    targetLanguage = null
                }
            }
        }
        return ResolvedTurn(
            speaker = speaker,
            source = own?.source.orEmpty(),
            sourceDone = own?.sourceDone == true,
            sourceLanguage = decision.sourceLanguage,
            translation = translation,
            translationDone = translationDone,
            targetLanguage = targetLanguage,
            translationA = translationA,
            translationADone = translationADone,
            translationB = translationB,
            translationBDone = translationBDone,
        )
    }

    private fun toLaneInput(utterance: DialogueUtterance?): LaneInput? {
        if (utterance == null) return null
        val hypotheses = if (utterance.hypotheses.isNotEmpty()) {
            normalizeHypotheses(utterance.hypotheses)
        } else {
            normalizeLanguageCode(utterance.sourceLanguage)?.let { mapOf(it to 1.0) }.orEmpty()
        }
        return LaneInput(
            source = utterance.source,
            sourceDone = true,
            translation = utterance.translation,
            translationDone = true,
            hypotheses = hypotheses,
        )
    }

    fun align(a: List<DialogueUtterance>, b: List<DialogueUtterance>, languageA: String, languageB: String): List<DialogueTurn> {
        require(languageA != languageB)
        val left = a.sortedBy { it.startMs }
        val right = b.sortedBy { it.startMs }
        var i = 0
        var j = 0
        return buildList {
            while (i < left.size || j < right.size) {
                val x = left.getOrNull(i)
                val y = right.getOrNull(j)
                val takeLeft = y == null || (x != null && x.startMs <= y.startMs)
                val first = if (takeLeft) x!! else y!!
                val other = if (takeLeft) y else x
                val next = if (takeLeft) left.getOrNull(i + 1) else right.getOrNull(j + 1)
                val distance = other?.let { it.startMs - first.startMs }
                val match = distance != null && distance <= ALIGNMENT_WINDOW_MS &&
                    (next == null || abs(next.startMs - other.startMs) >= distance)
                val fromA = if (takeLeft || match) x else null
                val fromB = if (!takeLeft || match) y else null
                val resolved = resolveTurnFields(toLaneInput(fromA), toLaneInput(fromB), languageA, languageB)
                add(
                    DialogueTurn(
                        startMs = first.startMs,
                        speaker = resolved.speaker,
                        source = resolved.source,
                        sourceLanguage = resolved.sourceLanguage,
                        translation = resolved.translation,
                        targetLanguage = resolved.targetLanguage,
                        translationA = resolved.translationA,
                        translationADone = resolved.translationADone,
                        translationB = resolved.translationB,
                        translationBDone = resolved.translationBDone,
                    ),
                )
                if (fromA != null) i++
                if (fromB != null) j++
            }
        }
    }
}
