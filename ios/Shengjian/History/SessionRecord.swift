import Foundation

// Adapted from the macOS SessionStore. Keep the v1 wire format compatible with Android and macOS.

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
/// shared with the Android app. Readers ignore unknown fields.
struct SessionRecord: Codable, Equatable, Identifiable {
    static let schemaVersion = 1

    struct Segment: Codable, Equatable {
        static let audioMimeType = "audio/mp4"

        var startedAtMs: Int64
        var endedAtMs: Int64?
        var targetLanguage: String?
        /// `live_translate`, `hy_local`, `local_asr`, `api_asr` or `streaming_asr`.
        var mode: String
        var audioFile: String?
        var audioDurationMs: Int64?
        var audioMime: String?

        var hasValidAudio: Bool {
            guard let audioFile, !audioFile.isEmpty,
                  let audioDurationMs, audioDurationMs > 0 else { return false }
            return true
        }

        enum CodingKeys: String, CodingKey {
            case startedAtMs = "started_at_ms"
            case endedAtMs = "ended_at_ms"
            case targetLanguage = "target_language"
            case mode
            case audioFile = "audio_file"
            case audioDurationMs = "audio_duration_ms"
            case audioMime = "audio_mime"
        }
        init(startedAtMs: Int64, endedAtMs: Int64? = nil, targetLanguage: String?, mode: String,
             audioFile: String? = nil, audioDurationMs: Int64? = nil, audioMime: String? = nil) {
            self.startedAtMs = startedAtMs; self.endedAtMs = endedAtMs
            self.targetLanguage = targetLanguage; self.mode = mode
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
        // Core optional values are written as explicit nulls, while v1 audio fields are omitted when nil.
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

    static func decode(_ data: Data) throws -> SessionRecord { try JSONDecoder().decode(SessionRecord.self, from: data) }
    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    static func relativeAudioPath(sessionID: String, segmentIndex: Int) -> String {
        "audio/\(sessionID)/seg-\(segmentIndex).m4a"
    }

    var hasAudio: Bool { segments.contains { $0.hasValidAudio } }
    var hasContent: Bool { rows.contains { $0.kind == .text } || hasAudio }
    var totalAudioDurationMs: Int64 {
        segments.reduce(0) { $0 + ($1.hasValidAudio ? ($1.audioDurationMs ?? 0) : 0) }
    }
}

/// App-private files, atomically replaced, excluded from backup, accessible during background recording.
/// Unreadable, corrupt or newer-version files are skipped, never deleted (except by `deleteAll`).
struct SessionStore: Sendable {
    let directory: URL

    static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("sessions", isDirectory: true)
    }

    init(directory: URL = SessionStore.defaultDirectory) { self.directory = directory }

    var audioRoot: URL { directory.appendingPathComponent("audio", isDirectory: true) }

    private func url(for id: String) -> URL { directory.appendingPathComponent(id + ".json") }

    func audioDirectory(for id: String) -> URL? {
        guard SessionRecord.isValidID(id) else { return nil }
        return audioRoot.appendingPathComponent(id, isDirectory: true)
    }

    func segmentAudioURL(for id: String, segment: Int) -> URL? {
        guard segment >= 0, let dir = audioDirectory(for: id) else { return nil }
        return dir.appendingPathComponent("seg-\(segment).m4a", isDirectory: false)
    }

    /// Resolves a relative path from `Segment.audioFile` strictly inside `sessions/audio/<id>/`.
    /// Rejects path traversal (`..`), absolute paths, backslashes, wrong session IDs, and symlink escapes.
    func resolveAudioURL(for id: String, relativePath: String) -> URL? {
        guard SessionRecord.isValidID(id),
              !relativePath.isEmpty,
              !relativePath.hasPrefix("/"),
              !relativePath.contains("\\"),
              !relativePath.contains("\0") else { return nil }
        let components = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard components.count == 3,
              components[0] == "audio",
              components[1] == Substring(id) else { return nil }
        let fileName = String(components[2])
        guard !fileName.isEmpty, fileName != ".", fileName != ".." else { return nil }

        let base = directory.standardizedFileURL.resolvingSymlinksInPath()
        let expectedDir = base
            .appendingPathComponent("audio", isDirectory: true)
            .appendingPathComponent(id, isDirectory: true)
            .standardizedFileURL
        let candidate = expectedDir.appendingPathComponent(fileName, isDirectory: false).standardizedFileURL
        guard candidate.deletingLastPathComponent().path == expectedDir.path,
              candidate.path.hasPrefix(expectedDir.path + "/") else { return nil }
        if FileManager.default.fileExists(atPath: candidate.path) {
            let resolvedDir = expectedDir.resolvingSymlinksInPath().path
            let resolvedCandidate = candidate.resolvingSymlinksInPath().path
            guard resolvedCandidate.hasPrefix(resolvedDir + "/") else { return nil }
        }
        return candidate
    }

