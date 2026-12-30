package com.localrecorder.live

/**
 * Supplement the device AEC with a conservative playback-reference check. PCM16 on both
 * sides is averaged to 4 kHz for comparison only. No playback samples enter either recording.
 * The output queue may contain 30 s of *future* audio, so align on the hardware playback head.
 *
 * One instance per player. appendPlayback runs on the session thread, capture on the mic
 * thread. Copy only the relevant reference window under the lock, never the correlation loop.
 */
class DuplexAudio {
    private val reference = FloatArray(31 * 4_000)
    private var written = 0L
    private var sum = 0
    private var partial = 0
    private var nearBlocks = 0
    private var hold = 0
    val ducking: Boolean get() = hold > 0

    @Synchronized
    fun appendPlayback(pcm: ByteArray) {
        for (i in 0 until pcm.size - 1 step 2) {
            sum += sample(pcm, i)
            if (++partial == 6) {
                reference[(written++ % reference.size).toInt()] = sum / 6f
                sum = 0
                partial = 0
            }
        }
    }

    @Synchronized
    private fun rendered(head: Long, span: Int): FloatArray {
        val end = minOf(head, written)
        val start = maxOf(0, written - reference.size, end - span)
        if (start >= end) return FloatArray(0)
        return FloatArray((end - start).toInt()) { reference[((start + it) % reference.size).toInt()] }
    }

    /** Only the returned recognition copy can contain a suppressed echo. Never mutate [pcm]. */
    fun capture(pcm: ByteArray, playedFrames: Long, loudspeaker: Boolean): ByteArray {
        if (!loudspeaker || playedFrames <= 0) {
            nearBlocks = 0
            hold = 0
            return pcm
        }
        val blocks = pcm.size / BLOCK_BYTES
        val history = rendered(playedFrames / 6, blocks * BLOCK + DELAY)
        val input = FloatArray(BLOCK)
        var output = pcm
        for (block in 0 until blocks) {
            val offset = block * BLOCK_BYTES
            var energy = 0f
            for (i in input.indices) {
                val j = offset + i * 8
                val x = (sample(pcm, j) + sample(pcm, j + 2) + sample(pcm, j + 4) + sample(pcm, j + 6)) / 4f
                input[i] = x
                energy += x * x
            }
            val end = history.size - (blocks - block - 1) * BLOCK
            val match = if (energy > 0) matchSquared(history, end, input, energy) else 0f
            // The unexplained energy in the least-squares fit protects even a quieter
            // simultaneous talker. Leave ambiguous blocks and short flush tails intact.
            val residual = energy * (1f - match)
            if (match >= 0.86f * 0.86f && residual < BLOCK * 160f * 160f) {
                if (output === pcm) output = pcm.copyOf()
                output.fill(0, offset, offset + BLOCK_BYTES)
            }
            // Two consecutive 25 ms blocks above roughly -38 dBFS with little correlation.
            // Hold the lower volume across short syllable gaps, then return to the user's gain.
            nearBlocks = if (energy >= BLOCK * 410f * 410f && match < 0.45f * 0.45f) nearBlocks + 1 else 0
            hold = if (nearBlocks >= 2) 12 else maxOf(0, hold - 1)
        }
        return output
    }

    private fun matchSquared(history: FloatArray, end: Int, input: FloatArray, energy: Float): Float {
        var peak = 0f
        for (start in maxOf(0, end - BLOCK - DELAY)..(end - BLOCK)) {
            var cross = 0f
            var power = 0f
            for (i in input.indices) {
                val y = history[start + i]
                power += y * y
                cross += input[i] * y
            }
            if (power <= 0) continue
            val score = cross * cross / (energy * power)
            peak = maxOf(peak, score)
            // Refine plausible alignments to 1/16 ms. A fractional acoustic delay otherwise
            // leaves enough residual energy to be mistaken for a quieter second source.
            if (score < 0.5f || start + BLOCK >= end) continue
            for (phase in 1..3) {
                val fraction = phase * 0.25f
                cross = 0f
                power = 0f
                for (i in input.indices) {
                    val y = history[start + i] * (1 - fraction) + history[start + i + 1] * fraction
                    power += y * y
                    cross += input[i] * y
                }
                if (power > 0) peak = maxOf(peak, cross * cross / (energy * power))
            }
        }
        return peak
    }

    private companion object {
        const val BLOCK = 100 // 25 ms at 4 kHz
        const val BLOCK_BYTES = BLOCK * 4 * 2 // 16 kHz PCM16
        const val DELAY = 1_000 // search the preceding 250 ms for speaker-to-mic delay

        fun sample(data: ByteArray, i: Int) = (data[i].toInt() and 255) or (data[i + 1].toInt() shl 8)
    }
}
