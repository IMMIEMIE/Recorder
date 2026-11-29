package com.localrecorder.live

/**
 * Static facts behind each built-in service card: the official guide link and the protocol line that goes
 * into the "copy prompt for AI" text. Mirrors macOS `LiveServiceGuide`; the localized tags, summary, field
 * list and prompt template live in the app's string resources. Nothing from the saved settings or keys is
 * ever put into the prompt.
 */
object LiveServiceGuide {
    fun guideUrl(profile: LiveServiceProfile): String = when {
        profile.isSoniox -> "https://docs.soniox.com/translation/stt-translation/rt-translation"
        profile.isVolcAst -> "https://www.volcengine.com/docs/6561/1756902"
        profile.isGeminiLive -> "https://ai.google.dev/gemini-api/docs/live-api/live-translate"
        else -> "https://platform.qianwenai.com/docs/developer-guides/speech/realtime-translation"
    }

    /** The protocol, default address and model as shipped; technical identifiers, not localized. */
    fun protocolLine(profile: LiveServiceProfile): String = when {
        profile.isSoniox -> "Soniox Real-time API (${SonioxAdapter.PROTOCOL_ID} ${SonioxAdapter.VERSION}) · WebSocket " +
            "${SonioxAdapter.DEFAULT_ENDPOINT} · model ${SonioxAdapter.DEFAULT_MODEL} · one-way translation"
        profile.isVolcAst -> "Seed-LiveInterpret 2.0 (${LiveServiceProfile.VOLC_AST_PROTOCOL_ID} ${LiveServiceProfile.VOLC_AST_VERSION}) · " +
            "WebSocket ${LiveServiceProfile.VOLC_AST_DEFAULT_ENDPOINT} · X-Api-Resource-Id ${LiveServiceProfile.VOLC_AST_DEFAULT_RESOURCE_ID}"
        profile.isGeminiLive -> "Gemini Live API (${GeminiLiveAdapter.PROTOCOL_ID} ${GeminiLiveAdapter.VERSION}, BidiGenerateContent) · " +
            "WebSocket ${GeminiLiveAdapter.DEFAULT_ENDPOINT} · model ${GeminiLiveAdapter.DEFAULT_MODEL}"
        else -> "Qwen LiveTranslate (${LiveServiceProfile.QWEN_PROTOCOL_ID} ${LiveServiceProfile.QWEN_VERSION}, Realtime session.update) · " +
            "WebSocket ${LiveTranslateConfig.DEFAULT_ENDPOINT} · model ${LiveTranslateConfig.MODEL}"
    }

    /** [template] takes the service name, the protocol line, the guide URL and the localized field list, in that order. */
    fun prompt(profile: LiveServiceProfile, template: String, fields: String): String =
        String.format(template, profile.name, protocolLine(profile), guideUrl(profile), fields)
}
