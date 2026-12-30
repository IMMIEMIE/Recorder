package com.localrecorder.live

/** Input and output IDs stay separate until the service links them. */
sealed interface LiveSessionEvent {
    val eventID: String?
    data class Link(val source: String, val output: String, override val eventID: String?) : LiveSessionEvent
    data class SpeechStart(val source: String, val milliseconds: Int, override val eventID: String?) : LiveSessionEvent
    data class SpeechEnd(
        val milliseconds: Int, override val eventID: String?, val source: String? = null,
        /** The provider abandoned this turn and will never send final text. */
        val discarded: Boolean = false,
    ) : LiveSessionEvent
    /**
     * Non-final text is a delta appended to the item, unless [replace]: then it is the item's whole current text
     * (Soniox rewrites its non-final tokens on every response). Final text is always the whole text.
     */
    data class Text(val item: String, val value: String, val source: Boolean, val final: Boolean,
                    override val eventID: String?, val replace: Boolean = false) : LiveSessionEvent
    /**
     * Null samples on a non-final packet indicate a malformed audio payload; [incomplete] on a final
     * packet indicates truncated framing at turn end (e.g. leftover bytes in a Float32 PCM stream).
     * [discarded] drops pending sound when a provider interrupts before finalizing the turn.
     * Subtitles can continue in all cases.
     */
    data class Audio(val item: String?, val samples: ByteArray?, val final: Boolean,
                     override val eventID: String?, val incomplete: Boolean = false, val discarded: Boolean = false) : LiveSessionEvent
}
