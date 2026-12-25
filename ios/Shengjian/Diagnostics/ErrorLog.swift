import Foundation

// Adapted from the macOS local error log, with iOS storage and backup exclusion.
// Android implements the same schema and redaction rules in android/core (com.localrecorder.diagnostics).

/// One diagnostic entry before sanitizing. Never put transcript text, translations, audio or keys in here:
/// keys go in `secrets`, which only drives redaction and is never written.
struct ErrorLogEvent {
    var category: String
    var profileID = ""
    var protocolID = ""
    var version = ""
    var endpoint = ""
    var modelID = ""
    var authMode = ""
    var sessionParams: [String: String] = [:]
    var httpStatus: Int?
    var wsCloseCode: Int?
    var serviceCode = ""
    var traceID = ""
    var userMessage = ""
    var detail = ""
    var secrets: [String] = []
}

/// The sanitized, persisted form (schema 1). Every value in here has passed `ErrorLogRedactor`.
struct ErrorLogEntry: Codable, Equatable {
    struct Service: Codable, Equatable {
        var profileID: String?
        var protocolID: String?
        var version: String?
        var isEmpty: Bool { profileID == nil && protocolID == nil && version == nil }
    }
    var schema = 1
    var timestamp: String
    var platform: String
    var appVersion: String?
    var category: String
    var service: Service?
    var endpoint: String?
    var modelID: String?
    var authMode: String?
    var sessionParams: [String: String]?
    var httpStatus: Int?
    var wsCloseCode: Int?
    var serviceCode: String?
    var traceID: String?
    var userMessage: String?
    var detail: String?

    static let categories: Set<String> = ["test_connection", "session_error", "session_interrupted", "audio_error", "engine_error"]
    static let authModes: Set<String> = ["authorization-bearer", "x-goog-api-key", "x-api-key", "x-api-app-key+access-key", "none"]
    static let sessionParamKeys: Set<String> = ["sourceLanguage", "targetLanguage", "audioOutput", "mode", "audioSource",
                                                "playbackTiming", "autoReconnect", "dialogue", "attempt"]

    /// Builds an entry from raw diagnostics; nil when the category is unknown.
    init?(_ event: ErrorLogEvent, date: Date, platform: String = "iOS", appVersion: String) {
        guard Self.categories.contains(event.category) else { return nil }
        let secrets = event.secrets
        timestamp = Self.timestamp(date)
        self.platform = platform
        self.appVersion = ErrorLogRedactor.token(appVersion, limit: 32, allowed: ErrorLogRedactor.versionCharacters, secrets: secrets)
        category = event.category
        let service = Service(profileID: ErrorLogRedactor.token(event.profileID, limit: 64, secrets: secrets),
                              protocolID: ErrorLogRedactor.token(event.protocolID, limit: 64, secrets: secrets),
                              version: ErrorLogRedactor.token(event.version, limit: 64, secrets: secrets))
        self.service = service.isEmpty ? nil : service
        endpoint = ErrorLogRedactor.endpoint(event.endpoint, secrets: secrets)
        modelID = ErrorLogRedactor.nonEmpty(ErrorLogRedactor.redact(event.modelID, secrets: secrets, limit: 128))
        authMode = Self.authModes.contains(event.authMode) ? event.authMode : nil
        var params: [String: String] = [:]
        for (key, value) in event.sessionParams where Self.sessionParamKeys.contains(key) {
            if let clean = ErrorLogRedactor.nonEmpty(ErrorLogRedactor.redact(value, secrets: secrets, limit: 64)) { params[key] = clean }
        }
        sessionParams = params.isEmpty ? nil : params
        httpStatus = event.httpStatus.flatMap { (100...599).contains($0) ? $0 : nil }
        wsCloseCode = event.wsCloseCode.flatMap { (1000...4999).contains($0) ? $0 : nil }
        serviceCode = ErrorLogRedactor.token(event.serviceCode, limit: 64, secrets: secrets)
        traceID = ErrorLogRedactor.token(event.traceID, limit: 128, secrets: secrets)
        userMessage = ErrorLogRedactor.nonEmpty(ErrorLogRedactor.redact(event.userMessage, secrets: secrets, limit: 300))
        detail = ErrorLogRedactor.nonEmpty(ErrorLogRedactor.redact(event.detail, secrets: secrets, limit: 500))
    }

