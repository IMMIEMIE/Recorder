package com.localrecorder.live

import org.json.JSONObject

/**
 * Wire helpers for Soniox real-time speech-to-text translation (`stt-rt`), the text-only low-latency service.
 * Mirrors macOS `SonioxProtocol`. See https://docs.soniox.com/stt/api-reference/websocket-api
 */
internal object SonioxAdapter {
    const val PROTOCOL_ID = "soniox-rt"
    const val VERSION = "1.0"
    const val DEFAULT_ENDPOINT = "wss://stt-rt.soniox.com/transcribe-websocket"
    const val DEFAULT_MODEL = "stt-rt-v6"

    /** The pong to this ping arrives once the stream has started: the key, model and target were accepted. */
    const val READY_PING_ID = 1
    const val END_TOKEN = "<end>"
    const val FINALIZE_TOKEN = "<fin>"

    /** App target codes are ISO 639-1 and match Soniox's language codes directly. */
    fun targetLanguageCode(code: String): String {
        val trimmed = code.trim().lowercase()
        if (trimmed.startsWith("zh")) return "zh"
        return trimmed.ifEmpty { "en" }
    }

    /** The key travels in the `Authorization` header, never in the start request. */
    fun startRequest(config: LiveTranslateConfig): JSONObject = JSONObject()
        .put("model", config.profile.modelID.trim())
        .put("audio_format", "pcm_s16le")
        .put("sample_rate", LiveTranslateConfig.INPUT_SAMPLE_RATE)
        .put("num_channels", 1)
        .put("enable_endpoint_detection", true)
        .put("enable_language_identification", true)
        .put(
            "translation",
            JSONObject().put("type", "one_way").put("target_language", targetLanguageCode(config.language)),
        )

    fun pingRequest(): JSONObject = JSONObject().put("type", "ping").put("id", READY_PING_ID)

    data class ClassifiedError(
        val error: LiveMessage,
        val recoverable: Boolean,
        val kind: EndCause.Kind = EndCause.Kind.OTHER,
        val cause: LiveMessage? = null,
    )

    /** Branches on the stable `error_type`; `error_code` is its HTTP status. The server message is never shown. */
    fun classifyError(code: Int?, type: String, message: String = ""): ClassifiedError {
        val lowerType = type.lowercase()
        val lower = "$type $message".lowercase()
        if (code == 429 || lowerType == "limit_exceeded" || lowerType.startsWith("max_concurrent") || "rate limit" in lower) {
            return ClassifiedError(LiveMessage.RateLimited, recoverable = true, kind = EndCause.Kind.RATE_LIMITED, cause = LiveMessage.CauseRateLimited)
        }
        if (code == 401 || code == 403 || lowerType in setOf("unauthenticated", "permission_denied", "temp_api_key_session_expired") ||
            "api key" in lower
        ) {
            return ClassifiedError(LiveMessage.AuthError, recoverable = false, cause = code?.let(LiveMessage::CauseHandshakeFailed))
        }
        if (code == 402 || "balance" in lowerType || "budget" in lowerType) {
            return ClassifiedError(LiveMessage.QuotaOrLimitError, recoverable = false)
        }
        if (code == 400 || lowerType in setOf("invalid_request", "model_not_available")) {
            return ClassifiedError(LiveMessage.ServiceFailed, recoverable = false)
        }
        // 408 idle/request timeout, 413 maximum stream duration, 5xx and transport failures: a new connection may work.
        val recoverable = code == null || code == 408 || code == 413 || code >= 500
        return ClassifiedError(LiveMessage.ConnectionLost, recoverable = recoverable, cause = code?.let(LiveMessage::CauseHandshakeFailed))
    }
}

/**
 * Folds Soniox token responses into provider-neutral [LiveSessionEvent]s; mirrors macOS `SonioxTokenReducer`.
 * Final tokens arrive once and accumulate; non-final tokens are rewritten by every response, so text events
 * carry the whole current text with `replace = true`. `<end>` closes a row. A final translation token that
 * arrives after `<end>` and before any new speech still belongs to the row that just closed.
 */
internal class SonioxTokenDecoder {
    private class Row(val index: Int) {
        val source = StringBuilder()
        val translation = StringBuilder()
        var startMs: Int? = null
        var endMs: Int? = null
        var opened = false
        val isEmpty get() = source.isEmpty() && translation.isEmpty()
        val sourceID get() = "soniox-$index"
        val outputID get() = "soniox-$index-out"
    }

    private var current = Row(1)
    private var closed: Row? = null
    private var publishedSource: String? = null
    private var publishedTranslation: String? = null
    private var eventCounter = 0L

    var completedRows = 0
        private set
    val hasOpenRow: Boolean get() = !current.isEmpty || publishedSource != null || publishedTranslation != null

