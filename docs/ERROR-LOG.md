# Local error log (issue #66)

A redacted, local-only record of connection-test failures, session errors and interruptions, audio
capture failures and (macOS) local engine failures. macOS and Android write the same JSONL schema
and apply the same redaction rules; `tests/fixtures/error_log/` holds the cases both platforms are
tested against. The privacy boundary is the one of the Windows `DiagnosticLog`: never audio,
transcripts, translations or keys.

## Files and retention

| | macOS | Android |
|---|---|---|
| Directory | `~/Library/Application Support/LocalRecorder/logs/` (0700) | `filesDir/logs/` (excluded from cloud backup and device transfer in `data_extraction_rules.xml`) |
| File | `errors-YYYY-MM-DD.jsonl` (0600), UTC day of the entry | same name |
| Writer | `ErrorLogStore` (`Sources/Recorder/ErrorLog.swift`), one serial background queue | `ErrorLogStore` (`android/core`, `com.localrecorder.diagnostics`), called on one background executor by the app's `ErrorLog` |

- One JSON object per line, UTF-8, `\n` terminated; lines are only ever appended.
- **Retention:** files dated before *today − 29 days* (UTC) are deleted, so the last 30 days are kept.
  Pruning runs when the store opens (app launch), when a write lands on a different UTC day than the
  previous write, and when the viewer reads the log. Only names matching
  `errors-\d{4}-\d{2}-\d{2}\.jsonl` are touched.
