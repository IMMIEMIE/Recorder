package com.localrecorder.shengjian

import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMuxer
import com.localrecorder.sessions.AdtsParser
import com.localrecorder.sessions.SessionRecord
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.OutputStream
import java.nio.ByteBuffer
import java.nio.file.Files
import java.util.UUID

/**
 * Lossless single-segment copy and multi-segment AAC `.m4a` merger built purely on Android's
 * native [MediaExtractor] and [MediaMuxer] (zero re-encoding, zero third-party libraries).
 */
object SessionAudioMerger {
    private const val DEFAULT_BUFFER_BYTES = 256 * 1024
    private const val DEFAULT_FRAME_DURATION_US = 64_000L // 1024 samples / 16 kHz

    /** Probes only files left without a JSON reference after an interrupted commit. */
    fun durationOfM4a(file: File): Long? {
        val extractor = MediaExtractor()
        return try {
            extractor.setDataSource(file.absolutePath)
            val index = findAudioTrack(extractor)
            if (index < 0) return 0L
            val format = extractor.getTrackFormat(index)
            if (!format.containsKey(MediaFormat.KEY_DURATION)) return null
            format.getLong(MediaFormat.KEY_DURATION) / 1_000L
        } catch (_: Exception) {
            null
        } finally {
            extractor.release()
        }
    }

    /**
     * Exports one or more `.m4a` segment files into [outputStream] (used with ACTION_CREATE_DOCUMENT).
     * Single-segment sessions stream directly; multi-segment sessions merge losslessly into a
     * temporary file under [tempDir] and copy out before deleting the temporary file.
     */
    fun exportToStream(audioFiles: List<File>, tempDir: File, outputStream: OutputStream): Boolean {
        val valid = audioFiles.filter { it.isFile && it.length() > 0L }
        if (valid.isEmpty()) return false
        if (valid.size == 1) {
            return copyFileToStream(valid[0], outputStream)
        }
        if (!tempDir.isDirectory && !tempDir.mkdirs() && !tempDir.isDirectory) return false
        val tempFile = File.createTempFile("merge-", ".m4a.tmp", tempDir)
        return try {
            if (!mergeSegmentsToFile(valid, tempFile)) return false
            copyFileToStream(tempFile, outputStream)
        } finally {
            tempFile.delete()
        }
    }

    /**
     * Prepares a named `.m4a` file under [shareDir] (`cacheDir/audio_export/`) for read-only
     * sharing via `FileProvider`. Cleans up stale prior exports first.
     */
    fun prepareShareFile(audioFiles: List<File>, shareDir: File, sessionId: String, targetFileName: String): File? {
        val valid = audioFiles.filter { it.isFile && it.length() > 0L }
        if (valid.isEmpty()) return null
        if (!SessionRecord.isValidId(sessionId)) return null
        pruneStaleExports(shareDir)

        val safeName = targetFileName.replace('/', '_').replace('\\', '_').ifBlank { "recording.m4a" }
        // The read grant for one share must never expose a later export with the same title.
        val batch = File(File(shareDir, sessionId), UUID.randomUUID().toString())
        if (!batch.mkdirs()) return null
        val outputFile = File(batch, safeName)
        val tmpFile = File.createTempFile(".share-", ".m4a.tmp", batch)
        return try {
            val ok = if (valid.size == 1) {
                FileOutputStream(tmpFile).use { out -> copyFileToStream(valid[0], out) }
            } else {
                mergeSegmentsToFile(valid, tmpFile)
            }
            if (!ok || !tmpFile.isFile || tmpFile.length() <= 0L) {
                tmpFile.delete()
                return null
            }
            RawAudioMuxer.moveAtomically(tmpFile, outputFile)
            outputFile
        } catch (_: Exception) {
            tmpFile.delete()
            null
        } finally {
            if (!outputFile.exists()) batch.delete()
        }
    }

    /** Removes stale exported/merged `.m4a` files in `cacheDir/audio_export/`. */
    fun pruneStaleExports(shareDir: File, maxAgeMs: Long = 30L * 60L * 1_000L) {
        cleanCache(shareDir, System.currentTimeMillis() - maxAgeMs)
    }

    fun clearExportCache(shareDir: File) {
        cleanCache(shareDir, Long.MAX_VALUE)
        if (!Files.notExists(shareDir.toPath())) throw java.io.IOException("Cannot clear audio export cache")
    }

    private fun cleanCache(file: File, cutoff: Long) {
        if (Files.isSymbolicLink(file.toPath())) {
            file.delete()
        } else if (file.isDirectory) {
            file.listFiles()?.forEach { cleanCache(it, cutoff) }
            file.delete() // succeeds only if empty
        } else if (file.name.endsWith(".tmp") || file.lastModified() < cutoff) {
            file.delete()
        }
    }

