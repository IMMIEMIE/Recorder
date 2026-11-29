package com.localrecorder.live

import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import okio.ByteString
import okio.ByteString.Companion.toByteString
import org.json.JSONObject
import java.util.concurrent.Executor
import java.util.concurrent.Executors
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.TimeUnit

/**
 * One Soniox real-time translation stream over WebSocket (text only, no translated speech). Single use.
 * Audio goes out as binary PCM16 frames; an empty text frame ends the stream. All transport and row state
 * lives on one serial executor; callbacks are delivered on [callbackExecutor]. Mirrors macOS `SonioxLiveSession`.
 */
class SonioxLiveClient(
    private val listener: LiveTransport.Listener,
    private val callbackExecutor: Executor,
    private val finishTimeoutMs: Long = 15_000,
    private val allowLocalhost: Boolean = false,
    private val httpClient: OkHttpClient = LiveTranslateClient.sharedHttpClient,
    private val wireObserver: ((JSONObject) -> Unit)? = null,
    private val diagnostic: (String) -> Unit = {},
) : LiveTransport {
    private val queue = Executors.newSingleThreadScheduledExecutor { r ->
        Thread(r, "soniox-live").apply { isDaemon = true }
    }

    @Volatile private var socket: WebSocket? = null
    @Volatile private var acceptingAudio = false

    private var configuration: LiveTranslateConfig? = null
    private val decoder = SonioxTokenDecoder()
    private var started = false
    private var startSent = false
    private var ready = false
    private var finishing = false
    private var closed = false
    private var httpStatus: Int? = null
    private var deadline: ScheduledFuture<*>? = null
    private var cause: LiveMessage? = null
    private var wire = WireDiagnostics()
    private var sentBytes = 0L

    // Audio is sent as raw binary frames, so OkHttp's queue size is already in PCM bytes.
    override val queuedAudioBytes: Int
        get() = (socket?.queueSize() ?: 0L).toInt()

    private fun currentAudioMs(): Int = (sentBytes / (LiveTranslateConfig.INPUT_SAMPLE_RATE * 2 / 1000)).toInt()

    override fun connect(configuration: LiveTranslateConfig, key: String) {
        if (key.isEmpty()) throw LiveTranslateException(LiveMessage.MissingApiKey)
        if (key.any { it.code !in 33..126 }) throw LiveTranslateException(LiveMessage.InvalidApiKeyFormat)
        val request = Request.Builder().url(configuration.url(allowLocalhost)).header("Authorization", "Bearer $key").build()
        runSync {
            check(!started) { "SonioxLiveClient is single use" }
            started = true
            this.configuration = configuration
            socket = httpClient.newWebSocket(request, SocketListener())
            armTimeout(20_000, LiveMessage.ConnectTimeout, recoverable = true, detail = LiveMessage.CauseConnectTimeout)
        }
    }

    override fun append(pcm: ByteArray): AppendResult {
        if (!acceptingAudio) return AppendResult.CLOSED
        return runSync {
            val current = socket
            if (!ready || finishing || closed || current == null) return@runSync AppendResult.CLOSED
            if (queuedAudioBytes + pcm.size > LiveTranslateClient.MAX_QUEUED_AUDIO_BYTES) return@runSync AppendResult.FULL
            if (current.send(pcm.toByteString())) {
                sentBytes += pcm.size
                AppendResult.SENT
            } else {
                disconnected()
                AppendResult.CLOSED
            }
        } ?: AppendResult.CLOSED
    }

    override fun finish() {
        post {
            if (!ready || closed || finishing) return@post
            finishing = true
            acceptingAudio = false
            // A connection test sends no audio; Soniox answers an empty stream with "No audio received".
            if (sentBytes == 0L) {
                end(null)
                return@post
            }
            if (socket?.send("") != true) {
                disconnected()
                return@post
            }
            armTimeout(finishTimeoutMs, LiveMessage.FinishTimeout)
        }
    }

    override fun cancel() {
        runSync { end(null, notify = false) }
    }

    private fun armTimeout(ms: Long, error: LiveMessage?, recoverable: Boolean = false, detail: LiveMessage? = null) {
        deadline?.cancel(false)
        deadline = try {
            queue.schedule({
                if (detail != null) note(detail)
                if (ready) flush()
                end(error, recoverable = recoverable)
            }, ms, TimeUnit.MILLISECONDS)
        } catch (_: RejectedExecutionException) {
            null
        }
    }

    private fun handle(text: String) {
        if (closed) return
        val json = try { JSONObject(text) } catch (_: Exception) { null }
        if (json == null) {
            end(LiveMessage.InvalidServerData)
            return
        }
        wireObserver?.let { observer -> callbackExecutor.execute { observer(json) } }

        if (json.has("error_code") || json.has("error_type")) {
            val code = if (json.has("error_code") && !json.isNull("error_code")) json.optInt("error_code", -1).takeIf { it > 0 } else null
            val type = json.optStringOrNull("error_type").orEmpty()
            diagnostic("soniox error: code=${code ?: "-"} type=$type")
            wire = wire.copy(serviceCode = listOfNotNull(code?.toString(), type.ifEmpty { null }).joinToString(":"),
                reason = json.optStringOrNull("error_message").orEmpty())
            val classified = SonioxAdapter.classifyError(code, type, json.optStringOrNull("error_message").orEmpty())
            classified.cause?.let(::note)
            end(classified.error, recoverable = classified.recoverable, kind = classified.kind)
            return
        }
        if (json.optStringOrNull("type") == "pong") {
            if (!ready && json.optInt("id", -1) == SonioxAdapter.READY_PING_ID) {
                ready = true
                acceptingAudio = true
                deadline?.cancel(false)
                deadline = null
                callbackExecutor.execute { listener.onReady() }
            }
            return
        }
        json.optJSONArray("tokens")?.let { array ->
            val tokens = (0 until array.length()).mapNotNull { array.optJSONObject(it) }
            deliver(decoder.decode(tokens, currentAudioMs()))
        }
        if (json.optBoolean("finished", false)) {
            flush()
            if (finishing) {
                end(null)
            } else {
                note(LiveMessage.CauseServerFinished)
                end(LiveMessage.SessionEndedUnexpectedly, recoverable = true)
            }
        }
    }

    private fun deliver(events: List<LiveSessionEvent>) {
        if (events.isEmpty()) return
        callbackExecutor.execute { for (event in events) listener.onEvent(event) }
    }

    private fun flush() = deliver(decoder.finishAll(currentAudioMs()))

    private fun closing(code: Int, reason: String) {
        if (closed) return
        diagnostic("soniox server closing: code=$code")
        wire = wire.copy(closeCode = code, reason = reason)
        if (code == 1000) {
            flush()
            if (finishing) {
                end(null)
            } else {
                note(LiveMessage.CauseServerFinished)
                end(LiveMessage.SessionEndedUnexpectedly, recoverable = true)
            }
            return
        }
        note(LiveMessage.CauseServerClosed(code))
        end(LiveMessage.ConnectionLost, recoverable = true)
    }

    private fun disconnected() {
        val classified = SonioxAdapter.classifyError(httpStatus, "")
        classified.cause?.let(::note)
        end(classified.error, recoverable = classified.recoverable, kind = classified.kind)
    }

    private fun note(detail: LiveMessage) {
        if (cause == null) cause = detail
    }

    private fun end(error: LiveMessage?, notify: Boolean = true, recoverable: Boolean = false, kind: EndCause.Kind = EndCause.Kind.OTHER) {
        if (closed) return
        closed = true
        ready = false
        acceptingAudio = false
        deadline?.cancel(false)
        deadline = null
        socket?.cancel()
        socket = null
        if (notify) {
            val detailMsg = cause ?: if (error != null && recoverable) LiveMessage.CauseDisconnected else null
            val ended = EndCause(kind, detailMsg?.defaultText.orEmpty(), detailMsg, error, wire)
            callbackExecutor.execute { listener.onEnd(error?.defaultText, recoverable, ended) }
        }
        queue.shutdown()
    }

    private inner class SocketListener : WebSocketListener() {
        override fun onOpen(webSocket: WebSocket, response: Response) {
            post {
                if (closed || startSent) return@post
                val config = configuration ?: return@post
                startSent = true
                if (socket?.send(SonioxAdapter.startRequest(config).toString()) != true ||
                    socket?.send(SonioxAdapter.pingRequest().toString()) != true
                ) disconnected()
            }
        }

        override fun onMessage(webSocket: WebSocket, text: String) = post { handle(text) }
        override fun onMessage(webSocket: WebSocket, bytes: ByteString) = post { handle(bytes.utf8()) }
        override fun onClosing(webSocket: WebSocket, code: Int, reason: String) = post { closing(code, reason) }
        override fun onClosed(webSocket: WebSocket, code: Int, reason: String) = post { closing(code, reason) }

        override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
            val status = response?.code
            val trace = WireDiagnostics.traceId(response)
            val failure = t.javaClass.simpleName
            val detail = "soniox failure: ${t.javaClass.simpleName}" + (status?.let { " (HTTP $it)" } ?: "")
            response?.close()
            post {
                if (closed) return@post
                diagnostic(detail)
                note(if (status != null) LiveMessage.CauseHandshakeFailed(status) else LiveMessage.CauseNetworkFailure(t.javaClass.simpleName))
                httpStatus = status
                if (!closed && wire.httpStatus == null && wire.closeCode == null) wire = wire.copy(httpStatus = status, traceId = trace.ifEmpty { wire.traceId }, reason = failure)
                // A drop while draining the tail keeps what was shown.
                if (finishing) flush()
                disconnected()
            }
        }
    }

    private fun post(block: () -> Unit) {
        try {
            queue.execute(block)
        } catch (_: RejectedExecutionException) {
            // Already ended; late transport callbacks are dropped.
        }
    }

    private fun <T> runSync(block: () -> T): T? = try {
        queue.submit(block).get()
    } catch (_: RejectedExecutionException) {
        null
    }
}