- **Caps:** a day file never grows past **512 KiB** (later entries of that day are dropped) and all
  log files together stay under **4 MiB** (after each write the oldest day files are deleted until
  they fit; today's file is never deleted by this rule). With every field bounded below, one entry
  is at most about 2.5 KB, so a reconnect storm cannot fill the disk.
- The viewer reads at most the newest **500** entries. Unreadable lines are skipped. Every line read
  back goes through the sanitizer again before it is shown, copied or exported, so content written by
  another build cannot bypass redaction.

## Schema (version 1)

Keys are omitted when empty or unknown. No other keys are written.

| Key | Type | Content |
|---|---|---|
| `schema` | int | `1` |
| `timestamp` | string | UTC, `yyyy-MM-dd'T'HH:mm:ss.SSS'Z'` |
| `platform` | string | `macOS` or `Android` |
| `appVersion` | string | root `VERSION` (`CFBundleShortVersionString` / `versionName`), `[0-9A-Za-z.+-]`, ≤ 32 |
| `category` | string | see below; entries with another value are rejected |
| `service` | object | `profileID`, `protocolID`, `version` (each token-sanitized, ≤ 64) |
| `endpoint` | string | `scheme://host[:port]/path` only, ≤ 200 |
| `modelID` | string | model or resource ID, redacted, ≤ 128 |
| `authMode` | string | one label from the list below; anything else is dropped |
| `sessionParams` | object | allow-listed keys only, string values, redacted, ≤ 64 each |
| `httpStatus` | int | 100–599 |
| `wsCloseCode` | int | 1000–4999 |
| `serviceCode` | string | upstream error code, token-sanitized, ≤ 64 |
| `traceID` | string | upstream trace ID (`X-Tt-Logid`, `request_id`…), token-sanitized, ≤ 128 |
| `userMessage` | string | the message the user saw (localized), redacted, ≤ 300 |
| `detail` | string | technical summary (close reason, exception text), redacted, ≤ 500 |

**`category`:** `test_connection` (a settings connection test failed, including local validation),
`session_error` (a session could not start or ended with an error, including reconnects given up),
`session_interrupted` (a running session lost its connection; Android then reconnects),
`audio_error` (microphone, system audio or file input, permissions, translated-speech playback),
`engine_error` (macOS only: local ASR/translation backend, Hy-SimulMT load or runtime).

**`service.protocolID`:** `qwen-livetranslate`, `gemini-live`, `volc-ast`, `soniox-rt` for the cloud
services, `hy-simulmt` and `local-backend` on macOS, `audio-input` for capture errors.

**`authMode` labels:** `authorization-bearer` (Qwen, Soniox, Gemini ephemeral tokens), `x-goog-api-key`
(Gemini API keys), `x-api-key` (Seed-LiveInterpret), `x-api-app-key+access-key` (legacy Seed
dual-credential builds; not written by this version), `none` (local engines, audio input).

**`sessionParams` keys:** `sourceLanguage`, `targetLanguage`, `audioOutput`, `mode`, `audioSource`,
`playbackTiming`, `autoReconnect`, `dialogue`, `attempt`.

## Redaction

`redact(text, secrets)` is applied to `userMessage`, `detail`, `modelID` and `sessionParams` values,
in this order:

1. Control characters (U+0000–U+001F, U+007F) become spaces.
2. Every known secret (the API key of the service in use, any draft key being tested; trimmed, at
   least 4 characters) is replaced by `[REDACTED]` wherever it occurs.
3. URLs (`scheme://…` up to whitespace or one of `"'<>()[]{}`) keep only
   `scheme://host[:port]/path`: userinfo, query and fragment are removed.
4. `Bearer <token>` (case-insensitive) becomes `Bearer [REDACTED]`.
5. Credential assignments `name: value` / `name=value` (optionally quoted name; value is a quoted
   string or runs to whitespace or `,;&}]`) keep the name and replace the value. Names
   (case-insensitive, whole word): `authorization`, `x-api-key`, `x-api-app-key`, `x-api-access-key`,
   `x-goog-api-key`, `api[-_]key`, `app[-_]key`, `access[-_]key`, `secret[-_]key`, `client[-_]secret`,
   `secret`, `access[-_]token`, `refresh[-_]token`, `id[-_]token`, `token`, `password`, `passwd`,
   `key`, `signature`, `sig`.
6. Known token shapes become `[REDACTED]`: `sk-…` (8+), `AIza…` (20+), `ya29.…`, JWTs (`eyJ….….…`).
7. UUIDs (8-4-4-4-12 hex) become `[REDACTED]` (Seed API keys have this shape).
8. Any run of `[A-Za-z0-9+=_-]` that contains 16 or more consecutive ASCII letters/digits with at
   least one letter and one digit becomes `[REDACTED]` (hex, base64 and other opaque keys).
9. Leading and trailing whitespace is trimmed; the result is cut to the field limit in Unicode code
   points, the last kept code point replaced by `…` when cut. Redaction always happens before cutting.

`endpoint(raw, secrets)`: parse `scheme://authority/path`, drop userinfo, query and fragment, lower-case
scheme and host, apply steps 2, 7 and 8 to the path, cut to 200. Not a URL → omitted.

Token fields (`service.*`, `serviceCode`, `traceID`, `appVersion`): kept only if every character is
in `[A-Za-z0-9._:/+=-]` (`appVersion`: `[0-9A-Za-z.+-]`), within the length limit, and no known
secret occurs in it; otherwise omitted.

macOS also replaces the home folder path with `~` in `userMessage` and `detail`, and logs only the
error domain and code as the `detail` of capture and playback failures, since their descriptions can
name audio files.

There is no field for transcript text, translations or audio: the hooks only pass service metadata,
status codes, transport reasons and the localized message the user saw. Tests feed recognized text
through a failing session and assert it never reaches the files, copies or exports.

## Readable report (copy and export)

Copy (one entry or all) and export use this text. Lines with empty values are left out; entries are
separated by one blank line. Export writes the same text as `声笺-errors-<UTC yyyyMMdd-HHmmss>.txt`.

```
[2026-11-29T08:15:30.123Z] test_connection
platform: macOS 0.9.1
service: volc-ast 2.0 (volc-ast-default)
endpoint: wss://openspeech.bytedance.com/api/v4/ast/v2/translate
modelID: volc.service_type.10053
authMode: x-api-key
sessionParams: audioOutput=false, sourceLanguage=zh, targetLanguage=en
httpStatus: 403
wsCloseCode: 1008
serviceCode: 45000030
traceID: 20261129081530ABCDEF
userMessage: …
detail: …
```

`sessionParams` are listed by key in code point order. `tests/fixtures/error_log/report.txt` is the
expected rendering of `tests/fixtures/error_log/entry.json` on both platforms.
