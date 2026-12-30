package com.localrecorder.live

import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.PI
import kotlin.math.sin
import org.junit.Assert.*
import org.junit.Test

class DuplexAudioTest {
    private fun pcm(rate: Int, samples: Int, signal: (Double) -> Double): ByteArray {
        val bytes = ByteBuffer.allocate(samples * 2).order(ByteOrder.LITTLE_ENDIAN)
        repeat(samples) { bytes.putShort(signal((it + 0.5) / rate).toInt().toShort()) }
        return bytes.array()
    }

    // Synthetic, non-periodic reference distinguishes the rendered audio from queued samples.
    private fun far(t: Double) = 8_000 * sin(2 * PI * (240 * t + 360 * t * t))
    private fun near(t: Double) = 5_000 * sin(2 * PI * (750 * t + 40 * t * t))
    private val reference = pcm(24_000, 24_000, ::far)
    private val microphone = pcm(16_000, 1_600, ::near)
    private val echo = pcm(16_000, 1_600) { far(it) * 0.3 }

    @Test fun testPreservesNearSpeechAndDucksPlayback() {
        val filter = DuplexAudio()
        filter.appendPlayback(reference)
        val mixed = pcm(16_000, 1_600) { near(it) + far(it) * 0.1 }
        assertArrayEquals(mixed, filter.capture(mixed, 2_400, true))
        assertTrue(filter.ducking)
        repeat(3) { filter.capture(ByteArray(3_200), 4_800L + it * 2_400, true) }
        assertFalse(filter.ducking)
    }

    @Test fun testFiltersEchoOnlyForRecognition() {
        val filter = DuplexAudio()
        filter.appendPlayback(reference.copyOfRange(0, 14))
        filter.appendPlayback(reference.copyOfRange(14, reference.size))
        val raw = echo.copyOf()
        // The mic is hearing audio rendered 75 ms ago, not what the player has queued.
        assertArrayEquals(ByteArray(echo.size), filter.capture(raw, 4_200, true))
        assertArrayEquals(echo, raw)
        assertFalse(filter.ducking)
        assertArrayEquals(microphone, filter.capture(microphone, 6_600, true))
        assertTrue(filter.ducking)
    }

    @Test fun echoCanFallBetweenTwoReferenceSamples() {
        val filter = DuplexAudio()
        filter.appendPlayback(reference)
        val echo = pcm(16_000, 1_600) { far(it + 0.000125) * 0.3 }
        assertArrayEquals(ByteArray(echo.size), filter.capture(echo, 4_200, true))
        assertFalse(filter.ducking)
    }

    @Test fun testHeadphonesBypassAndRestoreVolume() {
        val filter = DuplexAudio()
        filter.appendPlayback(reference)
        filter.capture(microphone, 2_400, true)
        assertTrue(filter.ducking)
        assertArrayEquals(echo, filter.capture(echo, 2_400, false))
        assertFalse(filter.ducking)
        assertArrayEquals(microphone, filter.capture(microphone, 0, true))
        assertFalse(filter.ducking)
    }

    @Test fun quieterOverlappingVoiceSurvivesEvenWhenCorrelationIsHigh() {
        val filter = DuplexAudio()
        filter.appendPlayback(reference)
        val mixed = pcm(16_000, 1_600) { far(it) * 0.6 + near(it) * 0.10 }
        assertArrayEquals(mixed, filter.capture(mixed, 2_400, true))
        val tail = mixed.copyOfRange(0, 320)
        assertArrayEquals(tail, filter.capture(tail, 2_640, true))
    }

    @Test fun noSuppressionOfFutureAudioOrUnrelatedShortSound() {
        val filter = DuplexAudio()
        filter.appendPlayback(reference)
        val future = pcm(16_000, 1_600) { far(it + 0.6) * 0.3 }
        assertArrayEquals(future, filter.capture(future, 2_400, true))
        filter.capture(microphone, 0, false)
        filter.capture(microphone.copyOfRange(0, 800), 3_000, true)
        assertFalse(filter.ducking)
    }
}
