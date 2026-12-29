package com.localrecorder.sessions

import java.io.EOFException
import java.io.InputStream

/**
 * Pure JVM ADTS (Audio Data Transport Stream) header builder and frame parser for 16 kHz mono
 * AAC-LC local audio recordings (docs/SESSIONS.md #88).
 *
 * ADTS frames are self-delimiting so a crash mid-recording at most truncates the final incomplete
 * frame; every preceding complete frame can be remuxed losslessly into `.m4a` on next launch.
 */
object AdtsParser {
    const val SAMPLE_RATE = 16_000
    const val SAMPLE_RATE_INDEX_16000 = 8
    const val CHANNEL_CONFIG_MONO = 1
    /** MPEG-4 Audio Object Type 2 = AAC-LC (ADTS header stores `objectType - 1 = 1`). */
    const val PROFILE_AAC_LC = 2
    const val BIT_RATE = 48_000
    const val SAMPLES_PER_AAC_FRAME = 1024
    const val ADTS_HEADER_SIZE = 7
    const val ADTS_CRC_HEADER_SIZE = 9

    private val SAMPLE_RATES = intArrayOf(
        96_000, 88_200, 64_000, 48_000,
        44_100, 32_000, 24_000, 22_050,
        16_000, 12_000, 11_025, 8_000,
        7_350,
    )

    data class AdtsFrame(
        val offset: Int,
        val headerSize: Int,
        val frameLength: Int,
        val payloadOffset: Int,
        val payloadLength: Int,
        val sampleRate: Int,
        val sampleRateIndex: Int,
        val channelConfig: Int,
        val profileObjectType: Int,
    )

    data class ParseSummary(
        val frameCount: Long,
        val sampleRate: Int,
        val sampleRateIndex: Int,
        val channelConfig: Int,
        val profileObjectType: Int,
        val durationMs: Long,
        val truncatedTail: Boolean,
    )

    fun sampleRateForIndex(index: Int): Int? = SAMPLE_RATES.getOrNull(index)

    fun durationMs(frameCount: Long, sampleRate: Int = SAMPLE_RATE): Long {
        if (frameCount <= 0L || sampleRate <= 0) return 0L
        return frameCount * SAMPLES_PER_AAC_FRAME.toLong() * 1_000L / sampleRate.toLong()
    }

    fun presentationTimeUs(frameIndex: Long, sampleRate: Int = SAMPLE_RATE): Long {
        if (frameIndex <= 0L || sampleRate <= 0) return 0L
        return frameIndex * SAMPLES_PER_AAC_FRAME.toLong() * 1_000_000L / sampleRate.toLong()
    }

    /** Builds a 7-byte ADTS header (MPEG-4, no CRC) for one raw AAC payload of [aacPayloadLength] bytes. */
    fun buildAdtsHeader(
        aacPayloadLength: Int,
        sampleRateIndex: Int = SAMPLE_RATE_INDEX_16000,
        channelConfig: Int = CHANNEL_CONFIG_MONO,
        profileObjectType: Int = PROFILE_AAC_LC,
    ): ByteArray {
        require(aacPayloadLength >= 0) { "aacPayloadLength must be >= 0" }
        val packetLength = aacPayloadLength + ADTS_HEADER_SIZE
        require(packetLength <= 0x1FFF) { "ADTS frame length exceeds 13-bit limit: $packetLength" }
        require(sampleRateIndex in SAMPLE_RATES.indices) { "unsupported sampleRateIndex: $sampleRateIndex" }
        require(channelConfig in 1..7) { "unsupported channelConfig: $channelConfig" }
        val profileMinus1 = (profileObjectType - 1) and 0x03

        return byteArrayOf(
            0xFF.toByte(),
            0xF1.toByte(), // syncword (0xFFF), ID=0 (MPEG-4), layer=00, protection_absent=1
            ((profileMinus1 shl 6) or ((sampleRateIndex and 0x0F) shl 2) or ((channelConfig ushr 2) and 0x01)).toByte(),
            (((channelConfig and 0x03) shl 6) or ((packetLength ushr 11) and 0x03)).toByte(),
            ((packetLength ushr 3) and 0xFF).toByte(),
            (((packetLength and 0x07) shl 5) or 0x1F).toByte(),
            0xFC.toByte(),
        )
    }