    func ensureDirectoryExcludedFromBackup(_ folderURL: URL) throws {
        var folder = folderURL
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
    }

    func ensureAudioDirectory(for id: String) throws -> URL {
        guard let sessionDir = audioDirectory(for: id) else {
            throw SessionRecord.DecodeError.invalid("id")
        }
        try ensureDirectoryExcludedFromBackup(directory)
        try ensureDirectoryExcludedFromBackup(audioRoot)
        try ensureDirectoryExcludedFromBackup(sessionDir)
        return sessionDir
    }

    static func applyAudioFileProtection(to fileURL: URL) {
        #if os(iOS)
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: fileURL.path
        )
        #endif
        var mutable = fileURL
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutable.setResourceValues(values)
    }

    /// Valid sessions, most recently updated first.
    func list() -> [SessionRecord] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return [] }
        return names.filter { $0.hasSuffix(".json") }.compactMap { name in
            load(id: String(name.dropLast(5)))
        }.sorted { $0.updatedAtMs == $1.updatedAtMs ? $0.id < $1.id : $0.updatedAtMs > $1.updatedAtMs }
    }

    func load(id: String) -> SessionRecord? {
        guard SessionRecord.isValidID(id), let data = try? Data(contentsOf: url(for: id)),
              let file = try? SessionRecord.decode(data), file.id == id else { return nil }
        return file
    }

    func save(_ file: SessionRecord) throws {
        guard SessionRecord.isValidID(file.id) else { throw SessionRecord.DecodeError.invalid("id") }
        try ensureDirectoryExcludedFromBackup(directory)
        try file.encoded().write(to: url(for: file.id), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    func delete(id: String) throws {
        guard SessionRecord.isValidID(id) else { return }
        do { try FileManager.default.removeItem(at: url(for: id)) }
        catch CocoaError.fileNoSuchFile {}
        if let audioDir = audioDirectory(for: id) {
            do { try FileManager.default.removeItem(at: audioDir) }
            catch CocoaError.fileNoSuchFile {}
        }
    }

    /// Removes every session file, including ones this version cannot read, along with all local audio.
    func deleteAll() throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: audioRoot.path) {
            do { try fm.removeItem(at: audioRoot) }
            catch CocoaError.fileNoSuchFile {}
        }
        let names: [String]
        do { names = try fm.contentsOfDirectory(atPath: directory.path) }
        catch CocoaError.fileReadNoSuchFile { return }
        for name in names where name.hasSuffix(".json") || name.hasSuffix(".tmp") {
            try fm.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    /// Total bytes occupied by files under `sessions/audio/`.
    func totalAudioBytes() -> Int64 {
        let fm = FileManager.default
        guard fm.fileExists(atPath: audioRoot.path),
              let enumerator = fm.enumerator(
                at: audioRoot,
                includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                options: []
              ) else { return 0 }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true,
                  let size = values.fileSize else { continue }
            total += Int64(size)
        }
        return total
    }

    /// Deletes all files under `sessions/audio/`, clears the 3 audio fields in every session JSON,
    /// and removes any session JSON that has no text rows left. Returns the set of removed session IDs.
    @discardableResult
    func clearAllAudio() throws -> Set<String> {
        let fm = FileManager.default
        if fm.fileExists(atPath: audioRoot.path) {
            do { try fm.removeItem(at: audioRoot) }
            catch CocoaError.fileNoSuchFile {}
        }
        var removedIDs = Set<String>()
        for var record in list() {
            let hadAudioFields = record.segments.contains {
                $0.audioFile != nil || $0.audioDurationMs != nil || $0.audioMime != nil
            }
            guard hadAudioFields else { continue }
            for idx in record.segments.indices {
                record.segments[idx].audioFile = nil
                record.segments[idx].audioDurationMs = nil
                record.segments[idx].audioMime = nil
            }
            if !record.hasContent {
                do { try fm.removeItem(at: url(for: record.id)) }
                catch CocoaError.fileNoSuchFile {}
                removedIDs.insert(record.id)
            } else {
                if !record.titleEdited {
                    record.title = SessionExport.defaultTitle(
                        createdAtMs: record.createdAtMs,
                        rows: record.rows,
                        hasAudio: false
                    )
                }
                try save(record)
            }
        }
        return removedIDs
    }
}

/// Sidebar groups by last update: 今天 / 昨天 / 7 天内 / 更早.
enum SessionGroup: Int, CaseIterable {
    case today, yesterday, week, earlier

    var title: String { tr(["today", "yesterday", "last_week", "earlier"][rawValue]) }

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
