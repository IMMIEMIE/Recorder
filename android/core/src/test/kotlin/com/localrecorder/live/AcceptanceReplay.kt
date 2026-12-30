package com.localrecorder.live

import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.util.PriorityQueue

/** Test adapters supply only a clock, transport and PCM sink. The production session
 * still owns lane alignment, language decisions, queueing, timeouts and the microphone. */
private class Replay(private val plan: JSONObject) : SessionPlatform {
    private data class Timer(val at: Long, val order: Int, val task: () -> Unit)
    private val timers = PriorityQueue(compareBy<Timer>({ it.at }, { it.order }))
    private var sequence = 0
    private var now = 0L
    private var mic: ((ByteArray) -> Unit)? = null
    private val trace = JSONArray()
    private val sockets = mutableListOf<Socket>()
    private val session = ConversationSession(this, { _, _, _, done -> done(emptyMap()) }, onChange = {})
    private var failWrite = false
    private var hang = false
    private var speaker = false
    private var draftKey: String? = null
    private var slow = false
    private var firstAfterRecovery = -1L
    private var peak = 0
    private val pending = session.javaClass.methods.firstOrNull { it.name.startsWith("getPendingDialogueSpeechCount") }
    private val settled = SubtitleRow::class.java.methods.firstOrNull { it.name == "getDialogueSettled" }

    private fun log(event: String, id: Int = 0) {
        trace.put(JSONArray(listOf(now, event, id)))
    }

    private inner class Socket(val listener: LiveTransport.Listener) : LiveTransport {
        var sent = 0
        var closed = false
        var silent = false
        override fun connect(configuration: LiveTranslateConfig, key: String) {
            schedule(0) { if (!closed) listener.onReady() }
        }
        override fun append(pcm: ByteArray): AppendResult {
            sent += pcm.size
            silent = pcm.all { it == 0.toByte() }
            if (firstAfterRecovery == 0L) firstAfterRecovery = now
            return AppendResult.SENT
        }
        override val queuedAudioBytes get() = if (slow) 64_000 else 0
        override fun finish() { schedule(0) { listener.onEnd(null, false) } }
        override fun cancel() { closed = true }
    }

    override fun transport(configuration: LiveTranslateConfig, listener: LiveTransport.Listener): LiveTransport =
        Socket(listener).also(sockets::add)
    override fun post(block: () -> Unit) { schedule(0, block) }
    override fun schedule(delayMs: Long, block: () -> Unit): Cancellable {
        val timer = Timer(now + delayMs, sequence++, block)
        timers.add(timer)
        return Cancellable { timers.remove(timer) }
    }
    override fun startCapture(onChunk: (ByteArray) -> Unit, onError: (String) -> Unit) { mic = onChunk }
    override fun stopCapture() { mic = null }
    override fun sessionActive(active: Boolean) {}
    override fun elapsedMs() = now

    override fun speech() = object : SpeechOutput {
        private var id = 0
        private var duration = 0L
        private var draining: Cancellable? = null
        override val microphoneMayHearPlayback get() = speaker
        override fun start(volume: Float) {}
        override fun append(pcm: ByteArray): Boolean {
            if (failWrite) {
                failWrite = false
                log("writeFailed", pcm.first().toInt())
                return false
            }
            id = pcm.first().toInt()
            duration += pcm.size * 1000L / (LiveTranslateConfig.OUTPUT_SAMPLE_RATE * 2)
            log("start", id)
            return true
        }
        override fun finish(done: () -> Unit) {
            if (hang) { hang = false; return }
            draining = schedule(duration) {
                log("finish", id)
                id = 0
                done()
            }
        }
        override fun stop() {
            draining?.cancel()
            if (id != 0) log("interrupt", id)
            id = 0
        }
    }

    private fun advance(limit: Long) {
        while (timers.isNotEmpty() && timers.peek().at <= limit) {
            val next = timers.remove()
            now = next.at
            next.task()
        }
        now = limit
    }

