package com.localrecorder.diagnostics

import org.json.JSONObject
import java.io.File
import java.io.FileOutputStream
import java.time.Instant
import java.time.ZoneOffset
import java.time.format.DateTimeFormatter
import java.time.format.DateTimeParseException

// The local error log (docs/ERROR-LOG.md). Same schema and redaction rules as macOS
// (Sources/Recorder/ErrorLog.swift), checked against tests/fixtures/error_log on both platforms.

/**
 * One diagnostic entry before sanitizing. Never put transcript text, translations, audio or keys in here:
 * the keys in use go in [secrets], which only drives redaction and is never written.
 */
data class ErrorLogEvent(
    val category: String,
    val profileID: String = "",
    val protocolID: String = "",
    val version: String = "",
    val endpoint: String = "",
    val modelID: String = "",
    val authMode: String = "",
    val sessionParams: Map<String, String> = emptyMap(),
    val httpStatus: Int? = null,
    val wsCloseCode: Int? = null,
    val serviceCode: String = "",
    val traceID: String = "",
    val userMessage: String = "",
    val detail: String = "",
    val secrets: List<String> = emptyList(),
)

/** The sanitized, persisted form (schema 1). Every value in here has passed [ErrorLogRedactor]. */
data class ErrorLogEntry(
    val timestamp: String,
    val platform: String,
    val appVersion: String?,
    val category: String,
    val profileID: String?,
    val protocolID: String?,
    val version: String?,
    val endpoint: String?,
    val modelID: String?,
    val authMode: String?,
    val sessionParams: Map<String, String>,
    val httpStatus: Int?,
    val wsCloseCode: Int?,
    val serviceCode: String?,
    val traceID: String?,
    val userMessage: String?,
    val detail: String?,
) {
    val epochMs: Long? get() = parseTimestamp(timestamp)

    fun toJson(): String {
        val json = JSONObject().put("schema", 1).put("timestamp", timestamp).put("platform", platform)
        appVersion?.let { json.put("appVersion", it) }
        json.put("category", category)
        if (profileID != null || protocolID != null || version != null) {
            val service = JSONObject()
            profileID?.let { service.put("profileID", it) }
            protocolID?.let { service.put("protocolID", it) }
            version?.let { service.put("version", it) }
            json.put("service", service)
        }
        endpoint?.let { json.put("endpoint", it) }
        modelID?.let { json.put("modelID", it) }
        authMode?.let { json.put("authMode", it) }
        if (sessionParams.isNotEmpty()) json.put("sessionParams", JSONObject(sessionParams))
        httpStatus?.let { json.put("httpStatus", it) }
        wsCloseCode?.let { json.put("wsCloseCode", it) }
        serviceCode?.let { json.put("serviceCode", it) }
        traceID?.let { json.put("traceID", it) }
        userMessage?.let { json.put("userMessage", it) }
        detail?.let { json.put("detail", it) }
        return json.toString()
    }

    /** The readable report used for copying and exporting (docs/ERROR-LOG.md). */
    val report: String
        get() {
            val lines = mutableListOf("[$timestamp] $category")
            fun add(name: String, value: String?) {
                if (!value.isNullOrEmpty()) lines += "$name: $value"
            }
            add("platform", listOfNotNull(platform, appVersion).filter { it.isNotEmpty() }.joinToString(" "))
            if (profileID != null || protocolID != null || version != null) {
                var text = listOfNotNull(protocolID, version).joinToString(" ")
                if (profileID != null) text += if (text.isEmpty()) profileID else " ($profileID)"
                add("service", text)
            }
            add("endpoint", endpoint)
            add("modelID", modelID)
            add("authMode", authMode)
            if (sessionParams.isNotEmpty()) {
                add("sessionParams", sessionParams.keys.sortedWith(CODE_POINT_ORDER).joinToString(", ") { "$it=${sessionParams.getValue(it)}" })
            }
            add("httpStatus", httpStatus?.toString())
            add("wsCloseCode", wsCloseCode?.toString())
            add("serviceCode", serviceCode)
            add("traceID", traceID)
            add("userMessage", userMessage)
            add("detail", detail)
            return lines.joinToString("\n")
        }

    /** Short labels for the list row: `HTTP 403`, `WS 1008`, `code 45000030`, `auth: x-api-key`. */
    val chips: List<String>
        get() = buildList {
            httpStatus?.let { add("HTTP $it") }
            wsCloseCode?.let { add("WS $it") }
            serviceCode?.let { add("code $it") }
            authMode?.takeIf { it != "none" }?.let { add("auth: $it") }
        }

    companion object {
        val CATEGORIES = setOf("test_connection", "session_error", "session_interrupted", "audio_error", "engine_error")
        val AUTH_MODES = setOf("authorization-bearer", "x-goog-api-key", "x-api-key", "x-api-app-key+access-key", "none")
        val SESSION_PARAM_KEYS = setOf(
            "sourceLanguage", "targetLanguage", "audioOutput", "mode", "audioSource",
            "playbackTiming", "autoReconnect", "dialogue", "attempt",
        )
        private val FORMAT: DateTimeFormatter = DateTimeFormatter.ofPattern("yyyy-MM-dd'T'HH:mm:ss.SSS'Z'").withZone(ZoneOffset.UTC)
        private val CODE_POINT_ORDER = Comparator<String> { a, b ->
            val x = a.codePoints().toArray()
            val y = b.codePoints().toArray()
            for (i in 0 until minOf(x.size, y.size)) if (x[i] != y[i]) return@Comparator x[i].compareTo(y[i])
            x.size.compareTo(y.size)
        }

        fun timestamp(epochMs: Long): String = FORMAT.format(Instant.ofEpochMilli(epochMs))

        fun parseTimestamp(value: String): Long? = try {
            if (!Regex("""\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z""").matches(value)) null
            else Instant.parse(value).toEpochMilli()
        } catch (_: DateTimeParseException) {
            null
        }

        /** Builds an entry from raw diagnostics; null when the category is unknown. */
        fun create(event: ErrorLogEvent, epochMs: Long, platform: String = "Android", appVersion: String): ErrorLogEntry? {
            if (event.category !in CATEGORIES) return null
            val secrets = event.secrets
            val r = ErrorLogRedactor
            val params = event.sessionParams.filterKeys { it in SESSION_PARAM_KEYS }
                .mapValues { r.redact(it.value, secrets, 64) }.filterValues { it.isNotEmpty() }
            return ErrorLogEntry(
                timestamp = timestamp(epochMs),
                platform = platform,
                appVersion = r.token(appVersion, 32, r.VERSION_CHARACTERS, secrets),
                category = event.category,
                profileID = r.token(event.profileID, 64, secrets = secrets),
                protocolID = r.token(event.protocolID, 64, secrets = secrets),
                version = r.token(event.version, 64, secrets = secrets),
                endpoint = r.endpoint(event.endpoint, secrets),
                modelID = r.redact(event.modelID, secrets, 128).ifEmpty { null },
                authMode = event.authMode.takeIf { it in AUTH_MODES },
                sessionParams = params.toSortedMap(),
                httpStatus = event.httpStatus?.takeIf { it in 100..599 },
                wsCloseCode = event.wsCloseCode?.takeIf { it in 1000..4999 },
                serviceCode = r.token(event.serviceCode, 64, secrets = secrets),
                traceID = r.token(event.traceID, 128, secrets = secrets),
                userMessage = r.redact(event.userMessage, secrets, 300).ifEmpty { null },
                detail = r.redact(event.detail, secrets, 500).ifEmpty { null },
            )
        }

        /** Parses one stored line and re-applies the rules, so nothing written by another build bypasses them. */
        fun fromJson(line: String): ErrorLogEntry? = try {
            val json = JSONObject(line)
            fun str(o: JSONObject?, name: String): String = (o?.opt(name) as? String).orEmpty()
            fun int(name: String): Int? = (json.opt(name) as? Number)?.takeIf { it is Int || it is Long }?.toLong()
                ?.takeIf { it in Int.MIN_VALUE..Int.MAX_VALUE }?.toInt()
            val platform = str(json, "platform")
            val epoch = parseTimestamp(str(json, "timestamp"))
            if ((json.opt("schema") as? Number)?.toInt() != 1 || epoch == null || platform !in setOf("macOS", "Android")) null
            else {
                val service = json.optJSONObject("service")
                val params = json.optJSONObject("sessionParams")
                val map = params?.keys()?.asSequence()?.mapNotNull { key -> (params.opt(key) as? String)?.let { key to it } }?.toMap().orEmpty()
                create(
                    ErrorLogEvent(
                        category = str(json, "category"),
                        profileID = str(service, "profileID"),
                        protocolID = str(service, "protocolID"),
                        version = str(service, "version"),
                        endpoint = str(json, "endpoint"),
                        modelID = str(json, "modelID"),
                        authMode = str(json, "authMode"),
                        sessionParams = map,
                        httpStatus = int("httpStatus"),
                        wsCloseCode = int("wsCloseCode"),
                        serviceCode = str(json, "serviceCode"),
                        traceID = str(json, "traceID"),
                        userMessage = str(json, "userMessage"),
                        detail = str(json, "detail"),
                    ),
                    epoch, platform, str(json, "appVersion"),
                )
            }
        } catch (_: Exception) {
            null
        }

        fun report(entries: List<ErrorLogEntry>): String = entries.joinToString("\n\n") { it.report }
    }
}

