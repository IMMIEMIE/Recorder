import Foundation

/// Optional v1 fields shared by a transcript and its stored row. Codable puts them at row level.
struct SessionRowLanguages: Codable, Equatable {
    var target: String?
    var source: String?
    var speaker: String?
    var languageSwitch: String?
    enum CodingKeys: String, CodingKey {
        case target = "target_language", source = "source_language", speaker, languageSwitch = "language_switch"
    }
    var switchMarker: String? {
        guard let languageSwitch else { return nil }
        let name = SessionExport.clean(languageSwitch)
        return name.isEmpty ? nil : "译文语言已切换为 " + name
    }
    var speakerPrefix: String {
        switch speaker {
        case "A": return "A："
        case "B": return "B："
        case "unknown": return "未识别："
        default: return ""
        }
    }
}

/// Session file v1 (docs/SESSIONS.md). One finished-text record per conversation; the format is
/// shared with the Android and iOS apps. Readers ignore unknown fields.
struct SessionFile: Codable, Equatable, Identifiable {
    static let schemaVersion = 1
    static let audioMimeType = "audio/mp4"

    struct Segment: Codable, Equatable {
        var startedAtMs: Int64
        var endedAtMs: Int64?
        var targetLanguage: String?
        /// `live_translate`, `hy_local`, `local_asr`, `api_asr` or `streaming_asr`.
        var mode: String
        /// Relative path under `sessions/`, formatted as `audio/<sessionId>/seg-<index>.m4a`.
        var audioFile: String?
        /// Actual duration of the recorded segment audio in milliseconds (> 0 when valid).
        var audioDurationMs: Int64?
        /// Audio MIME type (`audio/mp4`).
        var audioMime: String?

        var hasAudio: Bool {
            guard let audioFile, !audioFile.isEmpty, let audioDurationMs, audioDurationMs > 0 else { return false }
            return true
        }

