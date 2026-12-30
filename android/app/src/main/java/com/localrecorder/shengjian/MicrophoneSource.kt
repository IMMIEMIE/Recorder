package com.localrecorder.shengjian

import android.annotation.SuppressLint
import android.media.AudioDeviceInfo
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.MediaRecorder
import android.media.audiofx.AcousticEchoCanceler
import com.localrecorder.live.LiveMessage
import com.localrecorder.live.LiveTranslateConfig
import com.localrecorder.live.LiveTranslateException

/**
 * 16 kHz mono PCM16 from the microphone, delivered in 100 ms chunks on a dedicated thread.
 * Prefer the speech-recognition path and attach AEC independently. Keep the call path
 * for Bluetooth headset input, or as a fallback when explicit AEC is unavailable.
 */
class MicrophoneSource(
    private val onChunk: (ByteArray) -> Unit,
    private val onError: (LiveMessage) -> Unit,
    private val loudspeaker: Boolean = false,
    private val preferredDevice: AudioDeviceInfo? = null,
) {
    @Volatile private var running = false
    private var record: AudioRecord? = null
    private var thread: Thread? = null
    private var echoCanceler: AcousticEchoCanceler? = null

    /** Identifies this capture in the system's recording configurations. */
    var sessionId = 0
        private set
    val echoCancelled: Boolean get() = echoCanceler != null

    /** The caller must hold RECORD_AUDIO. */
    @SuppressLint("MissingPermission")
    fun start() {
        val rate = LiveTranslateConfig.INPUT_SAMPLE_RATE
        val minimum = AudioRecord.getMinBufferSize(rate, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT)
        if (minimum <= 0) throw LiveTranslateException(LiveMessage.MicUnsupported)
        fun open(source: Int) = AudioRecord(
            source, rate, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT,
            maxOf(minimum, CHUNK_BYTES * 4),
        )
        val headset = preferredDevice != null
        var recorder = open(if (headset) MediaRecorder.AudioSource.VOICE_COMMUNICATION else MediaRecorder.AudioSource.VOICE_RECOGNITION)
        if (loudspeaker && !headset) {
            if (recorder.state == AudioRecord.STATE_INITIALIZED) echoCanceler = enableEchoCanceler(recorder.audioSessionId)
            if (!echoCancelled) {
                // Only retry before starting capture. Never reopen a live recorder just to change AEC.
                recorder.release()
                recorder = open(MediaRecorder.AudioSource.VOICE_COMMUNICATION)
            }
        }
        if (recorder.state != AudioRecord.STATE_INITIALIZED) {
            recorder.release()
            throw LiveTranslateException(LiveMessage.MicOpenPermissionOrBusy)
        }
        preferredDevice?.let(recorder::setPreferredDevice)
        if (loudspeaker && !echoCancelled) echoCanceler = enableEchoCanceler(recorder.audioSessionId)
        try {
            recorder.startRecording()
        } catch (e: RuntimeException) {
            releaseEffects()
            recorder.release()
            throw e
        }
        if (recorder.recordingState != AudioRecord.RECORDSTATE_RECORDING) {
            releaseEffects()
            recorder.release()
            throw LiveTranslateException(LiveMessage.MicStartFailed)
        }
        sessionId = recorder.audioSessionId
        record = recorder
        running = true
        thread = Thread({ loop(recorder) }, "microphone").also { it.start() }
    }

    private fun loop(recorder: AudioRecord) {
        val buffer = ByteArray(CHUNK_BYTES)
        while (running) {
            var filled = 0
            while (running && filled < CHUNK_BYTES) {
                val count = recorder.read(buffer, filled, CHUNK_BYTES - filled)
                if (count < 0) {
                    if (running) {
                        running = false
                        onError(LiveMessage.MicReadFailed(count))
                    }
                    return
                }
                filled += count
            }
            if (filled > 0) onChunk(buffer.copyOf(filled))
        }
    }

    /** Stops capture and waits for the last chunk to be delivered. */
    fun stop() {
        running = false
        val recorder = record ?: return
        record = null
        try {
            recorder.stop()
        } catch (_: IllegalStateException) {
        }
        thread?.join(1_000)
        thread = null
        releaseEffects()
        recorder.release()
    }

    /** Main thread. The output track's actual route supersedes the initial device list. */
    fun setEchoCancellation(enabled: Boolean): Boolean {
        val recorder = record ?: return false
        if (!enabled) releaseEffects()
        else if (!echoCancelled) echoCanceler = enableEchoCanceler(recorder.audioSessionId)
        return echoCancelled
    }

    /** Best effort: many devices already cancel echo on the voice-call path. */
    private fun enableEchoCanceler(session: Int): AcousticEchoCanceler? {
        try {
            if (!AcousticEchoCanceler.isAvailable()) return null
            val effect = AcousticEchoCanceler.create(session) ?: return null
            try {
                effect.enabled = true
                if (effect.enabled) return effect
            } catch (_: RuntimeException) {
                // An unsupported route can reject the effect even after creation.
            }
            effect.release()
        } catch (_: Exception) {
        }
        return null
    }

    private fun releaseEffects() {
        try {
            echoCanceler?.release()
        } catch (_: Exception) {
        }
        echoCanceler = null
    }

    private companion object {
        const val CHUNK_BYTES = LiveTranslateConfig.INPUT_SAMPLE_RATE * 2 / 10
    }
}