    private fun handle(event: JSONArray) {
        val op = event.getString(1)
        val n = event.getInt(2)
        val active = sockets.filterNot { it.closed }
        when (op) {
            "slow" -> slow = true
            "recover" -> { slow = false; firstAfterRecovery = 0 }
            "checkUplink" -> {
                if (firstAfterRecovery <= 0 || active.size != 2 || active.any { it.sent >= now * 32 })
                    log("uplinkFailed")
                else log("resumed", firstAfterRecovery.toInt())
            }
            "disconnect" -> active.forEach { it.listener.onEnd("mock", true) }
            "checkReconnect" -> if (sockets.size < 4 || active.size != 2 ||
                session.snapshot.state != SessionState.RECORDING) log("reconnectFailed")
            "failWrite" -> failWrite = true
            "hang" -> hang = true
            "speaker", "headphones" -> {
                speaker = op == "speaker"
                schedule(180) { if (active.any { it.silent }) log(if (speaker) "speakerSilent" else "silent", n) }
            }
            "checkDraft", "checkFinal" -> {
                val row = session.snapshot.rows.firstOrNull()
                if (session.snapshot.rows.size != 2 || row == null || row.source.isEmpty()) log("lostRow", n)
                else if (op == "checkDraft") {
                    draftKey = row.key
                    if (row.translationDone || row.sourceDone) log("falseFinal", n)
                    if (settled?.invoke(row) != true) log("waiting", n)
                } else if (!row.translationDone || row.key != draftKey) log("lateFinalFailed", n)
            }
            else -> {
                val lane = event.getInt(3)
                val emit = active[lane].listener::onEvent
                val turn = plan.getJSONArray("turns").getJSONObject(n - 1)
                val words = turn.getJSONArray("words")
                val id = "$lane-$n"
                when (op) {
                    "text", "final" -> {
                        if (op == "text") {
                            emit(LiveSessionEvent.SpeechStart(id, turn.getInt("start"), null))
                            emit(LiveSessionEvent.Link(id, "$id-out", null))
                        }
                        val final = op == "final" || !turn.optBoolean("draft")
                        emit(LiveSessionEvent.Text(id, words.getString(0), true, final, null))
                        emit(LiveSessionEvent.Text("$id-out", words.getString(lane + 1), false, final, null))
                        if (!turn.optBoolean("missingEnd")) emit(LiveSessionEvent.SpeechEnd(turn.getInt("end"), null, id))
                        if (lane == 0) log(if (final) "final" else "draft", n)
                    }
                    "clip" -> {
                        // Wrong-side audio is marked negative, never inferred from arrival order.
                        val tag = if (lane == turn.getInt("receiver")) n else -n
                        val data = ByteArray(turn.getInt("clip") * 48) { tag.toByte() }
                        log("audio", tag)
                        emit(LiveSessionEvent.Audio("$id-out", data, false, "$id-bytes"))
                        emit(LiveSessionEvent.Audio("$id-out", null, true, "$id-end"))
                    }
                    else -> error("invalid fixture operation")
                }
            }
        }
    }

    fun run(): JSONObject {
        session.configure(true, "zh", "en", "en")
        session.start(LiveTranslateConfig(language = "en", audioOutput = plan.getBoolean("voice")), "mock")
        val events = plan.getJSONArray("events")
        val end = events.getJSONArray(events.length() - 1).getLong(0) + 35000
        fun frame() {
            mic?.invoke(ByteArray(3200) { 7 })
            if (now < end) schedule(100, ::frame)
        }
        schedule(100, ::frame)
        for (i in 0 until events.length()) {
            val event = events.getJSONArray(i)
            advance(event.getLong(0))
            handle(event)
            advance(now)
            peak = maxOf(peak, pending?.invoke(session) as? Int ?: 0)
        }
        advance(end)
        val rows = session.snapshot.rows.count { it.marker.isEmpty() }
        if (rows != plan.getJSONArray("turns").length()) log("rowCount", rows)
        session.stop()
        advance(end + 1000)
        return JSONObject().put("name", plan.getString("name")).put("events", trace)
            .put("peak", if (pending == null) JSONObject.NULL else peak)
    }
}

fun main() {
    val spec = JSONObject(File(System.getenv("ACCEPTANCE_INPUT")).readText())
    val out = File(System.getenv("ACCEPTANCE_OUTPUT"))
    if (spec.has("cloud")) {
        out.writeText(AcceptanceCloud(spec.getJSONObject("cloud")).run().toString())
        return
    }
    val runs = JSONArray()
    val cases = spec.getJSONArray("cases")
    for (n in 0 until cases.length()) {
        runs.put(Replay(cases.getJSONObject(n)).run())
    }
    out.writeText(runs.toString())
}