    private fun nextEventId(): String = "s-${++eventCounter}"

    fun decode(tokens: List<JSONObject>, currentAudioMs: Int): List<LiveSessionEvent> {
        val out = mutableListOf<LiveSessionEvent>()
        val pendingSource = StringBuilder()
        val pendingTranslation = StringBuilder()
        var pendingStart: Int? = null
        var closedChanged = false
        for (token in tokens) {
            val text = token.optStringOrNull("text") ?: continue
            val final = token.optBoolean("is_final", false)
            if (final && (text == SonioxAdapter.END_TOKEN || text == SonioxAdapter.FINALIZE_TOKEN)) {
                close(out, currentAudioMs)
                continue
            }
            if (text.isEmpty()) continue
            if (token.optStringOrNull("translation_status") == "translation") {
                if (!final) { pendingTranslation.append(text); continue }
                val previous = closed
                if (current.isEmpty && previous != null) {
                    previous.translation.append(text)
                    closedChanged = true
                } else {
                    current.translation.append(text)
                }
                continue
            }
            val start = if (token.has("start_ms")) token.optInt("start_ms") else null
            if (final) {
                current.source.append(text)
                if (current.startMs == null) current.startMs = start
                if (token.has("end_ms")) current.endMs = token.optInt("end_ms")
            } else {
                pendingSource.append(text)
                if (pendingStart == null) pendingStart = start
            }
        }
        closed?.takeIf { closedChanged }?.let { row ->
            out += LiveSessionEvent.Text(row.outputID, row.translation.toString(), source = false, final = true, eventID = nextEventId())
        }
        val source = current.source.toString() + pendingSource
        val translation = current.translation.toString() + pendingTranslation
        if (source.isNotEmpty() || translation.isNotEmpty()) {
            open(out, current.startMs ?: pendingStart ?: currentAudioMs)
            if (source != (publishedSource ?: "")) {
                out += LiveSessionEvent.Text(current.sourceID, source, source = true, final = false, eventID = nextEventId(), replace = true)
                publishedSource = source
            }
            if (translation != (publishedTranslation ?: "")) {
                out += LiveSessionEvent.Text(current.outputID, translation, source = false, final = false, eventID = nextEventId(), replace = true)
                publishedTranslation = translation
            }
        }
        return out
    }

    /** The stream finished or closed cleanly: whatever is open becomes final, with the last text shown. */
    fun finishAll(currentAudioMs: Int): List<LiveSessionEvent> {
        val out = mutableListOf<LiveSessionEvent>()
        if (current.isEmpty) {
            publishedSource?.let { current.source.append(it) }
            publishedTranslation?.let { current.translation.append(it) }
        } else {
            // Non-final text that was on screen past the last final token is kept, as on macOS.
            publishedSource?.takeIf { it.length > current.source.length && it.startsWith(current.source) }
                ?.let { current.source.setLength(0); current.source.append(it) }
            publishedTranslation?.takeIf { it.length > current.translation.length && it.startsWith(current.translation) }
                ?.let { current.translation.setLength(0); current.translation.append(it) }
        }
        close(out, currentAudioMs)
        return out
    }

    private fun open(out: MutableList<LiveSessionEvent>, startMs: Int) {
        if (current.opened) return
        current.opened = true
        out += LiveSessionEvent.SpeechStart(current.sourceID, startMs, nextEventId())
        out += LiveSessionEvent.Link(current.sourceID, current.outputID, nextEventId())
    }

    private fun close(out: MutableList<LiveSessionEvent>, currentAudioMs: Int) {
        val row = current
        publishedSource = null
        publishedTranslation = null
        if (row.isEmpty) {
            // Only non-final text was shown and the service dropped it: settle the row as empty.
            if (row.opened) {
                out += LiveSessionEvent.Text(row.sourceID, "", source = true, final = true, eventID = nextEventId())
                out += LiveSessionEvent.Text(row.outputID, "", source = false, final = true, eventID = nextEventId())
                out += LiveSessionEvent.SpeechEnd(currentAudioMs, nextEventId(), row.sourceID)
            }
            current = Row(row.index + if (row.opened) 1 else 0)
            return
        }
        open(out, row.startMs ?: currentAudioMs)
        out += LiveSessionEvent.Text(row.sourceID, row.source.toString(), source = true, final = true, eventID = nextEventId())
        out += LiveSessionEvent.Text(row.outputID, row.translation.toString(), source = false, final = true, eventID = nextEventId())
        out += LiveSessionEvent.SpeechEnd(row.endMs ?: currentAudioMs, nextEventId(), row.sourceID)
        closed = row
        completedRows++
        current = Row(row.index + 1)
    }
}