/** The shared redaction rules (docs/ERROR-LOG.md, tests/fixtures/error_log/redaction.json). */
object ErrorLogRedactor {
    const val MARKER = "[REDACTED]"
    private const val TOKEN = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._:/+=-"
    val TOKEN_CHARACTERS: Set<Char> = TOKEN.toSet()
    val VERSION_CHARACTERS: Set<Char> = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789.+-".toSet()
    private const val SPACES = """[ \u00A0\u3000]"""
    private const val BEFORE = """(?<![A-Za-z0-9_])"""
    private const val AFTER = """(?![A-Za-z0-9_])"""
    private const val NAMES = "authorization|x-api-key|x-api-app-key|x-api-access-key|x-goog-api-key|api[-_]key|app[-_]key|" +
        "access[-_]key|secret[-_]key|client[-_]secret|secret|access[-_]token|refresh[-_]token|id[-_]token|token|password|passwd|key|signature|sig"
    private val URL = Regex("""[A-Za-z][A-Za-z0-9+.-]*://[^ \u00A0\u3000"'<>()\[\]{}]+""")
    private val BEARER = Regex("""(?i)$BEFORE(bearer)$SPACES+[A-Za-z0-9._~+/=-]+""")
    private val ASSIGNMENT = Regex("""(?i)(["']?$BEFORE(?:$NAMES)$AFTER["']?$SPACES*[:=]$SPACES*)(?!\[REDACTED\])("[^"]*"|'[^']*'|[^ \u00A0\u3000,;&}\]]+)""")
    private val SHAPES = Regex("""$BEFORE(?:sk-[A-Za-z0-9_-]{8,}|AIza[0-9A-Za-z_-]{20,}|ya29\.[0-9A-Za-z_.-]+|eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]*)""")
    private val UUID = Regex("""(?i)$BEFORE[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$AFTER""")
    private val RUN = Regex("""[A-Za-z0-9+=_-]+""")
    private val CHUNK = Regex("""[A-Za-z0-9]{16,}""")
    private val SCHEME = Regex("""[A-Za-z][A-Za-z0-9+.-]*""")

