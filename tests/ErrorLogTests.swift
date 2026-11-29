import Foundation

// The local error log (docs/ERROR-LOG.md): shared redaction fixtures, the readable report, and the
// store's retention, size caps and file modes with a virtual clock. No network, no models.

struct Failure: Error, CustomStringConvertible { let description: String }
var checks = 0
func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    checks += 1
    if !condition() { throw Failure(description: message) }
}
func mode(_ path: String) -> Int {
    ((try? FileManager.default.attributesOfItem(atPath: path)[.posixPermissions]) as? NSNumber)?.intValue ?? -1
}

final class Clock {
    var now: Date
    init(_ timestamp: String) { now = ErrorLogEntry.parseTimestamp(timestamp)! }
    func advance(days: Int) { now = now.addingTimeInterval(Double(days) * 86_400) }
}

@main struct ErrorLogTests {
    static let fixtures = URL(fileURLWithPath: "tests/fixtures/error_log")

    static func main() throws {
        do {
            try redactionFixtures()
            try report()
            try secretsNeverPersisted()
            try retention()
            try caps()
            try storeFiles()
            print("error log tests passed (\(checks) checks)")
        } catch {
            FileHandle.standardError.write(Data("FAIL: \(error)\n".utf8))
            exit(1)
        }
    }