    /// Re-applies the rules to a line read back from disk, so nothing written by another build bypasses them.
    func resanitized() -> ErrorLogEntry? {
        guard schema == 1, Self.categories.contains(category), let date = Self.parseTimestamp(timestamp),
              platform == "iOS" else { return nil }
        let event = ErrorLogEvent(category: category, profileID: service?.profileID ?? "", protocolID: service?.protocolID ?? "",
            version: service?.version ?? "", endpoint: endpoint ?? "", modelID: modelID ?? "", authMode: authMode ?? "",
            sessionParams: sessionParams ?? [:], httpStatus: httpStatus, wsCloseCode: wsCloseCode, serviceCode: serviceCode ?? "",
            traceID: traceID ?? "", userMessage: userMessage ?? "", detail: detail ?? "")
        return ErrorLogEntry(event, date: date, platform: platform, appVersion: appVersion ?? "")
    }

    var date: Date? { Self.parseTimestamp(timestamp) }

    static func timestamp(_ date: Date) -> String { formatter.string(from: date) }
    static func parseTimestamp(_ value: String) -> Date? { formatter.date(from: value) }
    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSS'Z'"
        return formatter
    }()

    /// The readable report used for copying and exporting (docs/ERROR-LOG.md).
    var report: String {
        var lines = ["[\(timestamp)] \(category)"]
        func add(_ name: String, _ value: String?) { if let value, !value.isEmpty { lines.append("\(name): \(value)") } }
        add("platform", [platform, appVersion ?? ""].filter { !$0.isEmpty }.joined(separator: " "))
        if let service {
            var text = [service.protocolID, service.version].compactMap { $0 }.joined(separator: " ")
            if let id = service.profileID { text += text.isEmpty ? id : " (\(id))" }
            add("service", text)
        }
        add("endpoint", endpoint)
        add("modelID", modelID)
        add("authMode", authMode)
        if let sessionParams, !sessionParams.isEmpty {
            let sorted = sessionParams.keys.sorted { Array($0.unicodeScalars.map(\.value)).lexicographicallyPrecedes($1.unicodeScalars.map(\.value)) }
            add("sessionParams", sorted.map { "\($0)=\(sessionParams[$0]!)" }.joined(separator: ", "))
        }
        add("httpStatus", httpStatus.map(String.init))
        add("wsCloseCode", wsCloseCode.map(String.init))
        add("serviceCode", serviceCode)
        add("traceID", traceID)
        add("userMessage", userMessage)
        add("detail", detail)
        return lines.joined(separator: "\n")
    }

    static func report(_ entries: [ErrorLogEntry]) -> String { entries.map(\.report).joined(separator: "\n\n") }

    /// Short labels for the list row: `HTTP 403`, `WS 1008`, `code 45000030`, `auth: x-api-key`.
    var chips: [String] {
        var chips: [String] = []
        if let httpStatus { chips.append("HTTP \(httpStatus)") }
        if let wsCloseCode { chips.append("WS \(wsCloseCode)") }
        if let serviceCode { chips.append("code \(serviceCode)") }
        if let authMode, authMode != "none" { chips.append("auth: \(authMode)") }
        return chips
    }
}

/// The shared redaction rules (docs/ERROR-LOG.md, tests/fixtures/error_log/redaction.json).
enum ErrorLogRedactor {
    static let marker = "[REDACTED]"
    static let tokenCharacters = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._:/+=-".unicodeScalars)
    static let versionCharacters = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789.+-".unicodeScalars)
    private static let spaces = "[ \\u00A0\\u3000]"
    private static let before = "(?<![A-Za-z0-9_])"
    private static let after = "(?![A-Za-z0-9_])"
    private static let url = regex("[A-Za-z][A-Za-z0-9+.-]*://[^ \\u00A0\\u3000\"'<>()\\[\\]{}]+")
    private static let bearer = regex("(?i)\(before)(bearer)\(spaces)+[A-Za-z0-9._~+/=-]+")
    private static let names = "authorization|x-api-key|x-api-app-key|x-api-access-key|x-goog-api-key|api[-_]key|app[-_]key|access[-_]key|secret[-_]key|client[-_]secret|secret|access[-_]token|refresh[-_]token|id[-_]token|token|password|passwd|key|signature|sig"
    private static let assignment = regex("(?i)([\"']?\(before)(?:\(names))\(after)[\"']?\(spaces)*[:=]\(spaces)*)(?!\\[REDACTED\\])(\"[^\"]*\"|'[^']*'|[^ \\u00A0\\u3000,;&}\\]]+)")
    private static let shapes = regex("\(before)(?:sk-[A-Za-z0-9_-]{8,}|AIza[0-9A-Za-z_-]{20,}|ya29\\.[0-9A-Za-z_.-]+|eyJ[A-Za-z0-9_-]+\\.[A-Za-z0-9_-]+\\.[A-Za-z0-9_-]*)")
    private static let uuid = regex("(?i)\(before)[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\(after)")
    private static let run = regex("[A-Za-z0-9+=_-]+")
    private static let chunk = regex("[A-Za-z0-9]{16,}")

