package com.localrecorder.shengjian

import android.content.Context
import android.os.Build
import android.view.textclassifier.TextClassificationManager
import android.view.textclassifier.TextClassifier
import android.view.textclassifier.TextLanguage
import androidx.annotation.RequiresApi
import com.localrecorder.live.DialogueTurns
import kotlin.math.min

/**
 * Call on a worker thread when the source text is final. Returns normalized top-5 language
 * hypotheses (with a non-Latin matrix slice supplement for mixed-script utterances), or an empty
 * map pre-API 29 so [DialogueTurns] falls back to upgraded script rules.
 */
@Suppress("UNUSED_PARAMETER")
internal fun dialogueLanguage(
    context: Context,
    text: String,
    languageA: String = "",
    languageB: String = "",
): Map<String, Double> {
    if (DialogueTurns.scriptProfile(text).totalLetters == 0) return emptyMap()
    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return emptyMap()
    val classifier = context.getSystemService(TextClassificationManager::class.java)?.textClassifier
        ?: return emptyMap()
    return DialogueTurns.classifyWithMatrixSlice(text) { sample ->
        detectHypotheses(classifier, sample)
    }
}

@RequiresApi(Build.VERSION_CODES.Q)
private fun detectHypotheses(classifier: TextClassifier, text: String): Map<String, Double> {
    val result = classifier.detectLanguage(TextLanguage.Request.Builder(text).build())
    val count = min(result.localeHypothesisCount, 5)
    if (count <= 0) return emptyMap()
    val merged = LinkedHashMap<String, Double>(count)
    for (i in 0 until count) {
        val locale = result.getLocale(i)
        val rawTag = locale.toLanguageTag().orEmpty().ifBlank { locale.language.orEmpty() }
        val code = DialogueTurns.normalizeLanguageCode(rawTag) ?: continue
        val score = result.getConfidenceScore(locale).toDouble()
        if (!score.isFinite() || score <= 0.0) continue
        merged[code] = minOf(1.0, (merged[code] ?: 0.0) + score)
    }
    return merged
}
