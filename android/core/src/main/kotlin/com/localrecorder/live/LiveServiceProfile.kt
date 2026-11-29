package com.localrecorder.live

import org.json.JSONArray
import org.json.JSONObject

data class LiveServiceProfile(
    val id: String = QWEN_DEFAULT_ID,
    val name: String = QWEN_DISPLAY_NAME,
    val endpoint: String = LiveTranslateConfig.DEFAULT_ENDPOINT,
    val modelID: String = LiveTranslateConfig.MODEL,
    val protocolID: String = QWEN_PROTOCOL_ID,
    val version: String = QWEN_VERSION,
    val inputFormat: String = "pcm",
    val turnDetection: String = "server_vad",
    val threshold: Double = 0.5,
    val silenceMS: Int = 1000,
    /** Optional source language for protocols that support/require it (e.g. volc-ast). Empty means automatic. */
    val sourceLanguage: String = "",
    /**
     * Optional legacy App Key (App ID) for volc-ast dual-credential auth (`X-Api-App-Key` + `X-Api-Access-Key`).
     * Leave blank to authenticate with the single `X-Api-Key` header. Never stores the secret API/Access Key.
     */
    val appKey: String = "",
) {
    val isGeminiLive: Boolean get() = protocolID == GEMINI_PROTOCOL_ID
    val isVolcAst: Boolean get() = protocolID == VOLC_AST_PROTOCOL_ID
    val isSoniox: Boolean get() = protocolID == SONIOX_PROTOCOL_ID

    /** Soniox returns text only (speech-to-text translation); the other services can stream translated speech. */
    val supportsSpeechOutput: Boolean get() = !isSoniox

    fun resolvedSourceLanguage(targetLanguage: String): String {
        val trimmed = sourceLanguage.trim()
        if (trimmed.isNotEmpty()) return trimmed
        return if (targetLanguage == "zh") "en" else "zh"
    }

    /**
     * Restores this built-in service's endpoint, model/resource ID, and protocol-specific
     * advanced parameters back to official defaults without affecting API keys or other slots.
     */
    fun resetToDefault(geminiDefaultModel: String = GEMINI_DEFAULT_MODEL): LiveServiceProfile =
        builtInDefaultForProtocol(protocolID, geminiDefaultModel)
            ?: builtInDefaultForSlot(id, geminiDefaultModel)
            ?: qwenDefault()

    fun isCustomizedFromDefault(geminiDefaultModel: String = GEMINI_DEFAULT_MODEL): Boolean {
        val base = builtInDefaultForProtocol(protocolID, geminiDefaultModel) ?: return true
        val endpointCustomized = endpoint.trim() != base.endpoint
        val trimmedModel = modelID.trim()
        val modelMatchesDefault = trimmedModel == base.modelID ||
            (isGeminiLive && trimmedModel == LEGACY_GEMINI_DEFAULT_MODEL)
        val modelCustomized = !modelMatchesDefault
        if (isVolcAst) {
            return endpointCustomized || modelCustomized || sourceLanguage.isNotBlank() || appKey.isNotBlank()
        }
        if (isGeminiLive || isSoniox) {
            return endpointCustomized || modelCustomized
        }
        return endpointCustomized || modelCustomized ||
            turnDetection != base.turnDetection ||
            threshold != base.threshold ||
            silenceMS != base.silenceMS
    }

    fun switchingProtocol(targetProtocolID: String): LiveServiceProfile {
        if (targetProtocolID == protocolID) return this
        val targetProtocol: String
        val targetVersion: String
        val targetEndpoint: String
        val targetModel: String
        val targetName: String
        when (targetProtocolID) {
            GEMINI_PROTOCOL_ID -> {
                targetProtocol = GEMINI_PROTOCOL_ID
                targetVersion = GEMINI_VERSION
                targetEndpoint = GEMINI_DEFAULT_ENDPOINT
                targetModel = GEMINI_DEFAULT_MODEL
                targetName = GEMINI_DISPLAY_NAME
            }
            VOLC_AST_PROTOCOL_ID -> {
                targetProtocol = VOLC_AST_PROTOCOL_ID
                targetVersion = VOLC_AST_VERSION
                targetEndpoint = VOLC_AST_DEFAULT_ENDPOINT
                targetModel = VOLC_AST_DEFAULT_RESOURCE_ID
                targetName = VOLC_AST_DISPLAY_NAME
            }
            SONIOX_PROTOCOL_ID -> {
                targetProtocol = SONIOX_PROTOCOL_ID
                targetVersion = SONIOX_VERSION
                targetEndpoint = SONIOX_DEFAULT_ENDPOINT
                targetModel = SONIOX_DEFAULT_MODEL
                targetName = SONIOX_DISPLAY_NAME
            }
            else -> {
                targetProtocol = QWEN_PROTOCOL_ID
                targetVersion = QWEN_VERSION
                targetEndpoint = LiveTranslateConfig.DEFAULT_ENDPOINT
                targetModel = LiveTranslateConfig.MODEL
                targetName = QWEN_DISPLAY_NAME
            }
        }

        val knownEndpoints = setOf(LiveTranslateConfig.DEFAULT_ENDPOINT, GEMINI_DEFAULT_ENDPOINT, VOLC_AST_DEFAULT_ENDPOINT, SONIOX_DEFAULT_ENDPOINT)
        val knownModels = setOf(
            LiveTranslateConfig.MODEL,
            GEMINI_DEFAULT_MODEL,
            LEGACY_GEMINI_DEFAULT_MODEL,
            VOLC_AST_DEFAULT_RESOURCE_ID,
            SONIOX_DEFAULT_MODEL,
        )
        val knownNames = setOf(QWEN_DISPLAY_NAME, GEMINI_DISPLAY_NAME, VOLC_AST_DISPLAY_NAME, SONIOX_DISPLAY_NAME)

        val trimmedEndpoint = endpoint.trim()
        val trimmedModel = modelID.trim()
        return copy(
            protocolID = targetProtocol,
            version = targetVersion,
            endpoint = if (trimmedEndpoint.isEmpty() || trimmedEndpoint in knownEndpoints) targetEndpoint else endpoint,
            modelID = if (trimmedModel.isEmpty() || trimmedModel in knownModels) targetModel else modelID,
            name = if (name in knownNames) targetName else name,
        )
    }

    fun transport(listener: LiveTransport.Listener, executor: java.util.concurrent.Executor, allowLocalhost: Boolean): LiveTransport {
        validate()
        return when {
            isGeminiLive -> GeminiLiveClient(listener, executor, allowLocalhost = allowLocalhost)
            isVolcAst -> SeedLiveInterpretClient(listener, executor, allowLocalhost = allowLocalhost)
            isSoniox -> SonioxLiveClient(listener, executor, allowLocalhost = allowLocalhost)
            else -> LiveTranslateClient(listener, executor, allowLocalhost = allowLocalhost)
        }
    }

    fun validate() {
        val supportedProtocol = (protocolID == QWEN_PROTOCOL_ID && version == QWEN_VERSION) ||
            (protocolID == GEMINI_PROTOCOL_ID && version == GEMINI_VERSION) ||
            (protocolID == VOLC_AST_PROTOCOL_ID && version == VOLC_AST_VERSION) ||
            (protocolID == SONIOX_PROTOCOL_ID && version == SONIOX_VERSION)
        if (!supportedProtocol || inputFormat != "pcm")
            throw LiveTranslateException(LiveMessage.UnsupportedProtocol)
        if (name.isBlank() || modelID.isBlank() || modelID.any { it.isWhitespace() || it.isISOControl() })
            throw LiveTranslateException(LiveMessage.InvalidProfileNameOrModel)
        if (isVolcAst) {
            if (LiveTranslateConfig.SOURCE_LANGUAGES.none { it.first == sourceLanguage })
                throw LiveTranslateException(LiveMessage.InvalidSourceLanguage)
            val trimmedAppKey = appKey.trim()
            if (trimmedAppKey.isNotEmpty() && trimmedAppKey.any { it.code !in 33..126 })
                throw LiveTranslateException(LiveMessage.InvalidAppKeyFormat)
        } else if (!isGeminiLive && !isSoniox) {
            if (turnDetection !in setOf("server_vad", "speaker_detection") || threshold !in 0.0..1.0 || silenceMS !in 1..60000)
                throw LiveTranslateException(LiveMessage.InvalidTurnDetection)
        }
    }

    fun detectionParameters(): JSONObject = JSONObject().put("type", turnDetection).apply {
        if (turnDetection == "server_vad") put("threshold", threshold).put("silence_duration_ms", silenceMS)
    }

    fun json(): JSONObject = JSONObject()
        .put("id", id).put("name", name).put("endpoint", endpoint).put("modelID", modelID)
        .put("protocolID", protocolID).put("version", version).put("turnDetection", turnDetection)
        .put("threshold", threshold).put("silenceMS", silenceMS).put("inputFormat", inputFormat)
        .apply {
            if (sourceLanguage.isNotEmpty()) put("sourceLanguage", sourceLanguage)
            if (appKey.isNotEmpty()) put("appKey", appKey)
        }

    companion object {
        const val QWEN_DEFAULT_ID = "qwen-default"
        const val QWEN_DISPLAY_NAME = "Qwen LiveTranslate"
        const val QWEN_PROTOCOL_ID = "qwen-livetranslate"
        const val QWEN_VERSION = "3.8"

        const val GEMINI_DEFAULT_ID = "gemini-default"
        const val GEMINI_DISPLAY_NAME = "Gemini Live"
        const val GEMINI_PROTOCOL_ID = GeminiLiveAdapter.PROTOCOL_ID
        const val GEMINI_VERSION = GeminiLiveAdapter.VERSION
        const val GEMINI_DEFAULT_ENDPOINT = GeminiLiveAdapter.DEFAULT_ENDPOINT
        const val GEMINI_DEFAULT_MODEL = GeminiLiveAdapter.DEFAULT_MODEL
        const val LEGACY_GEMINI_DEFAULT_MODEL = "models/gemini-2.5-flash-native-audio-preview-12-2025"

        const val VOLC_AST_DEFAULT_ID = "volc-ast-default"
        const val VOLC_AST_DISPLAY_NAME = "Seed-LiveInterpret 2.0"
        const val VOLC_AST_PROTOCOL_ID = "volc-ast"
        const val VOLC_AST_VERSION = "2.0"
        const val VOLC_AST_DEFAULT_ENDPOINT = "wss://openspeech.bytedance.com/api/v4/ast/v2/translate"
        const val VOLC_AST_DEFAULT_RESOURCE_ID = "volc.service_type.10053"

        const val SONIOX_DEFAULT_ID = "soniox-default"
        const val SONIOX_DISPLAY_NAME = "Soniox"
        const val SONIOX_PROTOCOL_ID = SonioxAdapter.PROTOCOL_ID
        const val SONIOX_VERSION = SonioxAdapter.VERSION
        const val SONIOX_DEFAULT_ENDPOINT = SonioxAdapter.DEFAULT_ENDPOINT
        const val SONIOX_DEFAULT_MODEL = SonioxAdapter.DEFAULT_MODEL

        fun qwenDefault() = LiveServiceProfile(
            id = QWEN_DEFAULT_ID,
            name = QWEN_DISPLAY_NAME,
            endpoint = LiveTranslateConfig.DEFAULT_ENDPOINT,
            modelID = LiveTranslateConfig.MODEL,
            protocolID = QWEN_PROTOCOL_ID,
            version = QWEN_VERSION,
        )

        fun geminiDefault(modelID: String = GEMINI_DEFAULT_MODEL) = LiveServiceProfile(
            id = GEMINI_DEFAULT_ID,
            name = GEMINI_DISPLAY_NAME,
            endpoint = GEMINI_DEFAULT_ENDPOINT,
            modelID = modelID,
            protocolID = GEMINI_PROTOCOL_ID,
            version = GEMINI_VERSION,
        )

        fun seedLiveInterpret(
            id: String = VOLC_AST_DEFAULT_ID,
            name: String = VOLC_AST_DISPLAY_NAME,
            endpoint: String = VOLC_AST_DEFAULT_ENDPOINT,
            resourceID: String = VOLC_AST_DEFAULT_RESOURCE_ID,
            sourceLanguage: String = "",
            appKey: String = "",
        ) = LiveServiceProfile(
            id = id,
            name = name,
            endpoint = endpoint,
            modelID = resourceID,
            protocolID = VOLC_AST_PROTOCOL_ID,
            version = VOLC_AST_VERSION,
            sourceLanguage = sourceLanguage,
            appKey = appKey,
        )

        fun sonioxDefault() = LiveServiceProfile(
            id = SONIOX_DEFAULT_ID,
            name = SONIOX_DISPLAY_NAME,
            endpoint = SONIOX_DEFAULT_ENDPOINT,
            modelID = SONIOX_DEFAULT_MODEL,
            protocolID = SONIOX_PROTOCOL_ID,
            version = SONIOX_VERSION,
        )

        fun builtInDefaults(geminiDefaultModel: String = GEMINI_DEFAULT_MODEL): List<LiveServiceProfile> = listOf(
            qwenDefault(),
            geminiDefault(modelID = geminiDefaultModel),
            seedLiveInterpret(),
            sonioxDefault(),
        )

        fun builtInSlotID(protocolID: String): String? = when (protocolID) {
            QWEN_PROTOCOL_ID -> QWEN_DEFAULT_ID
            GEMINI_PROTOCOL_ID -> GEMINI_DEFAULT_ID
            VOLC_AST_PROTOCOL_ID -> VOLC_AST_DEFAULT_ID
            SONIOX_PROTOCOL_ID -> SONIOX_DEFAULT_ID
            else -> null
        }

        fun builtInDisplayName(protocolID: String): String? = when (protocolID) {
            QWEN_PROTOCOL_ID -> QWEN_DISPLAY_NAME
            GEMINI_PROTOCOL_ID -> GEMINI_DISPLAY_NAME
            VOLC_AST_PROTOCOL_ID -> VOLC_AST_DISPLAY_NAME
            SONIOX_PROTOCOL_ID -> SONIOX_DISPLAY_NAME
            else -> null
        }

        fun builtInDefaultForProtocol(
            protocolID: String,
            geminiDefaultModel: String = GEMINI_DEFAULT_MODEL,
        ): LiveServiceProfile? = when (protocolID) {
            QWEN_PROTOCOL_ID -> qwenDefault()
            GEMINI_PROTOCOL_ID -> geminiDefault(modelID = geminiDefaultModel)
            VOLC_AST_PROTOCOL_ID -> seedLiveInterpret()
            SONIOX_PROTOCOL_ID -> sonioxDefault()
            else -> null
        }

        fun builtInDefaultForSlot(
            slotID: String,
            geminiDefaultModel: String = GEMINI_DEFAULT_MODEL,
        ): LiveServiceProfile? = when (slotID) {
            QWEN_DEFAULT_ID -> qwenDefault()
            GEMINI_DEFAULT_ID -> geminiDefault(modelID = geminiDefaultModel)
            VOLC_AST_DEFAULT_ID -> seedLiveInterpret()
            SONIOX_DEFAULT_ID -> sonioxDefault()
            else -> null
        }

        fun parse(json: JSONObject) = LiveServiceProfile(
            id = json.getString("id"), name = json.getString("name"), endpoint = json.getString("endpoint"),
            modelID = json.getString("modelID"), protocolID = json.getString("protocolID"), version = json.getString("version"),
            inputFormat = json.optString("inputFormat", "pcm"), turnDetection = json.optString("turnDetection", "server_vad"),
            threshold = json.optDouble("threshold", 0.5), silenceMS = json.optInt("silenceMS", 1000),
            sourceLanguage = json.optString("sourceLanguage", ""),
            appKey = json.optString("appKey", ""),
        )
    }
}