        enum CodingKeys: String, CodingKey {
            case startedAtMs = "started_at_ms", endedAtMs = "ended_at_ms", targetLanguage = "target_language", mode
            case audioFile = "audio_file", audioDurationMs = "audio_duration_ms", audioMime = "audio_mime"
        }
        init(startedAtMs: Int64, endedAtMs: Int64? = nil, targetLanguage: String?, mode: String,
             audioFile: String? = nil, audioDurationMs: Int64? = nil, audioMime: String? = nil) {
            self.startedAtMs = startedAtMs; self.endedAtMs = endedAtMs; self.targetLanguage = targetLanguage; self.mode = mode
            self.audioFile = audioFile; self.audioDurationMs = audioDurationMs; self.audioMime = audioMime
        }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            startedAtMs = try c.decode(Int64.self, forKey: .startedAtMs)
            endedAtMs = try c.decodeIfPresent(Int64.self, forKey: .endedAtMs)
            targetLanguage = try c.decodeIfPresent(String.self, forKey: .targetLanguage)
            mode = try c.decode(String.self, forKey: .mode)
            audioFile = try c.decodeIfPresent(String.self, forKey: .audioFile)
            audioDurationMs = try c.decodeIfPresent(Int64.self, forKey: .audioDurationMs)
            audioMime = try c.decodeIfPresent(String.self, forKey: .audioMime)
        }
        // Optional v1 core values are written as explicit nulls, as the spec shows; audio fields are optional extensions.
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(startedAtMs, forKey: .startedAtMs)
            try c.encode(endedAtMs, forKey: .endedAtMs)
            try c.encode(targetLanguage, forKey: .targetLanguage)
            try c.encode(mode, forKey: .mode)
            try c.encodeIfPresent(audioFile, forKey: .audioFile)
            try c.encodeIfPresent(audioDurationMs, forKey: .audioDurationMs)
            try c.encodeIfPresent(audioMime, forKey: .audioMime)
        }
    }

    struct Row: Codable, Equatable {
        enum Kind: String, Codable { case text, `break` }
        var segment: Int
        var kind: Kind
        var offsetMs: Int64
        var source: String
        var translation: String
        var languages: SessionRowLanguages

        enum CodingKeys: String, CodingKey { case segment, kind, offsetMs = "offset_ms", source, translation }
        init(segment: Int, kind: Kind = .text, offsetMs: Int64, source: String, translation: String,
             languages: SessionRowLanguages = .init()) {
            self.languages = languages
            self.segment = segment; self.kind = kind; self.offsetMs = offsetMs; self.source = source; self.translation = translation
        }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            languages = try SessionRowLanguages(from: decoder)
            segment = try c.decode(Int.self, forKey: .segment)
            kind = try c.decode(Kind.self, forKey: .kind)
            offsetMs = try c.decodeIfPresent(Int64.self, forKey: .offsetMs) ?? 0
            source = try c.decodeIfPresent(String.self, forKey: .source) ?? ""
            translation = try c.decodeIfPresent(String.self, forKey: .translation) ?? ""
        }

        func encode(to encoder: Encoder) throws {
            try languages.encode(to: encoder)
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(segment, forKey: .segment)
            try c.encode(kind, forKey: .kind)
            try c.encode(offsetMs, forKey: .offsetMs)
            try c.encode(source, forKey: .source)
            try c.encode(translation, forKey: .translation)
        }
    }

    var id: String
    var title: String
    var titleEdited: Bool
    var createdAtMs: Int64
    var updatedAtMs: Int64
    var segments: [Segment]
    var rows: [Row]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version", id, title, titleEdited = "title_edited",
             createdAtMs = "created_at_ms", updatedAtMs = "updated_at_ms", segments, rows
    }

    enum DecodeError: Error { case unsupportedVersion(Int), invalid(String) }

    init(id: String, title: String, titleEdited: Bool = false, createdAtMs: Int64, updatedAtMs: Int64,
         segments: [Segment] = [], rows: [Row] = []) {
        self.id = id; self.title = title; self.titleEdited = titleEdited
        self.createdAtMs = createdAtMs; self.updatedAtMs = updatedAtMs; self.segments = segments; self.rows = rows
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let version = try c.decode(Int.self, forKey: .schemaVersion)
        guard version == Self.schemaVersion else { throw DecodeError.unsupportedVersion(version) }
        id = try c.decode(String.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        titleEdited = try c.decodeIfPresent(Bool.self, forKey: .titleEdited) ?? false
        createdAtMs = try c.decode(Int64.self, forKey: .createdAtMs)
        updatedAtMs = try c.decode(Int64.self, forKey: .updatedAtMs)
        segments = try c.decode([Segment].self, forKey: .segments)
        rows = try c.decode([Row].self, forKey: .rows)
        guard Self.isValidID(id) else { throw DecodeError.invalid("id") }
        var duration: Int64 = 0
        for (index, segment) in segments.enumerated() {
            if let path = segment.audioFile, path != Self.audioRelativePath(sessionID: id, segmentIndex: index) {
                throw DecodeError.invalid("audio_file")
            }
            if segment.hasAudio, let ms = segment.audioDurationMs {
                guard duration <= Int64.max - ms else { throw DecodeError.invalid("audio_duration_ms") }
                duration += ms
            }
        }
        // Exports look up each row's segment; a dangling index is treated as a corrupt file.
        guard rows.allSatisfy({ segments.indices.contains($0.segment) }) else { throw DecodeError.invalid("segment") }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(Self.schemaVersion, forKey: .schemaVersion)
        try c.encode(id, forKey: .id)
        try c.encode(title, forKey: .title)
        try c.encode(titleEdited, forKey: .titleEdited)
        try c.encode(createdAtMs, forKey: .createdAtMs)
        try c.encode(updatedAtMs, forKey: .updatedAtMs)
        try c.encode(segments, forKey: .segments)
        try c.encode(rows, forKey: .rows)
    }

    /// Lowercase UUIDs only: the id is also the file name, so nothing else may reach the file system.
    static func isValidID(_ id: String) -> Bool {
        UUID(uuidString: id) != nil && id == id.lowercased() && id.count == 36
    }
    static func newID() -> String { UUID().uuidString.lowercased() }
    static func nowMs(_ date: Date = Date()) -> Int64 { Int64((date.timeIntervalSince1970 * 1000).rounded(.down)) }
    static func audioRelativePath(sessionID: String, segmentIndex: Int) -> String {
        "audio/\(sessionID)/seg-\(segmentIndex).m4a"
    }

    static func decode(_ data: Data) throws -> SessionFile { try JSONDecoder().decode(SessionFile.self, from: data) }
    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    var hasAudio: Bool { segments.contains { $0.hasAudio } }
    var hasContent: Bool { rows.contains { $0.kind == .text } || hasAudio }
    var totalAudioDurationMs: Int64 {
        segments.reduce(0) { $0 + ($1.hasAudio ? ($1.audioDurationMs ?? 0) : 0) }
    }
}