    private static func regex(_ pattern: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: pattern)
    }

    static func redact(_ text: String, secrets: [String] = [], limit: Int) -> String {
        var value = String(String.UnicodeScalarView(text.unicodeScalars.prefix(8192).map { $0.value < 0x20 || $0.value == 0x7F ? " " : $0 }))
        value = replaceSecrets(value, secrets)
        value = replace(url, in: value) { match in stripURL(match) }
        value = bearer.stringByReplacingMatches(in: value, range: NSRange(value.startIndex..., in: value), withTemplate: "$1 \(escapedMarker)")
        value = assignment.stringByReplacingMatches(in: value, range: NSRange(value.startIndex..., in: value), withTemplate: "$1\(escapedMarker)")
        value = opaque(value)
        return truncate(trim(value), limit: limit)
    }

    /// Steps 6–8: token shapes, UUIDs and long mixed letter/digit runs.
    private static func opaque(_ text: String) -> String {
        var value = shapes.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: escapedMarker)
        value = uuid.stringByReplacingMatches(in: value, range: NSRange(value.startIndex..., in: value), withTemplate: escapedMarker)
        return replace(run, in: value) { match in
            let range = NSRange(match.startIndex..., in: match)
            let opaque = chunk.matches(in: match, range: range).contains { result in
                guard let r = Range(result.range, in: match) else { return false }
                let piece = match[r]
                return piece.contains(where: \.isASCIILetterChar) && piece.contains(where: \.isASCIIDigitChar)
            }
            return opaque ? marker : match
        }
    }

    static func endpoint(_ raw: String, secrets: [String] = []) -> String? {
        let text = trim(raw)
        guard let separator = text.range(of: "://") else { return nil }
        let scheme = String(text[..<separator.lowerBound])
        guard let first = scheme.unicodeScalars.first, first.isASCIILetter,
              scheme.unicodeScalars.allSatisfy({ $0.isASCIILetter || $0.isASCIIDigit || "+.-".unicodeScalars.contains($0) }) else { return nil }
        var rest = String(text[separator.upperBound...])
        if let cut = rest.firstIndex(where: { $0 == "?" || $0 == "#" || $0 == " " || $0 == "\u{00A0}" || $0 == "\u{3000}" }) { rest = String(rest[..<cut]) }
        let slash = rest.firstIndex(of: "/") ?? rest.endIndex
        var authority = String(rest[..<slash])
        if let at = authority.lastIndex(of: "@") { authority = String(authority[authority.index(after: at)...]) }
        guard !authority.isEmpty, !cleanSecrets(secrets).contains(where: authority.contains),
              !authority.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        let path = opaque(replaceSecrets(String(rest[slash...]), secrets))
        let value = scheme.lowercased() + "://" + authority.lowercased() + path
        return truncate(value, limit: 200)
    }

    /// Identifier-like fields are kept whole or dropped, never partially redacted.
    static func token(_ raw: String, limit: Int, allowed: Set<Unicode.Scalar> = tokenCharacters, secrets: [String] = []) -> String? {
        let value = trim(raw)
        guard !value.isEmpty, value.unicodeScalars.count <= limit, value.unicodeScalars.allSatisfy(allowed.contains),
              !cleanSecrets(secrets).contains(where: value.contains) else { return nil }
        return value
    }

    static func nonEmpty(_ value: String) -> String? { value.isEmpty ? nil : value }

    private static var escapedMarker: String { NSRegularExpression.escapedTemplate(for: marker) }

    private static func cleanSecrets(_ secrets: [String]) -> [String] {
        secrets.map(trim).filter { $0.unicodeScalars.count >= 4 }.sorted { $0.unicodeScalars.count > $1.unicodeScalars.count }
    }

    private static func replaceSecrets(_ text: String, _ secrets: [String]) -> String {
        var value = text
        for secret in cleanSecrets(secrets) { value = value.replacingOccurrences(of: secret, with: marker) }
        return value
    }

    private static func stripURL(_ match: String) -> String {
        guard let separator = match.range(of: "://") else { return match }
        var rest = String(match[separator.upperBound...])
        if let cut = rest.firstIndex(where: { $0 == "?" || $0 == "#" }) { rest = String(rest[..<cut]) }
        let slash = rest.firstIndex(of: "/") ?? rest.endIndex
        var authority = String(rest[..<slash])
        if let at = authority.lastIndex(of: "@") { authority = String(authority[authority.index(after: at)...]) }
        return String(match[..<separator.upperBound]) + authority + String(rest[slash...])
    }

    private static func replace(_ expression: NSRegularExpression, in text: String, _ transform: (String) -> String) -> String {
        let source = text as NSString
        var output = ""
        var last = 0
        for match in expression.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            output += source.substring(with: NSRange(location: last, length: match.range.location - last))
            output += transform(source.substring(with: match.range))
            last = match.range.location + match.range.length
        }
        output += source.substring(from: last)
        return output
    }

    private static func isTrimmed(_ scalar: Unicode.Scalar) -> Bool { scalar == " " || scalar == "\u{00A0}" || scalar == "\u{3000}" }

    static func trim(_ text: String) -> String {
        let scalars = Array(text.unicodeScalars)
        guard let start = scalars.firstIndex(where: { !isTrimmed($0) }), let end = scalars.lastIndex(where: { !isTrimmed($0) }) else { return "" }
        return String(String.UnicodeScalarView(scalars[start...end]))
    }

    static func truncate(_ text: String, limit: Int) -> String {
        let scalars = Array(text.unicodeScalars)
        guard scalars.count > limit else { return text }
        return String(String.UnicodeScalarView(scalars.prefix(limit - 1))) + "…"
    }
}