    internal fun mergeSegmentsToFile(files: List<File>, outputFile: File): Boolean {
        if (files.isEmpty()) return false
        var muxer: MediaMuxer? = null
        var muxerTrack = -1
        var started = false
        var basePtsUs = 0L
        var lastWrittenPtsUs = -1L
        val info = MediaCodec.BufferInfo()
        var buffer = ByteBuffer.allocate(DEFAULT_BUFFER_BYTES)

        return try {
            for (file in files) {
                val extractor = MediaExtractor()
                try {
                    extractor.setDataSource(file.absolutePath)
                    val trackIdx = findAudioTrack(extractor)
                    if (trackIdx < 0) return false
                    val format = extractor.getTrackFormat(trackIdx)
                    val maxInputSize = if (format.containsKey(MediaFormat.KEY_MAX_INPUT_SIZE)) {
                        format.getInteger(MediaFormat.KEY_MAX_INPUT_SIZE)
                    } else 0
                    if (maxInputSize > buffer.capacity()) {
                        buffer = ByteBuffer.allocate(maxInputSize)
                    }
                    val sampleRate = if (format.containsKey(MediaFormat.KEY_SAMPLE_RATE)) {
                        format.getInteger(MediaFormat.KEY_SAMPLE_RATE).takeIf { it > 0 } ?: AdtsParser.SAMPLE_RATE
                    } else AdtsParser.SAMPLE_RATE
                    val frameDurationUs = AdtsParser.SAMPLES_PER_AAC_FRAME.toLong() * 1_000_000L / sampleRate.toLong()

                    if (muxer == null) {
                        val created = MediaMuxer(outputFile.absolutePath, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
                        muxer = created
                        muxerTrack = created.addTrack(format)
                        created.start()
                        started = true
                    }

                    extractor.selectTrack(trackIdx)
                    var segmentFirstPtsUs = -1L
                    var segmentMaxRelPtsUs = 0L
                    var wroteInSegment = false

                    while (true) {
                        buffer.clear()
                        val sampleSize = extractor.readSampleData(buffer, 0)
                        if (sampleSize < 0) break
                        val rawPtsUs = extractor.sampleTime.coerceAtLeast(0L)
                        if (segmentFirstPtsUs < 0L) segmentFirstPtsUs = rawPtsUs
                        val relPtsUs = (rawPtsUs - segmentFirstPtsUs).coerceAtLeast(0L)
                        var outPtsUs = basePtsUs + relPtsUs
                        if (outPtsUs <= lastWrittenPtsUs) {
                            outPtsUs = lastWrittenPtsUs + 1L
                        }
                        info.offset = 0
                        info.size = sampleSize
                        info.presentationTimeUs = outPtsUs
                        info.flags = if ((extractor.sampleFlags and MediaExtractor.SAMPLE_FLAG_SYNC) != 0) {
                            MediaCodec.BUFFER_FLAG_KEY_FRAME
                        } else 0
                        muxer?.writeSampleData(muxerTrack, buffer, info)
                        lastWrittenPtsUs = outPtsUs
                        if (relPtsUs > segmentMaxRelPtsUs) segmentMaxRelPtsUs = relPtsUs
                        wroteInSegment = true
                        if (!extractor.advance()) break
                    }

                    if (!wroteInSegment) return false
                    val stepUs = frameDurationUs.coerceAtLeast(DEFAULT_FRAME_DURATION_US / 4L)
                    basePtsUs = maxOf(basePtsUs + segmentMaxRelPtsUs + stepUs, lastWrittenPtsUs + stepUs)
                } finally {
                    try {
                        extractor.release()
                    } catch (_: Exception) {
                    }
                }
            }
            if (started) {
                muxer?.stop()
                started = false
            }
            lastWrittenPtsUs >= 0L && outputFile.isFile && outputFile.length() > 0L
        } catch (_: Exception) {
            outputFile.delete()
            false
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

    private fun findAudioTrack(extractor: MediaExtractor): Int {
        for (i in 0 until extractor.trackCount) {
            val mime = extractor.getTrackFormat(i).getString(MediaFormat.KEY_MIME)
            if (mime != null && mime.startsWith("audio/")) return i
        }
        return -1
    }

    private fun copyFileToStream(source: File, outputStream: OutputStream): Boolean = try {
        FileInputStream(source).use { input ->
            val buf = ByteArray(16_384)
            while (true) {
                val n = input.read(buf)
                if (n < 0) break
                outputStream.write(buf, 0, n)
            }
            outputStream.flush()
        }
        true
    } catch (_: Exception) {
        false
    }
}