/// `~/Library/Application Support/LocalRecorder/sessions/<id>.json` and `sessions/audio/<id>/seg-<index>.m4a`:
/// directories 0700, files 0600, atomic writes.
/// Unreadable, corrupt or newer-version files are skipped, never deleted (except by `deleteAll`).
struct SessionStore {
    let directory: URL

    static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LocalRecorder", isDirectory: true)
            .appendingPathComponent("sessions", isDirectory: true)
    }

    init(directory: URL = SessionStore.defaultDirectory) { self.directory = directory }

    var audioRoot: URL { directory.appendingPathComponent("audio", isDirectory: true) }

    func sessionFileURL(for id: String) -> URL { directory.appendingPathComponent(id + ".json") }

    static func isSymlink(_ url: URL) -> Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil
    }

    var safeAudioRoot: Bool { !Self.isSymlink(directory) && !Self.isSymlink(audioRoot) }

    func audioDirectory(for id: String) -> URL? {
        guard SessionFile.isValidID(id) else { return nil }
        return audioRoot.appendingPathComponent(id, isDirectory: true)
    }

    func segmentAudioURL(for id: String, segment: Int) -> URL? {
        guard segment >= 0, let dir = audioDirectory(for: id) else { return nil }
        return dir.appendingPathComponent("seg-\(segment).m4a")
    }

    /// Resolves a segment's relative `audio_file` path while enforcing that it stays strictly inside
    /// `sessions/audio/<id>/` (rejects `..`, nested paths, absolute paths, and cross-session paths).
    func resolveAudioURL(for id: String, relativePath: String) -> URL? {
        guard safeAudioRoot, let dir = audioDirectory(for: id), !Self.isSymlink(dir),
              let name = relativePath.split(separator: "/").last,
              name.hasPrefix("seg-"), name.hasSuffix(".m4a"),
              let index = Int(name.dropFirst(4).dropLast(4)), index >= 0,
              relativePath == SessionFile.audioRelativePath(sessionID: id, segmentIndex: index),
              let url = segmentAudioURL(for: id, segment: index), !Self.isSymlink(url) else { return nil }
        return url
    }

    @discardableResult
    func prepareAudioDirectory(for id: String) throws -> URL {
        guard safeAudioRoot, let dir = audioDirectory(for: id), !Self.isSymlink(dir) else {
            throw SessionFile.DecodeError.invalid("id")
        }
        try prepareDirectory()
        try FileManager.default.createDirectory(at: audioRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: audioRoot.path)
        var root = audioRoot
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try root.setResourceValues(values)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        return dir
    }

    /// Valid sessions, most recently updated first.
    func list() -> [SessionFile] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return [] }
        return names.filter { $0.hasSuffix(".json") }.compactMap { name in
            load(id: String(name.dropLast(5)))
        }.sorted { $0.updatedAtMs == $1.updatedAtMs ? $0.id < $1.id : $0.updatedAtMs > $1.updatedAtMs }
    }

    func load(id: String) -> SessionFile? {
        guard SessionFile.isValidID(id), !Self.isSymlink(directory), !Self.isSymlink(sessionFileURL(for: id)),
              let data = try? Data(contentsOf: sessionFileURL(for: id)),
              let file = try? SessionFile.decode(data), file.id == id else { return nil }
        return file
    }

    func save(_ file: SessionFile) throws {
        guard SessionFile.isValidID(file.id) else { throw SessionFile.DecodeError.invalid("id") }
        try prepareDirectory()
        let data = try file.encoded()
        let target = sessionFileURL(for: file.id)
        let temporary = directory.appendingPathComponent(".\(file.id).\(UUID().uuidString).tmp")
        guard FileManager.default.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        // createFile's mode is subject to the umask; make sure it is exactly 0600 before the rename publishes it.
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
        if Darwin.rename(temporary.path, target.path) != 0 {
            let code = errno
            try? FileManager.default.removeItem(at: temporary)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }

    @discardableResult
    func rename(id: String, title: String, nowMs: Int64 = SessionFile.nowMs()) throws -> SessionFile? {
        guard var file = load(id: id) else { return nil }
        file.title = title; file.titleEdited = true; file.updatedAtMs = max(file.updatedAtMs, nowMs)
        try save(file)
        return file
    }

    func delete(id: String) throws {
        guard SessionFile.isValidID(id) else { return }
        guard !Self.isSymlink(directory) else { throw SessionFile.DecodeError.invalid("directory") }
        // Remove audio first so recovery cannot resurrect a deleted session if the process exits here.
        if safeAudioRoot, let audioDir = audioDirectory(for: id) {
            do { try FileManager.default.removeItem(at: audioDir) }
            catch CocoaError.fileNoSuchFile {}
        }
        do { try FileManager.default.removeItem(at: sessionFileURL(for: id)) }
        catch CocoaError.fileNoSuchFile {}
    }

    /// Removes every session file and all recorded local audio, including session files this version cannot read.
    func deleteAll() throws {
        guard !Self.isSymlink(directory) else { throw SessionFile.DecodeError.invalid("directory") }
        do { try FileManager.default.removeItem(at: audioRoot) }
        catch CocoaError.fileNoSuchFile {}
        if let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) {
            for name in names where name.hasSuffix(".json") || name.hasSuffix(".tmp") {
                try FileManager.default.removeItem(at: directory.appendingPathComponent(name))
            }
        }
    }

    /// Total disk usage in bytes under `sessions/audio/`.
    func totalAudioBytes() -> Int64 {
        guard safeAudioRoot, FileManager.default.fileExists(atPath: audioRoot.path),
              let enumerator = FileManager.default.enumerator(
                at: audioRoot,
                includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                options: []
              ) else { return 0 }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true, let size = values.fileSize else { continue }
            total += Int64(size)
        }
        return total
    }

    /// Deletes all recorded local audio under `sessions/audio/` and clears segment audio fields across all
    /// readable session JSON files. Pure-audio sessions (no text rows left) are deleted and their IDs returned.
    @discardableResult
    func clearAllAudio() throws -> Set<String> {
        guard !Self.isSymlink(directory) else { throw SessionFile.DecodeError.invalid("directory") }
        do { try FileManager.default.removeItem(at: audioRoot) }
        catch CocoaError.fileNoSuchFile {}
        var removedIDs: Set<String> = []
        for var file in list() {
            var modified = false
            for idx in file.segments.indices {
                if file.segments[idx].audioFile != nil
                    || file.segments[idx].audioDurationMs != nil
                    || file.segments[idx].audioMime != nil {
                    file.segments[idx].audioFile = nil
                    file.segments[idx].audioDurationMs = nil
                    file.segments[idx].audioMime = nil
                    modified = true
                }
            }
            if !file.hasContent {
                try delete(id: file.id)
                removedIDs.insert(file.id)
            } else if modified {
                try save(file)
            }
        }
        return removedIDs
    }

    private func prepareDirectory() throws {
        guard !Self.isSymlink(directory) else { throw SessionFile.DecodeError.invalid("directory") }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    }
}