private extension Character {
    var isASCIILetterChar: Bool { isASCII && isLetter }
    var isASCIIDigitChar: Bool { isASCII && isNumber }
}

private extension Unicode.Scalar {
    var isASCIILetter: Bool { ("a"..."z").contains(self) || ("A"..."Z").contains(self) }
    var isASCIIDigit: Bool { ("0"..."9").contains(self) }
}

/// `<root>/logs/errors-YYYY-MM-DD.jsonl` (UTC day): directory 0700, files 0600, appended on one serial queue.
/// Keeps 30 days, at most `dailyLimit` bytes per day file and `totalLimit` bytes in all.
final class ErrorLogStore: @unchecked Sendable {
    static let retentionDays = 30
    static let readLimit = 500
    static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("logs", isDirectory: true)
    }
    static let shared = ErrorLogStore()

    let directory: URL
    let dailyLimit: Int
    let totalLimit: Int
    private let clock: () -> Date
    private let appVersion: String
    private let queue = DispatchQueue(label: "recorder.error-log")
    private var lastDay: String?
    private var cachedCount: Int?
    /// Called on the main queue after an append or clear changes the log.
    var onChange: (() -> Void)?

    init(directory: URL = ErrorLogStore.defaultDirectory, clock: @escaping () -> Date = Date.init,
         appVersion: String = ErrorLogStore.bundleVersion, dailyLimit: Int = 512 * 1024, totalLimit: Int = 4 * 1024 * 1024) {
        self.directory = directory; self.clock = clock; self.appVersion = appVersion
        self.dailyLimit = dailyLimit; self.totalLimit = totalLimit
        queue.async { self.prune() }
    }

    static var bundleVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    }

    func record(_ event: ErrorLogEvent) {
        let date = clock()
        guard let entry = ErrorLogEntry(event, date: date, appVersion: appVersion) else { return }
        queue.async {
            if self.write(entry, date: date) { self.changed() }
        }
    }

    /// Prunes (the viewer opening is a pruning point), then returns the newest entries first.
    func entries(limit: Int = ErrorLogStore.readLimit, completion: @escaping ([ErrorLogEntry]) -> Void) {
        queue.async {
            let entries = self.readEntries(limit: limit)
            DispatchQueue.main.async { completion(entries) }
        }
    }

    func count(completion: @escaping (Int) -> Void) {
        queue.async {
            let count = self.countEntries()
            DispatchQueue.main.async { completion(count) }
        }
    }

    func clear(completion: (() -> Void)? = nil) {
        queue.async {
            for file in self.logFiles() { try? FileManager.default.removeItem(at: file.url) }
            self.cachedCount = nil
            DispatchQueue.main.async { completion?(); self.onChange?() }
        }
    }

    // Synchronous forms for tests and the queue itself.
    func flush() { queue.sync {} }
    func readEntriesNow(limit: Int = ErrorLogStore.readLimit) -> [ErrorLogEntry] { queue.sync { readEntries(limit: limit) } }
    func pruneNow() { queue.sync { prune() } }

    private func changed() {
        DispatchQueue.main.async { self.onChange?() }
    }

    private static func day(_ date: Date) -> String { String(ErrorLogEntry.timestamp(date).prefix(10)) }
    private func fileURL(day: String) -> URL { directory.appendingPathComponent("errors-\(day).jsonl") }

    private func write(_ entry: ErrorLogEntry, date: Date) -> Bool {
        let day = Self.day(date)
        if lastDay != day { prune(); lastDay = day }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard var line = try? encoder.encode(entry) else { return false }
        line.append(0x0A)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            var folder = directory
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try folder.setResourceValues(values)
        } catch { return false }
        let url = fileURL(day: day)
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        guard size + line.count <= dailyLimit else { return false }
        let fd = open(url.path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        fchmod(fd, 0o600)
        let written = line.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, line.count) }
        guard written == line.count else { return false }
        cachedCount = cachedCount.map { $0 + 1 }
        enforceTotal(keeping: day)
        return true
    }

    private struct LogFile { let url: URL; let day: String; let size: Int }

    private func logFiles() -> [LogFile] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return [] }
        return names.compactMap { name -> LogFile? in
            guard name.count == 23, name.hasPrefix("errors-"), name.hasSuffix(".jsonl") else { return nil }
            let day = String(name.dropFirst(7).prefix(10))
            guard day.range(of: "^[0-9]{4}-[0-9]{2}-[0-9]{2}$", options: .regularExpression) != nil else { return nil }
            let url = directory.appendingPathComponent(name)
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
            return LogFile(url: url, day: day, size: size)
        }.sorted { $0.day < $1.day }
    }

    /// Deletes day files older than the retention window, then enforces the total size cap.
    private func prune() {
        let today = clock()
        guard let oldest = Calendar.utc.date(byAdding: .day, value: -(Self.retentionDays - 1), to: today) else { return }
        let cutoff = Self.day(oldest)
        var removed = false
        for file in logFiles() where file.day < cutoff {
            try? FileManager.default.removeItem(at: file.url); removed = true
        }
        if enforceTotal(keeping: Self.day(today)) { removed = true }
        if removed { cachedCount = nil; changed() }
    }

    @discardableResult
    private func enforceTotal(keeping day: String) -> Bool {
        var files = logFiles()
        var total = files.reduce(0) { $0 + $1.size }
        var removed = false
        while total > totalLimit, let oldest = files.first, oldest.day != day {
            try? FileManager.default.removeItem(at: oldest.url)
            total -= oldest.size; files.removeFirst(); removed = true
        }
        if removed { cachedCount = nil }
        return removed
    }

    private func lines(_ file: LogFile) -> [Substring] {
        guard let data = FileManager.default.contents(atPath: file.url.path), let text = String(data: data, encoding: .utf8) else { return [] }
        return text.split(separator: "\n", omittingEmptySubsequences: true)
    }

    private func readEntries(limit: Int) -> [ErrorLogEntry] {
        prune()
        let decoder = JSONDecoder()
        var result: [ErrorLogEntry] = []
        for file in logFiles().reversed() {
            for line in lines(file).reversed() {
                guard let entry = try? decoder.decode(ErrorLogEntry.self, from: Data(line.utf8)), let clean = entry.resanitized() else { continue }
                result.append(clean)
                if result.count >= limit { return result }
            }
        }
        return result
    }

    private func countEntries() -> Int {
        if let cachedCount { return cachedCount }
        let count = logFiles().reduce(0) { $0 + lines($1).count }
        cachedCount = count
        return count
    }
}

private extension Calendar {
    static let utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()
}
