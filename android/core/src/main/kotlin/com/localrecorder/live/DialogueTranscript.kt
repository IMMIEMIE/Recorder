package com.localrecorder.live

import kotlin.math.abs

/** A pair of lanes can use unrelated IDs for the same microphone samples. Keep the UI/persistence
 * key stable when the other lane, a final translation or a language classification arrives late. */
internal class DialogueTranscript(
    private val languageA: String,
    private val languageB: String,
    private val identify: (String, String, String, (Map<String, Double>) -> Unit) -> Unit,
    private val now: () -> Long,
    private val changed: () -> Unit,
) {
    private class Turn(val number: Int, val at: Long) {
        val key = "turn:$number"
        val speech = DialogueSpeechTurn(at, number)
        var changedAt = 0L
        var settled = false
        val sides = arrayOfNulls<SubtitleRow>(2)
        var display: SubtitleRow? = null
    }
    private data class Detection(var ready: Boolean = false, var hypotheses: Map<String, Double> = emptyMap())
    private val detections = HashMap<String, Detection>()
    private val byId = arrayOf(HashMap<String, Turn>(), HashMap<String, Turn>())
    private val turns = mutableListOf<Turn>()
    private var sequence = 0
    private var closed = false
    var trimmed = false
        private set

    val identifying get() = detections.values.any { !it.ready }

    fun observe(lane: Int, row: SubtitleRow) {
        if (row.marker.isNotEmpty() || (row.source.isBlank() && row.audioStartMs == null)) return
        val start = row.audioStartMs ?: now()
        val turn = byId[lane][row.key] ?: run {
            // Multiple provider turns can share a capture offset. Pair equal distances FIFO.
            val match = turns.asSequence()
                .filter { it.sides[lane] == null && abs(it.at - start) <= DialogueTurns.ALIGNMENT_WINDOW_MS }
                .minByOrNull { abs(it.at - start) }
            (match ?: Turn(sequence++, start).also { fresh ->
                val position = turns.indexOfLast { it.at <= start } + 1
                turns.getOrNull(position - 1)?.speech?.nextStart = start
                fresh.speech.nextStart = turns.getOrNull(position)?.at
                turns.add(position, fresh)
            }).also { byId[lane][row.key] = it }
        }
        val previous = turn.sides[lane]
        if (row == previous) return
        if (row.source != previous?.source || row.translation != previous.translation) turn.changedAt = now()
        if (row.sourceDone && turn.speech.firstFinal == null) turn.speech.firstFinal = now()
        if (row.audioEndMs != null && row.audioEndMs > turn.at) {
            turn.speech.end = minOf(turn.speech.end ?: Long.MAX_VALUE, row.audioEndMs)
        }
        turn.sides[lane] = row
        turn.display = null
        if (row.sourceDone && row.source.isNotBlank() && row.source !in detections) {
            val detection = Detection()
            detections[row.source] = detection
            identify(row.source, languageA, languageB) { result ->
                if (!closed && !detection.ready) {
                    detection.hypotheses = DialogueTurns.normalizeHypotheses(result)
                    detection.ready = true
                    turns.filter { t -> t.sides.any { it?.source == row.source } }.forEach { it.display = null }
                    changed()
                }
            }
        }
        if (turns.size > LiveSession.MAX_ROWS) {
            val oldest = turns.removeAt(0)
            oldest.sides.forEachIndexed { index, old -> if (old != null) byId[index].remove(old.key) }
            val visible = turns.flatMap { t -> t.sides.mapNotNull { it?.source } }.toHashSet()
            detections.keys.retainAll(visible)
            trimmed = true
        }
    }

    fun utterance(lane: Int, key: String): DialogueSpeechTurn? = byId[lane][key]?.speech

    private fun settleDraft(turn: Turn) {
        if (turn.settled) return
        turn.settled = true
        turn.display = null
    }

    fun cancel(lane: Int, key: String) {
        byId[lane][key]?.let {
            it.speech.discarded = true
            settleDraft(it)
        }
    }

    /** A lost connection cannot finish its old drafts. Other lanes may still update their text. */
    fun retireAudioAndDrafts() {
        for (turn in turns) {
            turn.speech.discarded = true
            if (turn.sides.any { it?.translationDone != true }) settleDraft(turn)
        }
    }

    /** One wakeup for all old rows, including when no further server event arrives. */
    fun expireDrafts(): Long? {
        val time = now()
        var next: Long? = null
        for (turn in turns) {
            if (turn === turns.last() || turn.settled || turn.sides.all { it?.translationDone == true }) continue
            val deadline = turn.changedAt + 3_000
            if (deadline <= time) settleDraft(turn)
            else next = minOf(next ?: Long.MAX_VALUE, deadline)
        }
        return next
    }

    private fun laneInput(row: SubtitleRow?): DialogueTurns.LaneInput? {
        if (row == null) return null
        val detection = detections[row.source]
        val hypotheses = if (detection?.ready == true) detection.hypotheses else emptyMap()
        return DialogueTurns.LaneInput(
            source = row.source,
            sourceDone = row.sourceDone,
            translation = row.translation,
            translationDone = row.translationDone,
            hypotheses = hypotheses,
        )
    }

    /** Null defers routing; false discards a self-translation/ambiguous/third-language utterance permanently. */
    fun shouldPlay(lane: Int, key: String, otherHealthy: Boolean): Boolean? {
        // After the classifier deadline, script-only fallback is for captions only.
        if (closed) return false
        val turn = byId[lane][key] ?: return null
        val row = turn.sides[lane] ?: return null
        if (otherHealthy && turn.sides[1 - lane]?.source.isNullOrBlank()) return null
        if (!row.sourceDone || detections[row.source]?.ready != true) return null
        if (turn.sides.filterNotNull().any { it.source.isNotBlank() && (!it.sourceDone || detections[it.source]?.ready != true) }) return null
        val lane0 = laneInput(turn.sides[0])
        val lane1 = laneInput(turn.sides[1])
        val decision = DialogueTurns.resolveTurn(lane0, lane1, languageA, languageB)
        return when (decision.speaker) {
            "A" -> lane == 1
            "B" -> lane == 0
            else -> if (otherHealthy && DialogueTurns.needsTranslationTieBreaker(lane0, lane1, languageA, languageB)) {
                null
            } else {
                false
            }
        }
    }

    fun rows(): List<SubtitleRow> = turns.map { turn -> turn.display ?: display(turn).also { turn.display = it } }

    private fun display(turn: Turn): SubtitleRow {
        val resolved = DialogueTurns.resolveTurnFields(
            lane0 = laneInput(turn.sides[0]),
            lane1 = laneInput(turn.sides[1]),
            languageA = languageA,
            languageB = languageB,
        )
        return SubtitleRow(
            key = turn.key,
            source = resolved.source,
            sourceDone = resolved.sourceDone,
            translation = resolved.translation,
            translationDone = resolved.translationDone,
            targetLanguage = resolved.targetLanguage,
            sourceLanguage = resolved.sourceLanguage,
            speaker = resolved.speaker,
            audioStartMs = turn.at,
            translationA = resolved.translationA,
            translationADone = resolved.translationADone,
            translationB = resolved.translationB,
            translationBDone = resolved.translationBDone,
            dialogueSettled = turn.settled && (!resolved.translationDone ||
                (resolved.speaker == "unknown" && (!resolved.translationADone || !resolved.translationBDone))),
        )
    }

    /** The network can finish before a slow device classifier. Settle based on upgraded script/tie-breaker rules on teardown. */
    fun settle() {
        closed = true
        turns.forEach { it.display = null }
        detections.values.forEach { value ->
            if (!value.ready) {
                value.hypotheses = emptyMap()
                value.ready = true
            }
        }
    }
}