    fun redact(text: String, secrets: List<String> = emptyList(), limit: Int): String {
        var value = prefixCodePoints(text, 8192).map { if (it.code < 0x20 || it.code == 0x7F) ' ' else it }.joinToString("")
        value = replaceSecrets(value, secrets)
        value = URL.replace(value) { stripUrl(it.value) }
        value = BEARER.replace(value, "\$1 $MARKER")
        value = ASSIGNMENT.replace(value) { it.groupValues[1] + MARKER }
        value = opaque(value)
        return truncate(trim(value), limit)
    }

    /** Steps 6–8: token shapes, UUIDs and long mixed letter/digit runs. */
    private fun opaque(text: String): String {
        var value = SHAPES.replace(text, Regex.escapeReplacement(MARKER))
        value = UUID.replace(value, Regex.escapeReplacement(MARKER))
        return RUN.replace(value) { match ->
            val secretLike = CHUNK.findAll(match.value).any { chunk ->
                chunk.value.any { it in 'a'..'z' || it in 'A'..'Z' } && chunk.value.any { it in '0'..'9' }
            }
            if (secretLike) MARKER else match.value
        }
    }

    fun endpoint(raw: String, secrets: List<String> = emptyList()): String? {
        val text = trim(raw)
        val separator = text.indexOf("://")
        if (separator < 0) return null
        val scheme = text.substring(0, separator)
        if (!SCHEME.matches(scheme)) return null
        var rest = text.substring(separator + 3)
        val cut = rest.indexOfFirst { it == '?' || it == '#' || it == ' ' || it == '\u00A0' || it == '\u3000' }
        if (cut >= 0) rest = rest.substring(0, cut)
        val slash = rest.indexOf('/').let { if (it < 0) rest.length else it }
        var authority = rest.substring(0, slash)
        val at = authority.lastIndexOf('@')
        if (at >= 0) authority = authority.substring(at + 1)
        if (authority.isEmpty()) return null
        val path = opaque(replaceSecrets(rest.substring(slash), secrets))
        return truncate(scheme.lowercase() + "://" + authority.lowercase() + path, 200)
    }

