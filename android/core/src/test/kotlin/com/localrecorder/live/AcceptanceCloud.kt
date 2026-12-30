package com.localrecorder.live

import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.File
import java.util.concurrent.CountDownLatch
import java.util.concurrent.ScheduledThreadPoolExecutor
import java.util.concurrent.TimeUnit
import kotlin.math.max

/** A real, time-bounded session with the production app's built-in service profiles.
 * Only the Python parent reads this process-private result. No text goes into artifacts. */
internal class AcceptanceCloud(private val request: JSONObject) : SessionPlatform {
    private val profile = when (request.getString("provider")) {
        "qwen" -> LiveServiceProfile.qwenDefault()
        "soniox" -> LiveServiceProfile.sonioxDefault()
        else -> error("unsupported provider")
    }
    private val dialogue = request.getString("mode") == "dialogue"
    private val lanes = if (dialogue) 2 else 1
    // Keep accepting late output until the 15 s observation tail has elapsed.
    private val pcm = readWav(File(request.getString("wav"))).also {
        require(it.size == 60000 * BYTES_PER_MS)
    } + ByteArray(15000 * BYTES_PER_MS)
    private val loop = ScheduledThreadPoolExecutor(1)
    private val ended = CountDownLatch(1)
    private var capture: ((ByteArray) -> Unit)? = null
    private var opened = 0
    private var ready = 0
    private var offset = 0
    private var error = ""
    private var origin = 0L
    private var maxPending = 0
    private val sources = mutableMapOf<String, Long>()
    private val finals = mutableMapOf<String, Long>()
    private val clips = mutableListOf<Clip>()
    private class Clip(val samples: ByteArray, val lane: Int, val at: Long, val start: () -> Int?) {
        var playback: Long? = null
        var done = false
        var stopped = false
    }
    private val session = ConversationSession(this, { _, _, _, done -> done(emptyMap()) }, onChange = { snapshot ->
        for (row in snapshot.rows) {
            if (row.source.isNotBlank()) sources.putIfAbsent(row.key, now())
            if (row.translationDone && row.translation.isNotBlank()) finals.putIfAbsent(row.key, now())
        }
        if (snapshot.state == SessionState.IDLE) ended.countDown()
    })
    private val pending = session.javaClass.methods.firstOrNull { it.name.startsWith("getPendingDialogueSpeechCount") }
    private fun now() = elapsedMs() - origin
    override fun sessionActive(active: Boolean) {}
    override fun post(block: () -> Unit) = loop.execute(block)
    override fun schedule(delayMs: Long, block: () -> Unit): Cancellable {
        val future = loop.schedule(block, delayMs, TimeUnit.MILLISECONDS)
        return Cancellable { future.cancel(false) }
    }
    override fun startCapture(onChunk: (ByteArray) -> Unit, onError: (String) -> Unit) { capture = onChunk }
    override fun stopCapture() { capture = null }

    private fun frame() {
        if (offset == pcm.size) {
            session.stop()
            return
        }
        capture?.invoke(pcm.copyOfRange(offset, offset + 3200)) ?: return
        offset += 3200
        schedule(100, ::frame)
    }

