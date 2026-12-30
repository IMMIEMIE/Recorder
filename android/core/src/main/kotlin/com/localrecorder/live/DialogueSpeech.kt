package com.localrecorder.live

import java.io.ByteArrayOutputStream

/** Shared with the transcript so a late end marker can correct a clip already in the queue. */
internal class DialogueSpeechTurn(private val start: Long, private val sequence: Int) : Comparable<DialogueSpeechTurn> {
    var end: Long? = null
    var firstFinal: Long? = null
    var nextStart: Long? = null
    var discarded = false

    override fun compareTo(other: DialogueSpeechTurn) = compareValuesBy(this, other, { it.start }, { it.sequence })

    // The 5,000 ms boundary itself is playable. Unfinished long speech has no expiry.
    val expiresAt: Long? get() {
        val endAt = end ?: minOf(nextStart ?: Long.MAX_VALUE, firstFinal ?: Long.MAX_VALUE)
        return if (endAt == Long.MAX_VALUE) null else endAt + 5_001
    }

    fun stale(now: Long) = discarded || expiresAt?.let { it <= now } == true
}

/** Cloud audio can arrive before the source/output link or the language decision. Quarantine it
 * per socket and per output item until the intended receiver is known. */
internal class DialogueSpeechInbox {
    private class Item {
        var sourceKey: String? = null
        val audio = ByteArrayOutputStream()
        var done = false
    }
    private val decoder = LiveTranslateAudioDecoder()
    private val items = LinkedHashMap<String, Item>()
    private val released = RecentIds()
    private var size = 0

    private fun item(id: String): Item {
        if (id !in items && items.size >= LiveSession.MAX_ACTIVE_ROWS) discard(items.keys.first())
        return items.getOrPut(id, ::Item)
    }

    fun link(id: String, sourceKey: String) {
        if (id !in released) item(id).sourceKey = sourceKey
    }

    fun audio(event: LiveSessionEvent.Audio): String? {
        val id = event.item ?: return null
        if (id in released) return null
        val pcm = try {
            decoder.consume(event)
        } catch (error: LiveTranslateException) {
            discard(id)
            throw error
        }
        if (event.discarded) return discard(id)
        val item = item(id)
        if (pcm != null) {
            // Never release the suffix of an evicted or oversized sentence.
            while (size + pcm.size > MAX_PENDING_SPEECH_BYTES) {
                val oldest = items.keys.first()
                discard(oldest)
                if (oldest == id) return null
            }
            item.audio.write(pcm)
            size += pcm.size
        }
        if (event.final) item.done = true
        return null
    }

    fun clear() {
        items.keys.forEach { released.add(it) }
        items.clear()
        size = 0
    }

    private fun discard(id: String): String? {
        released.add(id)
        val removed = items.remove(id) ?: return null
        size -= removed.audio.size()
        return removed.sourceKey
    }

    fun release(decision: (String) -> Boolean?, play: (String, ByteArray) -> Unit) {
        val iterator = items.iterator()
        while (iterator.hasNext()) {
            val (id, item) = iterator.next()
            val key = item.sourceKey ?: continue
            val wanted = decision(key) ?: continue
            if (wanted && !item.done) continue
            iterator.remove()
            size -= item.audio.size()
            if (released.add(id) && wanted && item.audio.size() > 0) play(key, item.audio.toByteArray())
        }
    }
}

/** Only one hardware player owns the output at once. finish() acknowledges the final *played*
 * sample before capture is unmuted on loudspeaker; headphones can continue full duplex. */
internal class DialogueSpeaker(
    private val platform: SessionPlatform,
    private val shouldGate: () -> Boolean,
    private val report: (LiveMessage) -> Unit,
    private val changed: () -> Unit,
) {
    private class Clip(val turn: DialogueSpeechTurn, val audio: ByteArray)
    private val queue = mutableListOf<Clip>()
    private var started: DialogueSpeechTurn? = null
    private var watchdog: Cancellable? = null
    @Volatile private var current: SpeechOutput? = null
    private var volume = 0.8f
    @Volatile private var gateFallback = false
    val gate: Boolean get() = current?.let { it.microphoneMayHearPlayback ?: gateFallback } ?: false
    val playing get() = current != null
    val pendingCount get() = queue.size
    val nextExpiry get() = queue.mapNotNull { it.turn.expiresAt }.minOrNull()

    fun setVolume(value: Float) {
        volume = value
        current?.setVolume(value)
    }

    fun stale(turn: DialogueSpeechTurn) = turn.stale(platform.elapsedMs()) || started?.let { turn <= it } == true

    fun enqueue(turn: DialogueSpeechTurn, audio: ByteArray, volume: Float) {
        if (stale(turn) || queue.any { it.turn === turn }) return
        this.volume = volume
        queue.add(Clip(turn, audio))
        queue.sortBy { it.turn }
    }

    /** Reconcile both lanes before starting any clip. A later-ready old turn cannot overtake a newer one. */
    fun drain() {
        queue.removeAll { stale(it.turn) }
        if (current == null && queue.isNotEmpty()) {
            val clip = queue.removeAt(0)
            started = clip.turn
            start(clip.audio)
        }
        while (queue.size > 2 || queue.sumOf { it.audio.size } > MAX_PENDING_SPEECH_BYTES) {
            queue.removeAt(0).turn.discarded = true
        }
    }

    private fun start(pcm: ByteArray) {
        try {
            val player = platform.speech()
            gateFallback = shouldGate()
            current = player
            player.start(volume)
            player.setWriteFailureListener { platform.post { complete(player, failed = true) } }
            if (!player.append(pcm)) throw LiveTranslateException(LiveMessage.DialogueAudioPlayError)
            val duration = pcm.size * 1000L / (LiveTranslateConfig.OUTPUT_SAMPLE_RATE * 2)
            watchdog = platform.schedule(duration + 2_000) { complete(player, failed = true) }
            player.finish { platform.post { complete(player, failed = false) } }
        } catch (_: Exception) {
            releaseCurrent()
            report(LiveMessage.DialogueAudioPlayNotice)
        }
    }

    private fun complete(player: SpeechOutput, failed: Boolean) {
        if (current !== player) return
        releaseCurrent()
        if (failed) report(LiveMessage.DialogueAudioPlayNotice)
        changed()
    }

    private fun releaseCurrent() {
        watchdog?.cancel()
        watchdog = null
        val player = current
        current = null
        player?.stop()
    }

    fun clearWaiting() {
        queue.clear()
    }

    fun stop() {
        releaseCurrent()
        clearWaiting()
        started = null
    }
}