/** Fixed built-in LiveTranslate service catalog: Qwen LiveTranslate, Gemini Live, Seed-LiveInterpret 2.0, Soniox. */
data class LiveServiceCatalog(val profiles: List<LiveServiceProfile>, val selectedID: String) {
    constructor(profile: LiveServiceProfile) : this(
        profiles = normalizeSingle(profile).first,
        selectedID = normalizeSingle(profile).second,
    )

    val selected: LiveServiceProfile get() = profiles.firstOrNull { it.id == selectedID } ?: profiles.first()

    fun profile(id: String): LiveServiceProfile? = profiles.firstOrNull { it.id == id }

    fun select(id: String): LiveServiceCatalog =
        if (profiles.any { it.id == id }) copy(selectedID = id) else this

    fun using(profile: LiveServiceProfile): LiveServiceCatalog {
        val base = ensureSlots(profiles)
        val slotID = LiveServiceProfile.builtInSlotID(profile.protocolID)
        if (slotID != null) {
            val normalized = profile.copy(
                id = slotID,
                name = LiveServiceProfile.builtInDisplayName(profile.protocolID) ?: profile.name,
            )
            val updated = base.map { if (it.id == slotID) normalized else it }
            return LiveServiceCatalog(updated, slotID)
        }
        // Preserve unsupported protocol values inside a fixed slot so validation rejects them.
        val fallbackIndex = base.indexOfFirst { it.id == profile.id }.let { if (it >= 0) it else 0 }
        val updated = base.mapIndexed { index, existing -> if (index == fallbackIndex) profile else existing }
        return LiveServiceCatalog(updated, profile.id)
    }