    /** Identifier-like fields are kept whole or dropped, never partially redacted. */
    fun token(raw: String, limit: Int, allowed: Set<Char> = TOKEN_CHARACTERS, secrets: List<String> = emptyList()): String? {
        val value = trim(raw)
        if (value.isEmpty() || value.codePointCount(0, value.length) > limit || !value.all { it in allowed }) return null
        if (cleanSecrets(secrets).any { value.contains(it) }) return null
        return value
    }

    private fun cleanSecrets(secrets: List<String>): List<String> =
        secrets.map(::trim).filter { it.codePointCount(0, it.length) >= 4 }.sortedByDescending { it.codePointCount(0, it.length) }

    private fun replaceSecrets(text: String, secrets: List<String>): String {
        var value = text
        for (secret in cleanSecrets(secrets)) value = value.replace(secret, MARKER)
        return value
    }

    private fun stripUrl(match: String): String {
        val separator = match.indexOf("://")
        if (separator < 0) return match
        var rest = match.substring(separator + 3)
        val cut = rest.indexOfFirst { it == '?' || it == '#' }
        if (cut >= 0) rest = rest.substring(0, cut)
        val slash = rest.indexOf('/').let { if (it < 0) rest.length else it }
        var authority = rest.substring(0, slash)
        val at = authority.lastIndexOf('@')
        if (at >= 0) authority = authority.substring(at + 1)
        return match.substring(0, separator + 3) + authority + rest.substring(slash)
    }

    private fun isTrimmed(c: Char) = c == ' ' || c == '\u00A0' || c == '\u3000'

    fun trim(text: String): String = text.trim(::isTrimmed)

    private fun prefixCodePoints(text: String, limit: Int): String =
        if (text.codePointCount(0, text.length) <= limit) text else text.substring(0, text.offsetByCodePoints(0, limit))

    fun truncate(text: String, limit: Int): String =
        if (text.codePointCount(0, text.length) <= limit) text
        else text.substring(0, text.offsetByCodePoints(0, limit - 1)) + "…"
}

/**
 * `<filesDir>/logs/errors-YYYY-MM-DD.jsonl` (UTC day). Keeps [RETENTION_DAYS] days, at most [dailyLimit] bytes per
 * day file and [totalLimit] bytes in all. Thread-safe; the app calls it from one background executor.
 */