/// Sidebar groups by last update: 今天 / 昨天 / 7 天内 / 更早.
enum SessionGroup: Int, CaseIterable, Comparable {
    case today, yesterday, week, earlier

    var title: String { ["今天", "昨天", "7 天内", "更早"][rawValue] }
    static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }

    /// "7 天内" covers the five calendar days before yesterday (seven days including today).
    static func of(updatedAtMs: Int64, now: Date = Date(), calendar: Calendar = .current) -> SessionGroup {
        let date = Date(timeIntervalSince1970: Double(updatedAtMs) / 1000)
        let today = calendar.startOfDay(for: now)
        if date >= today { return .today }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: today), date >= yesterday { return .yesterday }
        if let week = calendar.date(byAdding: .day, value: -6, to: today), date >= week { return .week }
        return .earlier
    }
}

struct SessionSummary: Identifiable, Equatable {
    var id: String
    var title: String
    var createdAtMs: Int64
    var updatedAtMs: Int64
    var hasAudio: Bool
    var totalAudioDurationMs: Int64
    init(_ file: SessionFile) {
        id = file.id; title = file.title; createdAtMs = file.createdAtMs; updatedAtMs = file.updatedAtMs
        hasAudio = file.hasAudio; totalAudioDurationMs = file.totalAudioDurationMs
    }
}