    /**
     * Resets a single built-in service slot (defaults to the active slot) back to official defaults
     * without altering the other slots or deleting API keys.
     */
    fun resetToDefault(
        slotID: String = selectedID,
        geminiDefaultModel: String = LiveServiceProfile.GEMINI_DEFAULT_MODEL,
    ): LiveServiceCatalog {
        val base = ensureSlots(profiles)
        val updated = base.map { item ->
            if (item.id == slotID) item.resetToDefault(geminiDefaultModel) else item
        }
        return LiveServiceCatalog(updated, selectedID)
    }

    /** Returns the other built-in services that already have a saved API key (for slow-service quick switching). */
    fun configuredAlternatives(hasKey: (LiveServiceProfile) -> Boolean): List<LiveServiceProfile> =
        profiles.filter { it.id != selectedID && hasKey(it) }

    fun json(): JSONObject = JSONObject()
        .put("selectedID", selectedID)
        .put("profiles", JSONArray(profiles.map { it.json() }))

    companion object {
        fun defaults(geminiDefaultModel: String = LiveServiceProfile.GEMINI_DEFAULT_MODEL): LiveServiceCatalog =
            LiveServiceCatalog(
                profiles = LiveServiceProfile.builtInDefaults(geminiDefaultModel),
                selectedID = LiveServiceProfile.QWEN_DEFAULT_ID,
            )

        private fun ensureSlots(current: List<LiveServiceProfile>): List<LiveServiceProfile> {
            val defaults = LiveServiceProfile.builtInDefaults()
            if (current.map { it.id } == defaults.map { it.id }) return current
            return defaults.map { slot ->
                current.firstOrNull { it.id == slot.id || it.protocolID == slot.protocolID }
                    ?.copy(id = slot.id, name = slot.name)
                    ?: slot
            }
        }

        private fun normalizeSingle(profile: LiveServiceProfile): Pair<List<LiveServiceProfile>, String> {
            val defaults = LiveServiceProfile.builtInDefaults()
            val slotID = LiveServiceProfile.builtInSlotID(profile.protocolID)
            if (slotID != null) {
                val normalized = profile.copy(
                    id = slotID,
                    name = LiveServiceProfile.builtInDisplayName(profile.protocolID) ?: profile.name,
                )
                return defaults.map { if (it.id == slotID) normalized else it } to slotID
            }
            val fallbackIndex = defaults.indexOfFirst { it.id == profile.id }.let { if (it >= 0) it else 0 }
            val updated = defaults.mapIndexed { index, existing -> if (index == fallbackIndex) profile else existing }
            return updated to profile.id
        }

        /**
         * Losslessly migrates legacy multi-profile catalogs (v0.8.x / v0.9.x) into the fixed built-in slots;
         * a slot missing from an older catalog (Soniox) gets its defaults.
         * - Prioritizes the previously selected profile for its protocol slot.
         * - For other protocols, prefers the first valid customized profile, then first valid profile, then default.
         * - Upgrades Gemini's legacy default model ID only when it matches the exact old default constant.
         */
        fun migrate(
            rawProfiles: List<LiveServiceProfile>,
            rawSelectedID: String,
            currentGeminiDefaultModel: String = LiveServiceProfile.GEMINI_DEFAULT_MODEL,
        ): LiveServiceCatalog {
            val originalSelected = rawProfiles.firstOrNull { it.id == rawSelectedID }
            val defaults = LiveServiceProfile.builtInDefaults(currentGeminiDefaultModel)

            val migratedSlots = defaults.map { baseSlot ->
                val candidates = rawProfiles.filter { it.protocolID == baseSlot.protocolID }
                val chosen = if (originalSelected != null && originalSelected.protocolID == baseSlot.protocolID) {
                    originalSelected
                } else {
                    val validCandidates = candidates.filter { runCatching { it.validate() }.isSuccess }
                    validCandidates.firstOrNull { it.isCustomizedFromDefault(currentGeminiDefaultModel) }
                        ?: validCandidates.firstOrNull()
                }

                if (chosen == null) {
                    baseSlot
                } else {
                    val upgradedModel = if (
                        baseSlot.protocolID == LiveServiceProfile.GEMINI_PROTOCOL_ID &&
                        chosen.modelID == LiveServiceProfile.LEGACY_GEMINI_DEFAULT_MODEL
                    ) {
                        currentGeminiDefaultModel
                    } else {
                        chosen.modelID
                    }
                    chosen.copy(
                        id = baseSlot.id,
                        name = baseSlot.name,
                        modelID = upgradedModel,
                    )
                }
            }

            val mappedSelectedID = originalSelected
                ?.let { LiveServiceProfile.builtInSlotID(it.protocolID) }
                ?: LiveServiceProfile.QWEN_DEFAULT_ID

            return LiveServiceCatalog(migratedSlots, mappedSelectedID)
        }

        fun parse(json: JSONObject): LiveServiceCatalog = parse(json, LiveServiceProfile.GEMINI_DEFAULT_MODEL)

        fun parse(json: JSONObject, currentGeminiDefaultModel: String): LiveServiceCatalog {
            val list = json.getJSONArray("profiles")
            val profiles = (0 until list.length()).map { LiveServiceProfile.parse(list.getJSONObject(it)) }
            val selected = json.getString("selectedID")
            require(profiles.any { it.id == selected } && profiles.distinctBy { it.id }.size == profiles.size)
            return migrate(profiles, selected, currentGeminiDefaultModel)
        }
    }
}