    static func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("error-log-tests-\(UUID().uuidString)/logs", isDirectory: true)
    }

    static func redactionFixtures() throws {
        let data = try Data(contentsOf: fixtures.appendingPathComponent("redaction.json"))
        let cases = try JSONSerialization.jsonObject(with: data) as! [[String: Any]]
        try check(cases.count >= 30, "fixture cases load")
        for item in cases {
            let name = item["name"] as! String, field = item["field"] as! String, input = item["input"] as! String
            let secrets = item["secrets"] as! [String]
            let expected = item["expected"] as? String
            let actual: String?
            switch field {
            case "detail": actual = ErrorLogRedactor.nonEmpty(ErrorLogRedactor.redact(input, secrets: secrets, limit: 500))
            case "userMessage": actual = ErrorLogRedactor.nonEmpty(ErrorLogRedactor.redact(input, secrets: secrets, limit: 300))
            case "modelID": actual = ErrorLogRedactor.nonEmpty(ErrorLogRedactor.redact(input, secrets: secrets, limit: 128))
            case "endpoint": actual = ErrorLogRedactor.endpoint(input, secrets: secrets)
            case "traceID": actual = ErrorLogRedactor.token(input, limit: 128, secrets: secrets)
            default: throw Failure(description: "unknown fixture field \(field)")
            }
            try check(actual == expected, "redaction \(name): expected \(expected ?? "nil"), got \(actual ?? "nil")")
            // Redaction is idempotent, so a line read back and re-sanitized is unchanged.
            if let actual, field == "detail" {
                try check(ErrorLogRedactor.redact(actual, secrets: secrets, limit: 500) == actual, "idempotent \(name)")
            }
        }
    }

    static func report() throws {
        let entry = try JSONDecoder().decode(ErrorLogEntry.self, from: Data(contentsOf: fixtures.appendingPathComponent("entry.json")))
        let expected = try String(contentsOf: fixtures.appendingPathComponent("report.txt"), encoding: .utf8)
        try check(entry.report == expected, "report matches fixture:\n\(entry.report)")
        try check(entry.resanitized() == entry, "fixture entry is already clean")
        try check(entry.chips == ["HTTP 403", "WS 1008", "code 45000030", "auth: x-api-key"], "chips")
        try check(ErrorLogEntry.report([entry, entry]) == expected + "\n\n" + expected, "entries are separated by a blank line")
        try check(ErrorLogEntry(ErrorLogEvent(category: "transcript"), date: Date(), appVersion: "1") == nil, "unknown category rejected")
        var event = ErrorLogEvent(category: "session_error")
        event.authMode = "custom-secret-header"; event.httpStatus = 42; event.wsCloseCode = 99
        event.sessionParams = ["targetLanguage": "en", "text": "should not be kept"]
        let filtered = ErrorLogEntry(event, date: Date(), appVersion: "0.9.1")!
        try check(filtered.authMode == nil && filtered.httpStatus == nil && filtered.wsCloseCode == nil, "out-of-range values dropped")
        try check(filtered.sessionParams == ["targetLanguage": "en"], "only allow-listed session params")
    }

    /// Keys, tokens, URL credentials, transcripts and translations never reach the files, a copy or an export.
    static func secretsNeverPersisted() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory.deletingLastPathComponent()) }
        let clock = Clock("2026-11-29T08:00:00.000Z")
        let store = ErrorLogStore(directory: directory, clock: { clock.now }, appVersion: "0.9.1")
        let apiKey = "sk-9f8e7d6c5b4a39281706f5e4d3c2b1a0"
        let seedKey = "0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0"
        let appKey = "8765432109"
        let accessKey = "AbCdEfGhIjKlMnOp1234"
        let gemini = "AIzaSyA1b2C3d4E5f6G7h8I9j0KlMnOpQrStUv"
        let oauth = "ya29.a0AfH6SMBxOAuthTokenValue"
        let transcript = "今天下午三点在会议室讨论预算"
        let translation = "We will discuss the budget at three"
        var event = ErrorLogEvent(category: "test_connection", profileID: "volc-ast-default", protocolID: "volc-ast", version: "2.0")
        event.endpoint = "wss://\(appKey):\(accessKey)@openspeech.bytedance.com/api/v4/ast/v2/translate?api_key=\(apiKey)"
        event.modelID = "volc.service_type.10053"
        event.authMode = "x-api-key"
        event.sessionParams = ["targetLanguage": "en", "transcript": transcript, "mode": "s2t token=\(oauth)"]
        event.httpStatus = 401; event.serviceCode = apiKey; event.traceID = "trace-\(seedKey)"
        event.userMessage = "API Key 无效：\(apiKey)"
        event.detail = "X-Api-Key: \(seedKey) X-Api-App-Key: \(appKey) X-Api-Access-Key: \(accessKey) x-goog-api-key=\(gemini) Authorization: Bearer \(oauth) wss://h.example.com/p?key=\(apiKey)"
        event.secrets = [apiKey, seedKey, appKey, accessKey]
        store.record(event)
        // A line written by another build with raw secrets is re-sanitized when it is read back.
        store.flush()
        let tampered = "{\"schema\":1,\"timestamp\":\"2026-11-29T08:00:01.000Z\",\"platform\":\"Android\",\"category\":\"session_error\",\"detail\":\"Bearer \(oauth) api_key=\(apiKey) \(gemini)\"}\n"
        let file = directory.appendingPathComponent("errors-2026-11-29.jsonl")
        let handle = try FileHandle(forWritingTo: file); handle.seekToEndOfFile(); handle.write(Data(tampered.utf8)); handle.closeFile()
        let entries = store.readEntriesNow()
        try check(entries.count == 2, "both entries read")
        let copy = ErrorLogEntry.report(entries)
        let raw = try String(contentsOf: file, encoding: .utf8)
        let persisted = String(raw.dropLast(tampered.count))
        for secret in [apiKey, seedKey, appKey, accessKey, gemini, oauth, transcript, translation, "a0AfH6SMBx"] {
            try check(!persisted.contains(secret), "\(secret) never written")
            try check(!copy.contains(secret), "\(secret) never copied or exported")
        }
        let first = entries[1]
        try check(first.endpoint == "wss://openspeech.bytedance.com/api/v4/ast/v2/translate", "endpoint stripped: \(first.endpoint ?? "nil")")
        try check(first.serviceCode == nil && first.traceID == nil, "token fields holding a key are dropped")
        try check(first.authMode == "x-api-key" && first.httpStatus == 401 && first.modelID == "volc.service_type.10053", "diagnostics kept")
        try check(first.sessionParams?["transcript"] == nil && first.sessionParams?["mode"] == "s2t token=[REDACTED]", "session params filtered and redacted")
        try check(entries[0].platform == "Android" && entries[0].detail?.contains("[REDACTED]") == true, "tampered line re-sanitized")
    }

    static func retention() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Files left from earlier days: 31 and 30 days old are expired, 29 days old is the oldest kept.
        let line = "{\"schema\":1,\"timestamp\":\"2026-10-01T00:00:00.000Z\",\"platform\":\"macOS\",\"category\":\"audio_error\"}\n"
        for day in ["2026-10-29", "2026-10-30", "2026-10-31", "2026-11-28"] {
            try Data(line.utf8).write(to: directory.appendingPathComponent("errors-\(day).jsonl"))
        }
        try Data("keep".utf8).write(to: directory.appendingPathComponent("notes.txt"))
        let clock = Clock("2026-11-29T10:00:00.000Z")
        let store = ErrorLogStore(directory: directory, clock: { clock.now }, appVersion: "0.9.1")
        store.flush()
        func names() -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted() }
        try check(names() == ["errors-2026-10-31.jsonl", "errors-2026-11-28.jsonl", "notes.txt"], "launch prunes expired days: \(names())")
        // The clock moves on while the app keeps running: the next write on a new day prunes again.
        clock.advance(days: 1)
        store.record(ErrorLogEvent(category: "session_interrupted", protocolID: "qwen-livetranslate"))
        store.flush()
        try check(names() == ["errors-2026-11-28.jsonl", "errors-2026-11-30.jsonl", "notes.txt"], "crossing a day prunes: \(names())")
        // Opening the viewer prunes too.
        clock.advance(days: 29)
        let entries = store.readEntriesNow()
        try check(names() == ["errors-2026-11-30.jsonl", "notes.txt"], "viewer prunes: \(names())")
        try check(entries.count == 1 && entries[0].category == "session_interrupted", "remaining entry")
        var count = -1
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            store.count { count = $0; done.signal() }
        }
        while done.wait(timeout: .now()) == .timedOut { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        try check(count == 1, "count")
        store.clear(); store.flush()
        try check(names() == ["notes.txt"], "clear removes only log files")
        try check(store.readEntriesNow().isEmpty, "empty after clear")
    }

    static func caps() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory.deletingLastPathComponent()) }
        let clock = Clock("2026-11-01T00:00:00.000Z")
        let store = ErrorLogStore(directory: directory, clock: { clock.now }, appVersion: "0.9.1", dailyLimit: 4096, totalLimit: 10_000)
        var event = ErrorLogEvent(category: "session_interrupted", protocolID: "gemini-live")
        event.detail = String(repeating: "reconnect storm ", count: 30)
        // A reconnect storm: 200 entries on one day stay under the daily cap.
        for _ in 0..<200 { store.record(event) }
        store.flush()
        let day = directory.appendingPathComponent("errors-2026-11-01.jsonl")
        let size = (try FileManager.default.attributesOfItem(atPath: day.path)[.size] as? Int) ?? 0
        try check(size <= 4096 && size > 3000, "daily cap: \(size)")
        let perDay = store.readEntriesNow().count
        try check(perDay > 1 && perDay < 200, "entries beyond the daily cap are dropped: \(perDay)")
        // Several days of storms: the total cap deletes the oldest days, never today's.
        for _ in 0..<5 {
            clock.advance(days: 1)
            for _ in 0..<50 { store.record(event) }
        }
        store.flush()
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
        let total = files.reduce(0) { $0 + ((try? FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent($1).path)[.size] as? Int) ?? 0) }
        try check(total <= 10_000, "total cap: \(total)")
        try check(files.last == "errors-2026-11-06.jsonl" && !files.contains("errors-2026-11-01.jsonl"), "oldest days removed first: \(files)")
        try check(store.readEntriesNow(limit: 7).count == 7, "read limit")
    }

    static func storeFiles() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory.deletingLastPathComponent()) }
        let clock = Clock("2026-11-29T23:59:59.999Z")
        let store = ErrorLogStore(directory: directory, clock: { clock.now }, appVersion: "0.9.1")
        var event = ErrorLogEvent(category: "engine_error", protocolID: "local-backend", authMode: "none")
        event.userMessage = "识别处理失败"
        store.record(event)
        clock.now = clock.now.addingTimeInterval(0.002)
        store.record(ErrorLogEvent(category: "audio_error", protocolID: "audio-input"))
        store.flush()
        let first = directory.appendingPathComponent("errors-2026-11-29.jsonl")
        let second = directory.appendingPathComponent("errors-2026-11-30.jsonl")
        try check(mode(directory.path) == 0o700, "directory 0700")
        try check(mode(first.path) == 0o600 && mode(second.path) == 0o600, "files 0600")
        let line = try String(contentsOf: first, encoding: .utf8)
        try check(line.hasSuffix("\n") && line.split(separator: "\n").count == 1, "one line per entry")
        let json = try JSONSerialization.jsonObject(with: Data(line.utf8)) as! [String: Any]
        try check(Set(json.keys) == ["schema", "timestamp", "platform", "appVersion", "category", "service", "authMode", "userMessage"], "only non-empty keys: \(json.keys.sorted())")
        try check(json["timestamp"] as? String == "2026-11-29T23:59:59.999Z" && json["platform"] as? String == "macOS", "timestamp and platform")
        let entries = store.readEntriesNow()
        try check(entries.map(\.category) == ["audio_error", "engine_error"], "newest first")
    }
}