/// All session reads and writes go through here. With persistence off (or no store, as in tests) changes stay
/// in memory for this run only; existing files can still be read, exported and deleted, but nothing is written.
final class SessionLibrary {
    private let store: SessionStore?
    var persist: Bool
    private var memory: [String: SessionFile] = [:]
    private var disk: [String: SessionSummary] = [:]
    private(set) var summaries: [SessionSummary] = []

    init(store: SessionStore?, persist: Bool) {
        self.store = store; self.persist = persist
        reload()
    }

    var writesToDisk: Bool { persist && store != nil }
    var audioStore: SessionStore? { store }

    func resolveAudioURL(for id: String, relativePath: String) -> URL? {
        store?.resolveAudioURL(for: id, relativePath: relativePath)
    }

    func totalAudioBytes() -> Int64 {
        store?.totalAudioBytes() ?? 0
    }

    func reload() {
        disk = Dictionary(uniqueKeysWithValues: (store?.list() ?? []).map { ($0.id, SessionSummary($0)) })
        publish()
    }

    private func publish() {
        var all = disk
        for (id, file) in memory { all[id] = SessionSummary(file) }
        summaries = all.values.sorted { $0.updatedAtMs == $1.updatedAtMs ? $0.id < $1.id : $0.updatedAtMs > $1.updatedAtMs }
    }

    func load(id: String) -> SessionFile? { memory[id] ?? store?.load(id: id) }
    func contains(id: String) -> Bool { memory[id] != nil || disk[id] != nil }

    func save(_ file: SessionFile) throws {
        if writesToDisk, let store {
            try store.save(file)
            memory[file.id] = nil; disk[file.id] = SessionSummary(file)
        } else { memory[file.id] = file }
        publish()
    }

    @discardableResult
    func rename(id: String, title: String) throws -> SessionFile? {
        guard var file = load(id: id) else { return nil }
        file.title = title; file.titleEdited = true; file.updatedAtMs = max(file.updatedAtMs, SessionFile.nowMs())
        try save(file)
        return file
    }

    /// Deleting is allowed with persistence off: it only removes data.
    func delete(id: String) throws {
        memory[id] = nil; disk[id] = nil
        defer { publish() }
        try store?.delete(id: id)
    }

    func deleteAll() throws {
        memory.removeAll(); disk.removeAll()
        defer { publish() }
        try store?.deleteAll()
    }

    /// Clears all local audio files while keeping text transcripts; returns IDs of pure-audio sessions removed.
    @discardableResult
    func clearAllAudio() throws -> Set<String> {
        var removed = try store?.clearAllAudio() ?? []
        for (id, var file) in memory {
            for idx in file.segments.indices {
                file.segments[idx].audioFile = nil
                file.segments[idx].audioDurationMs = nil
                file.segments[idx].audioMime = nil
            }
            if !file.hasContent {
                memory[id] = nil
                removed.insert(id)
            } else {
                memory[id] = file
            }
        }
        reload()
        return removed
    }
}
