package com.localrecorder.shengjian

import android.content.Context
import com.localrecorder.live.AudioSourceMode
import com.localrecorder.live.InterfaceLanguage
import com.localrecorder.live.LiveMessage
import com.localrecorder.live.LiveTranslateException
import com.localrecorder.live.LiveTranslateConfig
import org.json.JSONObject

/** Android-only behaviour, kept apart from the configuration shared with macOS. */
data class AppOptions(
    val autoReconnect: Boolean = true,
    val bluetoothMicrophone: Boolean = false,
    /** Finalized transcripts are saved under filesDir/sessions (docs/SESSIONS.md); off = memory only. */
    val saveSessions: Boolean = true,
    /** Raw 16 kHz mono AAC-LC audio saved under filesDir/sessions/audio (docs/SESSIONS.md #88). */
    val saveAudio: Boolean = true,
    val audioSourceMode: AudioSourceMode = AudioSourceMode.MICROPHONE,
    val floatingSubtitle: Boolean = false,
    /** True once the user explicitly toggled floating subtitles on or off (prevents re-enabling after opt-out). */
    val floatingSubtitleUserSet: Boolean = false,
    val floatingBilingual: Boolean = true,
    val floatingOffsetX: Int = Int.MIN_VALUE,
    val floatingOffsetY: Int = Int.MIN_VALUE,
)

/** Non-secret settings; the LiveTranslate JSON matches the macOS `livetranslate.configuration.v1` value. */
class SettingsStore(context: Context) {
    private val prefs = context.getSharedPreferences("settings", Context.MODE_PRIVATE)

    fun load(): LiveTranslateConfig = LiveTranslateConfig.fromJson(prefs.getString(KEY, null))

    fun loadDialogueLanguages(): Pair<String, String> {
        val a = prefs.getString("dialogue.languageA", "zh")
        val b = prefs.getString("dialogue.languageB", "en")
        val supported = LiveTranslateConfig.LANGUAGES.map { it.first }
        return if (a != null && b != null && a != b && a in supported && b in supported) a to b else "zh" to "en"
    }

    fun saveDialogueLanguages(a: String, b: String) {
        prefs.edit().putString("dialogue.languageA", a).putString("dialogue.languageB", b).apply()
    }

    /** Validates and normalizes before saving; throws LiveTranslateException on invalid input. */
    fun save(config: LiveTranslateConfig, allowLocalhost: Boolean = false): LiveTranslateConfig {
        val normalized = config.normalized(allowLocalhost)
        // A saved selection must survive an immediate app/process restart.
        if (!prefs.edit().putString(KEY, normalized.toJson()).commit()) {
            throw LiveTranslateException(LiveMessage.SettingsSaveFailed)
        }
        return normalized
    }

    fun loadInterfaceLanguage(): InterfaceLanguage =
        InterfaceLanguage.of(prefs.getString(InterfaceLanguage.PREFERENCE_KEY, null))

    fun saveInterfaceLanguage(language: InterfaceLanguage) {
        prefs.edit().putString(InterfaceLanguage.PREFERENCE_KEY, language.tag).apply()
    }

    fun loadOptions(): AppOptions = try {
        val json = JSONObject(prefs.getString(OPTIONS_KEY, null) ?: "{}")
        AppOptions(
            autoReconnect = json.optBoolean("autoReconnect", true),
            bluetoothMicrophone = json.optBoolean("bluetoothMicrophone", false),
            saveSessions = json.optBoolean("saveSessions", true),
            saveAudio = json.optBoolean("saveAudio", true),
            audioSourceMode = AudioSourceMode.of(json.optString("audioSourceMode", AudioSourceMode.MICROPHONE.id)),
            floatingSubtitle = json.optBoolean("floatingSubtitle", false),
            floatingSubtitleUserSet = json.optBoolean("floatingSubtitleUserSet", false),
            floatingBilingual = json.optBoolean("floatingBilingual", true),
            floatingOffsetX = json.optInt("floatingOffsetX", Int.MIN_VALUE),
            floatingOffsetY = json.optInt("floatingOffsetY", Int.MIN_VALUE),
        )
    } catch (_: Exception) {
        AppOptions()
    }

    fun saveOptions(options: AppOptions) {
        val json = JSONObject()
            .put("autoReconnect", options.autoReconnect)
            .put("bluetoothMicrophone", options.bluetoothMicrophone)
            .put("saveSessions", options.saveSessions)
            .put("saveAudio", options.saveAudio)
            .put("audioSourceMode", options.audioSourceMode.id)
            .put("floatingSubtitle", options.floatingSubtitle)
            .put("floatingSubtitleUserSet", options.floatingSubtitleUserSet)
            .put("floatingBilingual", options.floatingBilingual)
            .put("floatingOffsetX", options.floatingOffsetX)
            .put("floatingOffsetY", options.floatingOffsetY)
        prefs.edit().putString(OPTIONS_KEY, json.toString()).apply()
    }

    private companion object {
        const val KEY = "livetranslate.configuration.v1"
        const val OPTIONS_KEY = "android.options.v1"
    }
}