class ErrorLogStore(
    val directory: File,
    private val clock: () -> Long,
    private val appVersion: String,
    private val platform: String = "Android",
    val dailyLimit: Int = 512 * 1024,
    val totalLimit: Int = 4 * 1024 * 1024,
) {
    companion object {
        const val RETENTION_DAYS = 30
        const val READ_LIMIT = 500
        private val NAME = Regex("""errors-(\d{4}-\d{2}-\d{2})\.jsonl""")
    }

    private var lastDay: String? = null
    private var cachedCount: Int? = null

    init {
        prune()
    }

    /** False when the entry was rejected or dropped (unknown category, day cap, I/O failure). */
    @Synchronized
    fun record(event: ErrorLogEvent): Boolean {
        val now = clock()
        val entry = ErrorLogEntry.create(event, now, platform, appVersion) ?: return false
        val day = day(now)
        if (lastDay != day) {
            prune()
            lastDay = day
        }
        val line = (entry.toJson() + "\n").toByteArray(Charsets.UTF_8)
        if (!directory.isDirectory && !directory.mkdirs() && !directory.isDirectory) return false
        ownerOnly(directory, executable = true)
        val file = File(directory, "errors-$day.jsonl")
        if (file.length() + line.size > dailyLimit) return false
        return try {
            FileOutputStream(file, true).use { it.write(line) }
            ownerOnly(file, executable = false)
            cachedCount = cachedCount?.plus(1)
            enforceTotal(day)
            true
        } catch (_: java.io.IOException) {
            false
        }
    }

    /** Prunes (the viewer opening is a pruning point), then returns the newest entries first. */
    @Synchronized
    fun entries(limit: Int = READ_LIMIT): List<ErrorLogEntry> {
        prune()
        val result = mutableListOf<ErrorLogEntry>()
        for (file in logFiles().asReversed()) {
            for (line in lines(file).asReversed()) {
                ErrorLogEntry.fromJson(line)?.let(result::add)
                if (result.size >= limit) return result
            }
        }
        return result
    }

    @Synchronized
    fun count(): Int = cachedCount ?: logFiles().sumOf { lines(it).size }.also { cachedCount = it }

    @Synchronized
    fun clear() {
        for (file in logFiles()) file.delete()
        cachedCount = 0
    }

    /** Deletes day files older than the retention window, then enforces the total size cap. */
    @Synchronized
    fun prune() {
        val today = Instant.ofEpochMilli(clock()).atZone(ZoneOffset.UTC).toLocalDate()
        val cutoff = today.minusDays((RETENTION_DAYS - 1).toLong()).toString()
        var removed = false
        for (file in logFiles()) if (dayOf(file) < cutoff && file.delete()) removed = true
        if (enforceTotal(today.toString())) removed = true
        if (removed) cachedCount = null
    }

    private fun day(epochMs: Long) = ErrorLogEntry.timestamp(epochMs).substring(0, 10)

    private fun dayOf(file: File) = NAME.matchEntire(file.name)!!.groupValues[1]

    private fun logFiles(): List<File> =
        (directory.listFiles() ?: emptyArray()).filter { it.isFile && NAME.matches(it.name) }.sortedBy { it.name }

    private fun enforceTotal(today: String): Boolean {
        val files = logFiles().toMutableList()
        var total = files.sumOf { it.length() }
        var removed = false
        while (total > totalLimit && files.isNotEmpty() && dayOf(files.first()) != today) {
            val oldest = files.removeAt(0)
            total -= oldest.length()
            oldest.delete()
            removed = true
        }
        if (removed) cachedCount = null
        return removed
    }

    private fun lines(file: File): List<String> = try {
        file.readText(Charsets.UTF_8).split('\n').filter { it.isNotEmpty() }
    } catch (_: java.io.IOException) {
        emptyList()
    }

    private fun ownerOnly(file: File, executable: Boolean) {
        file.setReadable(false, false); file.setReadable(true, true)
        file.setWritable(false, false); file.setWritable(true, true)
        file.setExecutable(false, false)
        if (executable) file.setExecutable(true, true)
    }
}