    /** Builds the 2-byte ISO 14496-3 AudioSpecificConfig (`csd-0`) for MP4 / MediaMuxer. */
    fun buildAudioSpecificConfig(
        sampleRateIndex: Int = SAMPLE_RATE_INDEX_16000,
        channelConfig: Int = CHANNEL_CONFIG_MONO,
        profileObjectType: Int = PROFILE_AAC_LC,
    ): ByteArray {
        require(sampleRateIndex in SAMPLE_RATES.indices) { "unsupported sampleRateIndex: $sampleRateIndex" }
        require(channelConfig in 1..7) { "unsupported channelConfig: $channelConfig" }
        val b0 = (((profileObjectType and 0x1F) shl 3) or ((sampleRateIndex ushr 1) and 0x07)).toByte()
        val b1 = (((sampleRateIndex and 0x01) shl 7) or ((channelConfig and 0x0F) shl 3)).toByte()
        return byteArrayOf(b0, b1)
    }

    /** Parses one ADTS header at [offset] in [data], or returns null if invalid or truncated. */
    fun parseHeader(data: ByteArray, offset: Int = 0, limit: Int = data.size): AdtsFrame? {
        if (offset < 0 || offset + ADTS_HEADER_SIZE > limit) return null
        val b0 = data[offset].toInt() and 0xFF
        val b1 = data[offset + 1].toInt() and 0xFF
        // Syncword 0xFFF and layer must be 00.
        if (b0 != 0xFF || (b1 and 0xF6) != 0xF0) return null
        val protectionAbsent = (b1 and 0x01) == 1
        val headerSize = if (protectionAbsent) ADTS_HEADER_SIZE else ADTS_CRC_HEADER_SIZE

        val b2 = data[offset + 2].toInt() and 0xFF
        val b3 = data[offset + 3].toInt() and 0xFF
        val b4 = data[offset + 4].toInt() and 0xFF
        val b5 = data[offset + 5].toInt() and 0xFF

        val profileObjectType = ((b2 ushr 6) and 0x03) + 1
        val sampleRateIndex = (b2 ushr 2) and 0x0F
        val sampleRate = sampleRateForIndex(sampleRateIndex) ?: return null
        val channelConfig = ((b2 and 0x01) shl 2) or ((b3 ushr 6) and 0x03)
        if (channelConfig == 0) return null

        val frameLength = ((b3 and 0x03) shl 11) or (b4 shl 3) or ((b5 ushr 5) and 0x07)
        val payloadLength = frameLength - headerSize
        if (frameLength < headerSize || payloadLength <= 0) return null
        if (offset + frameLength > limit) return null

        return AdtsFrame(
            offset = offset,
            headerSize = headerSize,
            frameLength = frameLength,
            payloadOffset = offset + headerSize,
            payloadLength = payloadLength,
            sampleRate = sampleRate,
            sampleRateIndex = sampleRateIndex,
            channelConfig = channelConfig,
            profileObjectType = profileObjectType,
        )
    }

    /** Parses all valid contiguous ADTS frames from [data], stopping cleanly before any truncated/corrupt tail. */
    fun parseFrames(data: ByteArray, length: Int = data.size): List<AdtsFrame> {
        val limit = minOf(length, data.size)
        val frames = ArrayList<AdtsFrame>()
        var offset = 0
        while (offset + ADTS_HEADER_SIZE <= limit) {
            val frame = parseHeader(data, offset, limit) ?: break
            frames.add(frame)
            offset += frame.frameLength
        }
        return frames
    }