    override fun transport(configuration: LiveTranslateConfig, listener: LiveTransport.Listener): LiveTransport {
        if (opened >= lanes) throw LiveTranslateException("connection budget exhausted")
        val lane = opened++
        val tap = object : LiveTransport.Listener by listener {
            private val starts = mutableMapOf<String, Int>()
            private val links = mutableMapOf<String, String>()
            private val audio = mutableMapOf<String, ByteArrayOutputStream>()
            override fun onReady() {
                listener.onReady()
                if (++ready == lanes) {
                    origin = elapsedMs()
                    schedule(100, ::frame)
                }
            }
            override fun onEvent(event: LiveSessionEvent) {
                when (event) {
                    is LiveSessionEvent.SpeechStart -> starts[event.source] = event.milliseconds
                    is LiveSessionEvent.Link -> links[event.output] = event.source
                    is LiveSessionEvent.Audio -> event.item?.let { id ->
                        event.samples?.let { audio.getOrPut(id, ::ByteArrayOutputStream).write(it) }
                        if (event.final || event.discarded) {
                            val data = audio.remove(id)?.toByteArray()
                            if (!event.discarded && data != null) {
                                clips.add(Clip(data, lane, now()) { starts[links[id]] })
                            }
                        }
                    }
                    else -> Unit
                }
                listener.onEvent(event)
                maxPending = max(maxPending, pending?.invoke(session) as? Int ?: 0)
            }
            override fun onEnd(error: String?, recoverable: Boolean, cause: EndCause) {
                if (error != null || offset != pcm.size) {
                    this@AcceptanceCloud.error = if (cause.kind == EndCause.Kind.RATE_LIMITED) "rate_limited" else "interrupted"
                    ended.countDown()
                }
                listener.onEnd(error, recoverable, cause)
            }
        }
        return if (profile.isSoniox) SonioxLiveClient(tap, loop) else LiveTranslateClient(tap, loop)
    }

    override fun speech() = object : SpeechOutput {
        private var tail = 0L
        private val queued = mutableListOf<Clip>()
        override val microphoneMayHearPlayback = false
        override fun start(volume: Float) {}
        override fun append(pcm: ByteArray): Boolean {
            val clip = clips.firstOrNull { it.playback == null && it.samples.contentEquals(pcm) }
            tail = max(tail, now())
            clip?.let { it.playback = tail; queued.add(it) }
            tail += pcm.size.toLong() * 1000 / (LiveTranslateConfig.OUTPUT_SAMPLE_RATE * 2)
            schedule(max(0, tail - now())) { if (clip?.stopped == false) clip.done = true }
            return true
        }
        override fun finish(done: () -> Unit) { schedule(max(0, tail - now())) { done(); if (!dialogue) ended.countDown() } }
        override fun stop() { queued.filterNot { it.done }.forEach { it.stopped = true } }
    }

    fun run(): JSONObject {
        require(request.getBoolean("approved"))
        val key = System.getenv("LIVETRANSLATE_API_KEY")?.takeIf(String::isNotBlank) ?: error("missing key")
        try {
            loop.submit {
                session.configure(dialogue, "zh", "en", "zh")
                val config = LiveTranslateConfig(catalog = LiveServiceCatalog(profile), language = "zh",
                    audioOutput = profile.supportsSpeechOutput, playbackTiming = PlaybackTiming.AFTER_FINAL)
                session.start(config, key, autoReconnect = false)
            }.get(5, TimeUnit.SECONDS)
            val closed = ended.await(100, TimeUnit.SECONDS)
            return loop.submit<JSONObject> {
                val result = JSONObject().put("model", profile.modelID)
                if (!closed || offset != pcm.size || error.isNotEmpty() || session.snapshot.error.isNotEmpty()) {
                    return@submit result.put("error", error.ifEmpty { if (closed) "interrupted" else "timeout" })
                }
                val rows = JSONArray()
                session.snapshot.rows.filter { it.marker.isEmpty() }.forEach { row ->
                    rows.put(JSONObject().put("at", row.audioStartMs?.minus(origin))
                        .put("source", row.source).put("translation", row.translation)
                        .put("first", sources[row.key]).put("final", finals[row.key]))
                }
                val audio = JSONArray()
                for (clip in clips) {
                    audio.put(JSONObject().put("at", clip.start()).put("lane", clip.lane)
                        .put("audio", clip.at).put("play", clip.playback?.takeIf { it <= now() })
                        .put("interrupted", clip.stopped))
                }
                result.put("rows", rows).put("clips", audio).put("peak", if (pending != null && dialogue) maxPending else null)
            }.get(5, TimeUnit.SECONDS)
        } finally {
            loop.submit { session.stop(); session.stopPlayback() }.get(5, TimeUnit.SECONDS)
            loop.shutdownNow()
        }
    }
}
