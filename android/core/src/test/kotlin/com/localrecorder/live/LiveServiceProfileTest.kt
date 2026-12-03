package com.localrecorder.live

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class LiveServiceProfileTest {

    @Test
    fun defaultCatalogHasFixedFourBuiltInSlots() {
        val catalog = LiveServiceCatalog.defaults()
        assertEquals(
            listOf(
                LiveServiceProfile.QWEN_DEFAULT_ID,
                LiveServiceProfile.GEMINI_DEFAULT_ID,
                LiveServiceProfile.VOLC_AST_DEFAULT_ID,
                LiveServiceProfile.SONIOX_DEFAULT_ID,
            ),
            catalog.profiles.map { it.id },
        )
        assertEquals(LiveServiceProfile.QWEN_DEFAULT_ID, catalog.selectedID)
        assertEquals(GeminiLiveAdapter.DEFAULT_MODEL, catalog.profile(LiveServiceProfile.GEMINI_DEFAULT_ID)!!.modelID)
    }

    @Test
    fun legacyV080SingleEndpointMigratesLosslesslyIntoFourSlots() {
        val legacyJson = """{"enabled":true,"endpoint":"wss://dashscope-intl.aliyuncs.com/api-ws/v1/realtime","language":"en"}"""
        val config = LiveTranslateConfig.fromJson(legacyJson)
        assertEquals(4, config.catalog.profiles.size)
        assertEquals(LiveServiceProfile.QWEN_DEFAULT_ID, config.profile.id)
        assertEquals("wss://dashscope-intl.aliyuncs.com/api-ws/v1/realtime", config.endpoint)
        assertEquals("livetranslate:wss://dashscope-intl.aliyuncs.com/api-ws/v1/realtime", config.keyAccount)
        assertEquals(LiveServiceProfile.GEMINI_DEFAULT_ENDPOINT, config.catalog.profile(LiveServiceProfile.GEMINI_DEFAULT_ID)!!.endpoint)
        assertEquals(LiveServiceProfile.VOLC_AST_DEFAULT_ENDPOINT, config.catalog.profile(LiveServiceProfile.VOLC_AST_DEFAULT_ID)!!.endpoint)
    }

    @Test
    fun legacyMultiProfileCatalogMigratesSelectionCustomSettingsAndDropsDirtyEntries() {
        val rawCatalog = JSONObject()
            .put("selectedID", "qwen2")
            .put(
                "profiles",
                JSONArray()
                    .put(LiveServiceProfile.qwenDefault().json())
                    .put(
                        LiveServiceProfile(
                            id = "qwen2",
                            name = "我的国内专线",
                            endpoint = "wss://ws-cn-shanghai.aliyuncs.com/api-ws/v1/realtime",
                            modelID = "qwen3.8-custom-model",
                            turnDetection = "speaker_detection",
                            threshold = 0.7,
                            silenceMS = 1400,
                        ).json(),
                    )
                    .put(
                        LiveServiceProfile(
                            id = "dirty-empty",
                            name = "新配置",
                            endpoint = "wss://broken.example.com/ws",
                            modelID = "",
                            protocolID = LiveServiceProfile.VOLC_AST_PROTOCOL_ID,
                            version = LiveServiceProfile.VOLC_AST_VERSION,
                        ).json(),
                    )
                    .put(
                        LiveServiceProfile.seedLiveInterpret(
                            id = "volc-custom",
                            name = "火山专线",
                            endpoint = "wss://openspeech.byteplusapi.com/api/v4/ast/v2/translate",
                            resourceID = "volc.service_type.99999",
                            sourceLanguage = "zhen",
                        ).json().put("appKey", "legacy-app-123"),
                    )
                    .put(
                        LiveServiceProfile(
                            id = "gemini-legacy",
                            name = "Gemini 自定义",
                            endpoint = LiveServiceProfile.GEMINI_DEFAULT_ENDPOINT,
                            modelID = LiveServiceProfile.LEGACY_GEMINI_DEFAULT_MODEL,
                            protocolID = LiveServiceProfile.GEMINI_PROTOCOL_ID,
                            version = LiveServiceProfile.GEMINI_VERSION,
                        ).json(),
                    ),
            )

        val migrated = LiveServiceCatalog.parse(rawCatalog)
        assertEquals(
            listOf(
                LiveServiceProfile.QWEN_DEFAULT_ID,
                LiveServiceProfile.GEMINI_DEFAULT_ID,
                LiveServiceProfile.VOLC_AST_DEFAULT_ID,
                LiveServiceProfile.SONIOX_DEFAULT_ID,
            ),
            migrated.profiles.map { it.id },
        )
        assertEquals(LiveServiceProfile.QWEN_DEFAULT_ID, migrated.selectedID)

        // Selected Qwen custom profile wins over untouched qwen-default and preserves keyAccount.
        val qwen = migrated.profile(LiveServiceProfile.QWEN_DEFAULT_ID)!!
        assertEquals(LiveServiceProfile.QWEN_DISPLAY_NAME, qwen.name)
        assertEquals("wss://ws-cn-shanghai.aliyuncs.com/api-ws/v1/realtime", qwen.endpoint)
        assertEquals("qwen3.8-custom-model", qwen.modelID)
        assertEquals("speaker_detection", qwen.turnDetection)
        assertEquals(0.7, qwen.threshold, 0.0001)
        assertEquals(1400, qwen.silenceMS)
        assertEquals("livetranslate:wss://ws-cn-shanghai.aliyuncs.com/api-ws/v1/realtime", LiveTranslateConfig(catalog = migrated).keyAccount)

        // Valid customized volc-ast wins over invalid dirty-empty entry.
        val volc = migrated.profile(LiveServiceProfile.VOLC_AST_DEFAULT_ID)!!
        assertEquals(LiveServiceProfile.VOLC_AST_DISPLAY_NAME, volc.name)
        assertEquals("wss://openspeech.byteplusapi.com/api/v4/ast/v2/translate", volc.endpoint)
        assertEquals("volc.service_type.99999", volc.modelID)
        assertEquals("zhen", volc.sourceLanguage)
        // The legacy volc-ast appKey (dual-credential auth, issue #67) is dropped and never written again,
        // so the saved configuration and the copied probe configuration carry no credential field.
        val reserialized = LiveTranslateConfig(catalog = migrated).toJson()
        assertFalse(reserialized.contains("appKey"))
        assertFalse(reserialized.contains("legacy-app-123"))

        // Gemini slot resolves to current default model constant.
        val gemini = migrated.profile(LiveServiceProfile.GEMINI_DEFAULT_ID)!!
        assertEquals(LiveServiceProfile.GEMINI_DISPLAY_NAME, gemini.name)
        assertEquals(GeminiLiveAdapter.DEFAULT_MODEL, gemini.modelID)
    }

    @Test
    fun legacyGeminiDefaultModelUpgradesAutomaticallyWhileCustomModelIsPreserved() {
        val futureDefaultModel = "models/gemini-4.5-live-translate"

        for (legacyModel in listOf(
            LiveServiceProfile.LEGACY_GEMINI_DEFAULT_MODEL,
            LiveServiceProfile.LEGACY_GEMINI_35_DEFAULT_MODEL,
            "  ${LiveServiceProfile.LEGACY_GEMINI_35_DEFAULT_MODEL} ",
        )) {
            val legacyProfile = LiveServiceProfile(
                id = "g-old",
                name = "Old Gemini",
                endpoint = LiveServiceProfile.GEMINI_DEFAULT_ENDPOINT,
                modelID = legacyModel,
                protocolID = LiveServiceProfile.GEMINI_PROTOCOL_ID,
                version = LiveServiceProfile.GEMINI_VERSION,
            )
            assertFalse("legacy default model is not treated as customized: $legacyModel", legacyProfile.isCustomizedFromDefault(futureDefaultModel))
            val legacyDefaultJson = JSONObject()
                .put("selectedID", "g-old")
                .put("profiles", JSONArray().put(legacyProfile.json()))
            val upgraded = LiveServiceCatalog.parse(legacyDefaultJson, currentGeminiDefaultModel = futureDefaultModel)
            assertEquals(LiveServiceProfile.GEMINI_DEFAULT_ID, upgraded.selectedID)
            assertEquals("legacy model $legacyModel must upgrade", futureDefaultModel, upgraded.selected.modelID)
        }

        // Custom proxy endpoint with a legacy default model ID keeps its pinned model verbatim.
        val proxyJson = JSONObject()
            .put("selectedID", "g-proxy")
            .put(
                "profiles",
                JSONArray().put(
                    LiveServiceProfile(
                        id = "g-proxy",
                        name = "Proxy Gemini",
                        endpoint = "wss://gemini-proxy.example.com/ws/BidiGenerateContent",
                        modelID = LiveServiceProfile.LEGACY_GEMINI_35_DEFAULT_MODEL,
                        protocolID = LiveServiceProfile.GEMINI_PROTOCOL_ID,
                        version = LiveServiceProfile.GEMINI_VERSION,
                    ).json(),
                ),
            )
        val proxyMigrated = LiveServiceCatalog.parse(proxyJson, currentGeminiDefaultModel = futureDefaultModel)
        assertEquals(LiveServiceProfile.LEGACY_GEMINI_35_DEFAULT_MODEL, proxyMigrated.selected.modelID)
        assertEquals("wss://gemini-proxy.example.com/ws/BidiGenerateContent", proxyMigrated.selected.endpoint)

        // Multi-candidate Gemini migration: a customized Gemini entry beats a legacy 3.5 default entry when another protocol is selected.
        val competingJson = JSONObject()
            .put("selectedID", LiveServiceProfile.QWEN_DEFAULT_ID)
            .put(
                "profiles",
                JSONArray()
                    .put(LiveServiceProfile.qwenDefault().json())
                    .put(LiveServiceProfile.geminiDefault(modelID = LiveServiceProfile.LEGACY_GEMINI_35_DEFAULT_MODEL).json())
                    .put(
                        LiveServiceProfile(
                            id = "g-custom-win",
                            name = "Gemini Custom",
                            endpoint = LiveServiceProfile.GEMINI_DEFAULT_ENDPOINT,
                            modelID = "models/gemini-4-live",
                            protocolID = LiveServiceProfile.GEMINI_PROTOCOL_ID,
                            version = LiveServiceProfile.GEMINI_VERSION,
                        ).json(),
                    ),
            )
        val competingMigrated = LiveServiceCatalog.parse(competingJson, currentGeminiDefaultModel = futureDefaultModel)
        assertEquals("models/gemini-4-live", competingMigrated.profile(LiveServiceProfile.GEMINI_DEFAULT_ID)!!.modelID)

        val customModels = listOf(
            "models/gemini-4-live",
            "models/gemini-3.8-live",
            "projects/my-proj/locations/us-central1/publishers/google/models/gemini-4-live-translate",
            "projects/my-proj/locations/us-central1/publishers/google/models/gemini-live-2.5-flash-native-audio",
        )
        for (customModel in customModels) {
            val customJson = JSONObject()
                .put("selectedID", "g-custom")
                .put(
                    "profiles",
                    JSONArray().put(
                        LiveServiceProfile(
                            id = "g-custom",
                            name = "Vertex Custom",
                            endpoint = "wss://us-central1-aiplatform.googleapis.com/ws/google.cloud.aiplatform.v1beta1.LlmBidiService/BidiGenerateContent",
                            modelID = customModel,
                            protocolID = LiveServiceProfile.GEMINI_PROTOCOL_ID,
                            version = LiveServiceProfile.GEMINI_VERSION,
                        ).json(),
                    ),
                )
            val kept = LiveServiceCatalog.parse(customJson, currentGeminiDefaultModel = futureDefaultModel)
            assertEquals(LiveServiceProfile.GEMINI_DEFAULT_ID, kept.selectedID)
            assertEquals("Custom Gemini model must be preserved verbatim", customModel, kept.selected.modelID)
            assertEquals(
                "wss://us-central1-aiplatform.googleapis.com/ws/google.cloud.aiplatform.v1beta1.LlmBidiService/BidiGenerateContent",
                kept.selected.endpoint,
            )
        }
    }

    @Test
    fun resetToDefaultRestoresOnlyTargetSlotWithoutAffectingOtherSlots() {
        val customQwen = LiveServiceProfile.qwenDefault().copy(
            endpoint = "wss://custom-qwen.example.com/api-ws/v1/realtime",
            modelID = "qwen-custom",
            turnDetection = "speaker_detection",
            threshold = 0.8,
            silenceMS = 1800,
        )
        val customGemini = LiveServiceProfile.geminiDefault().copy(
            endpoint = "wss://us-central1-aiplatform.googleapis.com/ws/google.cloud.aiplatform.v1beta1.LlmBidiService/BidiGenerateContent",
            modelID = "models/gemini-custom",
        )
        val customVolc = LiveServiceProfile.seedLiveInterpret(
            endpoint = "wss://openspeech.byteplusapi.com/api/v4/ast/v2/translate",
            resourceID = "volc.custom.1",
            sourceLanguage = "ja",
        )

        val customized = LiveServiceCatalog(customQwen).using(customGemini).using(customVolc)
        val resetVolc = customized.resetToDefault(LiveServiceProfile.VOLC_AST_DEFAULT_ID)

        assertEquals(LiveServiceProfile.VOLC_AST_DEFAULT_ID, resetVolc.selectedID)
        assertEquals(LiveServiceProfile.seedLiveInterpret(), resetVolc.profile(LiveServiceProfile.VOLC_AST_DEFAULT_ID))
        assertEquals(customQwen, resetVolc.profile(LiveServiceProfile.QWEN_DEFAULT_ID))
        assertEquals(customGemini, resetVolc.profile(LiveServiceProfile.GEMINI_DEFAULT_ID))

        val resetQwen = resetVolc.select(LiveServiceProfile.QWEN_DEFAULT_ID).resetToDefault()
        assertEquals(LiveServiceProfile.qwenDefault(), resetQwen.selected)
        assertEquals(customGemini, resetQwen.profile(LiveServiceProfile.GEMINI_DEFAULT_ID))
    }

    @Test
    fun builtInSlotSwitchingKeyIsolationAndConfiguredAlternativesFiltering() {
        val catalog = LiveServiceCatalog.defaults()
        val accounts = catalog.profiles.map { LiveTranslateConfig(catalog = LiveServiceCatalog(it)).keyAccount }
        assertEquals("Each built-in service uses an isolated endpoint keyAccount", 4, accounts.toSet().size)

        val savedKeys = mutableSetOf("livetranslate:" + LiveServiceProfile.qwenDefault().endpoint)
        val hasKey: (LiveServiceProfile) -> Boolean = { profile ->
            ("livetranslate:" + profile.endpoint) in savedKeys
        }

        // Only Qwen has a key: no configured alternatives for slow-service switcher.
        assertTrue(catalog.configuredAlternatives(hasKey).isEmpty())

        // Add Seed 2.0 key: only Seed 2.0 appears as a quick-switch alternative from Qwen.
        savedKeys += "livetranslate:" + LiveServiceProfile.VOLC_AST_DEFAULT_ENDPOINT
        assertEquals(
            listOf(LiveServiceProfile.VOLC_AST_DEFAULT_ID),
            catalog.configuredAlternatives(hasKey).map { it.id },
        )

        // Switch active slot to Seed 2.0: Qwen becomes the only configured alternative.
        val onVolc = catalog.select(LiveServiceProfile.VOLC_AST_DEFAULT_ID)
        assertEquals(
            listOf(LiveServiceProfile.QWEN_DEFAULT_ID),
            onVolc.configuredAlternatives(hasKey).map { it.id },
        )
    }
}