    /**
     * Streams complete ADTS frames from [input], invoking [onFrame] with raw AAC payload bytes
     * (without ADTS header) and monotonically increasing presentation timestamps. Any truncated
     * trailing bytes (e.g. from a mid-write crash) are discarded without failing earlier frames.
     */
    fun streamFrames(
        input: InputStream,
        onFrame: (frameIndex: Long, header: AdtsFrame, payload: ByteArray, ptsUs: Long) -> Unit = { _, _, _, _ -> },
    ): ParseSummary {
        val headerBuf = ByteArray(ADTS_HEADER_SIZE)
        var frameCount = 0L
        var firstHeader: AdtsFrame? = null
        var truncatedTail = false

        while (true) {
            val readHeader = readExactOrEof(input, headerBuf, 0, ADTS_HEADER_SIZE)
            if (readHeader == 0) break
            if (readHeader < ADTS_HEADER_SIZE) {
                truncatedTail = true
                break
            }
            val parsed = parseHeaderLenientLength(headerBuf)
            if (parsed == null) {
                truncatedTail = true
                break
            }
            val extraHeader = parsed.headerSize - ADTS_HEADER_SIZE
            if (extraHeader > 0) {
                val crc = ByteArray(extraHeader)
                if (readExactOrEof(input, crc, 0, extraHeader) < extraHeader) {
                    truncatedTail = true
                    break
                }
            }
            val payload = ByteArray(parsed.payloadLength)
            if (readExactOrEof(input, payload, 0, parsed.payloadLength) < parsed.payloadLength) {
                truncatedTail = true
                break
            }
            val reference = firstHeader ?: parsed.also { firstHeader = it }
            val ptsUs = presentationTimeUs(frameCount, reference.sampleRate)
            onFrame(frameCount, parsed, payload, ptsUs)
            frameCount++
        }

        val ref = firstHeader
        val sampleRate = ref?.sampleRate ?: SAMPLE_RATE
        return ParseSummary(
            frameCount = frameCount,
            sampleRate = sampleRate,
            sampleRateIndex = ref?.sampleRateIndex ?: SAMPLE_RATE_INDEX_16000,
            channelConfig = ref?.channelConfig ?: CHANNEL_CONFIG_MONO,
            profileObjectType = ref?.profileObjectType ?: PROFILE_AAC_LC,
            durationMs = durationMs(frameCount, sampleRate),
            truncatedTail = truncatedTail,
        )
    }

    private fun parseHeaderLenientLength(header: ByteArray): AdtsFrame? {
        val b0 = header[0].toInt() and 0xFF
        val b1 = header[1].toInt() and 0xFF
        if (b0 != 0xFF || (b1 and 0xF6) != 0xF0) return null
        val protectionAbsent = (b1 and 0x01) == 1
        val headerSize = if (protectionAbsent) ADTS_HEADER_SIZE else ADTS_CRC_HEADER_SIZE
        val b2 = header[2].toInt() and 0xFF
        val b3 = header[3].toInt() and 0xFF
        val b4 = header[4].toInt() and 0xFF
        val b5 = header[5].toInt() and 0xFF
        val profileObjectType = ((b2 ushr 6) and 0x03) + 1
        val sampleRateIndex = (b2 ushr 2) and 0x0F
        val sampleRate = sampleRateForIndex(sampleRateIndex) ?: return null
        val channelConfig = ((b2 and 0x01) shl 2) or ((b3 ushr 6) and 0x03)
        if (channelConfig == 0) return null
        val frameLength = ((b3 and 0x03) shl 11) or (b4 shl 3) or ((b5 ushr 5) and 0x07)
        val payloadLength = frameLength - headerSize
        if (frameLength < headerSize || payloadLength <= 0) return null
        return AdtsFrame(
            offset = 0,
            headerSize = headerSize,
            frameLength = frameLength,
            payloadOffset = headerSize,
            payloadLength = payloadLength,
            sampleRate = sampleRate,
            sampleRateIndex = sampleRateIndex,
            channelConfig = channelConfig,
            profileObjectType = profileObjectType,
        )
    }

    private fun readExactOrEof(input: InputStream, buf: ByteArray, offset: Int, length: Int): Int {
        var total = 0
        while (total < length) {
            val n = try {
                input.read(buf, offset + total, length - total)
            } catch (_: EOFException) {
                -1
            }
            if (n < 0) break
            total += n
        }
        return total
    }
}
