package com.localrecorder.shengjian

import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.media.MediaMuxer
import android.os.StatFs
import android.os.SystemClock
import com.localrecorder.sessions.AdtsParser
import com.localrecorder.sessions.SegmentAudio
import com.localrecorder.sessions.SessionRecord
import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.nio.ByteBuffer
import java.nio.file.AtomicMoveNotSupportedException
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Lossless ADTS (`.aac.part`) to MP4/M4A (`.m4a.tmp`) remuxer built purely on Android's native
 * [MediaMuxer] and pure JVM [AdtsParser]. Used both on normal stop and during startup crash recovery.
 */
object RawAudioMuxer {
    /**
     * Parses complete ADTS frames from [partFile] and remuxes them losslessly into [tmpM4aFile].
     * Returns the resulting audio duration in milliseconds (> 0) on success, or null if the input
     * contains no valid frames or muxing fails.
     */
    fun muxAdtsToM4a(partFile: File, tmpM4aFile: File): Long? {
        if (!partFile.isFile || partFile.length() < AdtsParser.ADTS_HEADER_SIZE) return null
        tmpM4aFile.parentFile?.mkdirs()
        if (tmpM4aFile.exists()) tmpM4aFile.delete()

        var muxer: MediaMuxer? = null
        var trackIndex = -1
        var started = false
        val info = MediaCodec.BufferInfo()
        return try {
            val summary = BufferedInputStream(FileInputStream(partFile), 16_384).use { input ->
                AdtsParser.streamFrames(input) { _, header, payload, ptsUs ->
                    if (muxer == null) {
                        val format = MediaFormat.createAudioFormat(
                            MediaFormat.MIMETYPE_AUDIO_AAC,
                            header.sampleRate,
                            header.channelConfig,
                        ).apply {
                            setInteger(MediaFormat.KEY_AAC_PROFILE, header.profileObjectType)
                            setInteger(MediaFormat.KEY_BIT_RATE, AdtsParser.BIT_RATE)
                            setByteBuffer(
                                "csd-0",
                                ByteBuffer.wrap(
                                    AdtsParser.buildAudioSpecificConfig(
                                        sampleRateIndex = header.sampleRateIndex,
                                        channelConfig = header.channelConfig,
                                        profileObjectType = header.profileObjectType,
                                    ),
                                ),
                            )
                        }
                        val created = MediaMuxer(tmpM4aFile.absolutePath, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
                        muxer = created
                        trackIndex = created.addTrack(format)
                        created.start()
                        started = true
                    }
                    info.offset = 0
                    info.size = payload.size
                    info.presentationTimeUs = ptsUs
                    info.flags = MediaCodec.BUFFER_FLAG_KEY_FRAME
                    muxer?.writeSampleData(trackIndex, ByteBuffer.wrap(payload), info)
                }
            }
            if (started) {
                muxer?.stop()
                started = false
            }
            if (summary.frameCount > 0L && summary.durationMs > 0L && tmpM4aFile.isFile && tmpM4aFile.length() > 0L) {
                summary.durationMs
            } else {
                tmpM4aFile.delete()
                null
            }
        } catch (_: Exception) {
            tmpM4aFile.delete()
            null
        } finally {
            if (started) {
                try {
                    muxer?.stop()
                } catch (_: Exception) {
                }
            }
            try {
                muxer?.release()
            } catch (_: Exception) {
            }
        }
    }

    internal fun moveAtomically(source: File, target: File) {
        try {
            Files.move(source.toPath(), target.toPath(), StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING)
        } catch (_: AtomicMoveNotSupportedException) {
            Files.move(source.toPath(), target.toPath(), StandardCopyOption.REPLACE_EXISTING)
        }
    }
}

/**
 * Non-blocking local raw audio recorder for Android (docs/SESSIONS.md #88):
 * - Consumes 16 kHz mono PCM16 chunks via a bounded [ArrayBlockingQueue] (`offer` never blocks
 *   real-time capture or cloud translation; overflow drops only local recording frames).
 * - Encodes on a dedicated background thread via native `MediaCodec` (AAC-LC, 16 kHz, mono, 48 kbps)
 *   and writes self-delimiting 7-byte ADTS frames to `seg-<index>.aac.part` with periodic flush for
 *   crash resilience.
 * - On stop, drains the encoder, remuxes ADTS losslessly into `seg-<index>.m4a.tmp`, atomically
 *   renames to `seg-<index>.m4a`, and deletes `seg-<index>.aac.part`.
 * - Monitors free storage (< 100 MB) and isolates encoder/I/O errors so live translation never stops.
 */
class RawAudioRecorder(
    val sessionId: String,
    val segmentIndex: Int,
    private val partFile: File,
    private val tmpM4aFile: File,
    private val finalM4aFile: File,
    private val relativePath: String,
    private val onDegraded: (DegradeReason, SegmentAudio?) -> Unit,
) {
    enum class DegradeReason {
        LOW_STORAGE,
        ENCODER_OR_IO_ERROR,
    }

    private val queue = ArrayBlockingQueue<ByteArray>(QUEUE_CAPACITY)
    @Volatile private var accepting = false
    private val stopRequested = AtomicBoolean(false)
    private val finishLock = Any()
    private var workerDone = false
    private var finalResult: SegmentAudio? = null
    private var finishCallback: ((SegmentAudio?) -> Unit)? = null

    /** Disk checks and codec configuration must not delay opening the microphone. */
    fun start() {
        accepting = true
        Thread({
            val parent = partFile.parentFile
            val codec = try {
                if (!hasEnoughStorage(parent ?: partFile)) {
                    workerFinished(null, DegradeReason.LOW_STORAGE)
                    return@Thread
                }
                // A previous stop may be waiting for a retry after low storage. Never truncate it.
                if (parent == null || Files.isSymbolicLink(parent.toPath()) ||
                    parent.parentFile?.let { Files.isSymbolicLink(it.toPath()) } != false ||
                    (!parent.isDirectory && !parent.mkdirs() && !parent.isDirectory) ||
                    partFile.exists() || finalM4aFile.exists() || Files.isSymbolicLink(partFile.toPath()) ||
                    Files.isSymbolicLink(tmpM4aFile.toPath())
                ) {
                    workerFinished(null, DegradeReason.ENCODER_OR_IO_ERROR)
                    return@Thread
                }
                createAacEncoder()
            } catch (_: Exception) {
                workerFinished(null, DegradeReason.ENCODER_OR_IO_ERROR)
                return@Thread
            }
            encodeLoop(codec)
        }, "raw-audio-encoder").start()
    }

    /** Strictly non-blocking tap called from the audio capture thread. */
    fun offer(pcm: ByteArray) {
        if (!accepting || pcm.isEmpty()) return
        // Bounded queue: drop only local recording frames if disk/encoder stalls.
        queue.offer(pcm)
    }

    /**
     * Requests graceful drain and mux on the encoder thread. [onComplete] is guaranteed to run
     * exactly once with the finalized [SegmentAudio] (or null if no valid audio was recorded).
     */
    fun finishAsync(onComplete: (SegmentAudio?) -> Unit) {
        accepting = false
        stopRequested.set(true)
        val immediate: Pair<Boolean, SegmentAudio?> = synchronized(finishLock) {
            if (workerDone) {
                true to finalResult
            } else {
                finishCallback = onComplete
                false to null
            }
        }
        if (immediate.first) {
            onComplete(immediate.second)
        }
    }

    private fun createAacEncoder(): MediaCodec {
        val format = MediaFormat.createAudioFormat(
            MediaFormat.MIMETYPE_AUDIO_AAC,
            AdtsParser.SAMPLE_RATE,
            AdtsParser.CHANNEL_CONFIG_MONO,
        ).apply {
            setInteger(MediaFormat.KEY_AAC_PROFILE, MediaCodecInfo.CodecProfileLevel.AACObjectLC)
            setInteger(MediaFormat.KEY_BIT_RATE, AdtsParser.BIT_RATE)
            setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, 16_384)
        }
        val codec = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_AUDIO_AAC)
        try {
            codec.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            codec.start()
        } catch (e: Exception) {
            try {
                codec.release()
            } catch (_: Exception) {
            }
            throw e
        }
        return codec
    }

    private fun encodeLoop(codec: MediaCodec) {
        var degradeReason: DegradeReason? = null
        var totalInputSamples = 0L
        val bufferInfo = MediaCodec.BufferInfo()
        var fos: FileOutputStream? = null
        var out: BufferedOutputStream? = null
        var lastFlushAt = SystemClock.elapsedRealtime()
        var lastStorageCheckAt = lastFlushAt

        try {
            fos = FileOutputStream(partFile)
            out = BufferedOutputStream(fos, 8_192)

            while (!stopRequested.get() || queue.isNotEmpty()) {
                val pcm = queue.poll(50, TimeUnit.MILLISECONDS)
                if (pcm != null) {
                    var offset = 0
                    val inputDeadline = SystemClock.elapsedRealtime() + 2_500L
                    while (offset < pcm.size) {
                        // A wedged codec must not leave the controller permanently finalizing.
                        if (SystemClock.elapsedRealtime() >= inputDeadline) throw IllegalStateException("AAC input timeout")
                        val inIndex = codec.dequeueInputBuffer(10_000L)
                        if (inIndex >= 0) {
                            val inputBuffer = codec.getInputBuffer(inIndex)
                            if (inputBuffer != null) {
                                inputBuffer.clear()
                                val toWrite = minOf(inputBuffer.remaining(), pcm.size - offset)
                                inputBuffer.put(pcm, offset, toWrite)
                                val ptsUs = totalInputSamples * 1_000_000L / AdtsParser.SAMPLE_RATE.toLong()
                                codec.queueInputBuffer(inIndex, 0, toWrite, ptsUs, 0)
                                offset += toWrite
                                totalInputSamples += (toWrite / 2).toLong()
                            } else {
                                break
                            }
                        } else {
                            drainOutput(codec, bufferInfo, out, waitForEos = false)
                        }
                    }
                    drainOutput(codec, bufferInfo, out, waitForEos = false)
                } else {
                    drainOutput(codec, bufferInfo, out, waitForEos = false)
                }

                val now = SystemClock.elapsedRealtime()
                if (now - lastFlushAt >= FLUSH_INTERVAL_MS) {
                    out.flush()
                    lastFlushAt = now
                }
                if (!stopRequested.get() && now - lastStorageCheckAt >= STORAGE_CHECK_INTERVAL_MS) {
                    lastStorageCheckAt = now
                    if (!hasEnoughStorage(partFile.parentFile ?: partFile)) {
                        degradeReason = DegradeReason.LOW_STORAGE
                        accepting = false
                        queue.clear()
                        break
                    }
                }
            }

            // Signal EOS and drain remaining AAC frames.
            if (totalInputSamples > 0L) {
                val eosPtsUs = totalInputSamples * 1_000_000L / AdtsParser.SAMPLE_RATE.toLong()
                var eosQueued = false
                val eosDeadline = SystemClock.elapsedRealtime() + 500L
                while (!eosQueued && SystemClock.elapsedRealtime() < eosDeadline) {
                    val inIndex = codec.dequeueInputBuffer(10_000L)
                    if (inIndex >= 0) {
                        codec.queueInputBuffer(inIndex, 0, 0, eosPtsUs, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                        eosQueued = true
                    } else {
                        drainOutput(codec, bufferInfo, out, waitForEos = false)
                    }
                }
                drainOutput(codec, bufferInfo, out, waitForEos = eosQueued)
            }
            out.flush()
            try {
                fos.fd.sync()
            } catch (_: Exception) {
            }
        } catch (_: Throwable) {
            if (degradeReason == null) degradeReason = DegradeReason.ENCODER_OR_IO_ERROR
            accepting = false
            queue.clear()
        } finally {
            try {
                out?.close()
            } catch (_: Exception) {
            }
            try {
                fos?.close()
            } catch (_: Exception) {
            }
            try {
                codec.stop()
            } catch (_: Exception) {
            }
            try {
                codec.release()
            } catch (_: Exception) {
            }
        }

        val result = try {
            finalizeMux(degradeReason)
        } catch (_: Exception) {
            null
        }
        if (result == null && totalInputSamples > 0L && degradeReason == null) {
            degradeReason = DegradeReason.ENCODER_OR_IO_ERROR
        }
        workerFinished(result, degradeReason)
    }

    private fun workerFinished(result: SegmentAudio?, degradeReason: DegradeReason?) {
        accepting = false
        queue.clear()

        val callback: ((SegmentAudio?) -> Unit)? = synchronized(finishLock) {
            finalResult = result
            workerDone = true
            val cb = finishCallback
            finishCallback = null
            cb
        }
        if (degradeReason != null) {
            onDegraded(degradeReason, if (callback == null) result else null)
        }
        callback?.invoke(result)
    }

    private fun drainOutput(
        codec: MediaCodec,
        info: MediaCodec.BufferInfo,
        out: BufferedOutputStream,
        waitForEos: Boolean,
    ) {
        val deadline = SystemClock.elapsedRealtime() + 2_500L
        while (true) {
            val timeoutUs = if (waitForEos) 10_000L else 0L
            val outIndex = codec.dequeueOutputBuffer(info, timeoutUs)
            when {
                outIndex == MediaCodec.INFO_TRY_AGAIN_LATER -> {
                    if (!waitForEos || SystemClock.elapsedRealtime() >= deadline) break
                }
                outIndex == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> Unit
                outIndex >= 0 -> {
                    val isConfig = (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG) != 0
                    val isEos = (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0
                    if (!isConfig && info.size > 0) {
                        val outputBuffer = codec.getOutputBuffer(outIndex)
                        if (outputBuffer != null) {
                            outputBuffer.position(info.offset)
                            outputBuffer.limit(info.offset + info.size)
                            val payload = ByteArray(info.size)
                            outputBuffer.get(payload)
                            out.write(AdtsParser.buildAdtsHeader(payload.size))
                            out.write(payload)
                        }
                    }
                    codec.releaseOutputBuffer(outIndex, false)
                    if (isEos) break
                }
                else -> break
            }
        }
    }

    private fun finalizeMux(degradeReason: DegradeReason?): SegmentAudio? {
        if (!partFile.isFile || partFile.length() < AdtsParser.ADTS_HEADER_SIZE) {
            partFile.delete()
            tmpM4aFile.delete()
            return null
        }
        // If degraded due to low storage, only attempt mux when enough headroom exists for the muxed copy.
        if (degradeReason == DegradeReason.LOW_STORAGE) {
            val free = availableStorageBytes(partFile.parentFile ?: partFile)
            if (free < partFile.length() + 2L * 1024L * 1024L) {
                tmpM4aFile.delete()
                return null
            }
        }
        val durationMs = RawAudioMuxer.muxAdtsToM4a(partFile, tmpM4aFile)
        if (durationMs != null && durationMs > 0L && tmpM4aFile.isFile && tmpM4aFile.length() > 0L) {
            return try {
                RawAudioMuxer.moveAtomically(tmpM4aFile, finalM4aFile)
                partFile.delete()
                SegmentAudio(
                    relativePath = relativePath,
                    durationMs = durationMs,
                    mime = SessionRecord.AUDIO_MIME_MP4,
                )
            } catch (_: Exception) {
                tmpM4aFile.delete()
                null
            }
        }
        tmpM4aFile.delete()
        return null
    }

    companion object {
        const val MIN_FREE_STORAGE_BYTES = 100L * 1024L * 1024L
        private const val QUEUE_CAPACITY = 80
        private const val FLUSH_INTERVAL_MS = 1_000L
        private const val STORAGE_CHECK_INTERVAL_MS = 10_000L

        fun availableStorageBytes(directory: File): Long {
            var current: File? = directory
            while (current != null && !current.exists()) {
                current = current.parentFile
            }
            val target = current ?: return 0L
            return try {
                StatFs(target.absolutePath).availableBytes
            } catch (_: Exception) {
                0L
            }
        }

        fun hasEnoughStorage(directory: File): Boolean =
            availableStorageBytes(directory) >= MIN_FREE_STORAGE_BYTES
    }
}
