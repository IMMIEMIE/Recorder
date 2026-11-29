package com.localrecorder.diagnostics

import com.localrecorder.live.GeminiLiveAdapter
import com.localrecorder.live.LiveErrorReport
import com.localrecorder.live.LiveTranslateConfig

/** Maps session failures to error log events; the same labels and parameters as macOS (docs/ERROR-LOG.md). */
object LiveErrorEvents {
    /** Only a label of how the request authenticated; never the credential. */
    fun authMode(config: LiveTranslateConfig, key: String): String {
        val profile = config.profile
        return when {
            profile.isVolcAst -> "x-api-key"
            profile.isGeminiLive -> if (GeminiLiveAdapter.usesBearerAuth(profile.endpoint, key)) "authorization-bearer" else "x-goog-api-key"
            else -> "authorization-bearer"
        }
    }

    /**
     * [userMessage] is the localized text the user saw; [secrets] are the keys in use (never written, only
     * redacted wherever they appear). The cause line goes to `detail` with the raw transport reason.
     */
    fun event(
        report: LiveErrorReport,
        userMessage: String,
        causeText: String,
        secrets: List<String>,
        audioSource: String,
        dialogue: Boolean = false,
    ): ErrorLogEvent {
        val config = report.config
        val profile = config.profile
        val key = secrets.firstOrNull().orEmpty()
        if (report.category == LiveErrorReport.AUDIO_ERROR) {
            // Same shape as macOS: the input is the service; the live protocol in use is kept as `mode`.
            return audio(userMessage, audioSource, causeText).let {
                it.copy(sessionParams = it.sessionParams + ("mode" to profile.protocolID), secrets = secrets)
            }
        }
        val speechOutput = config.speechOutputActive
        val params = buildMap {
            put("targetLanguage", config.language)
            put("audioOutput", speechOutput.toString())
            put("audioSource", audioSource)
            if (speechOutput) put("playbackTiming", config.playbackTiming.id)
            if (profile.isVolcAst) {
                if (profile.sourceLanguage.isNotEmpty()) put("sourceLanguage", profile.sourceLanguage)
                put("mode", if (speechOutput) "s2s" else "s2t")
            }
            report.autoReconnect?.let { put("autoReconnect", it.toString()) }
            report.attempt?.let { put("attempt", it.toString()) }
            if (dialogue) put("dialogue", "true")
        }
        val wire = report.wire
        return ErrorLogEvent(
            category = report.category,
            profileID = profile.id,
            protocolID = profile.protocolID,
            version = profile.version,
            endpoint = profile.endpoint,
            modelID = profile.modelID,
            authMode = authMode(config, key),
            sessionParams = params,
            httpStatus = wire.httpStatus,
            wsCloseCode = wire.closeCode,
            serviceCode = wire.serviceCode,
            traceID = wire.traceId,
            userMessage = userMessage,
            detail = listOf(causeText, wire.reason).filter { it.isNotEmpty() }.distinct().joinToString(" · "),
            secrets = secrets,
        )
    }

    /** Capture, permission and foreground-service failures outside a running session. */
    fun audio(userMessage: String, audioSource: String, detail: String = ""): ErrorLogEvent = ErrorLogEvent(
        category = LiveErrorReport.AUDIO_ERROR,
        protocolID = "audio-input",
        authMode = "none",
        sessionParams = mapOf("audioSource" to audioSource),
        userMessage = userMessage,
        detail = detail,
    )
}
