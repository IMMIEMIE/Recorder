import AVFoundation
import Foundation

struct Failure: Error, CustomStringConvertible { let description: String }
var checks = 0
func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    checks += 1
    if !condition() { throw Failure(description: message) }
}
func mode(_ path: String) -> Int {
    ((try? FileManager.default.attributesOfItem(atPath: path)[.posixPermissions]) as? NSNumber)?.intValue ?? -1
}

/// Generates 16 kHz mono PCM16 sine wave data of `durationSeconds`.
func sinePCM16(durationSeconds: Double, frequency: Double = 440.0) -> Data {
    let sampleCount = Int((durationSeconds * 16000.0).rounded())
    var data = Data(capacity: sampleCount * 2)
    for i in 0..<sampleCount {
        let phase = 2.0 * Double.pi * frequency * Double(i) / 16000.0
        var sample = Int16((sin(phase) * 12000.0).rounded()).littleEndian
        withUnsafeBytes(of: &sample) { data.append(contentsOf: $0) }
    }
    return data
}

@main struct SessionTests {
    static let fixtures = URL(fileURLWithPath: "tests/fixtures/session_export")
    static let shanghai = TimeZone(identifier: "Asia/Shanghai")!

    static func main() async throws {
        do {
            try exports()
            try referenceCases()
            try store()
            try groups()
            try audioSchemaAndSecurity()
            try await audioRecordingMergeAndRecovery()
            try audioTimelineAndStorageCleanup()
            print("session tests passed (\(checks) checks)")
        } catch {
            FileHandle.standardError.write(Data("FAIL: \(error)\n".utf8))
            exit(1)
        }
    }

    static func exports() throws {
        let session = try SessionFile.decode(Data(contentsOf: fixtures.appendingPathComponent("session.json")))
        try check(session.segments.count == 2 && session.rows.count == 9 && session.rows[4].kind == .break, "fixture decodes, unknown field ignored")
        try check(session.segments[0].targetLanguage == "zh" && session.segments[1].mode == "live_translate", "segment fields")
        try check(!session.hasAudio && session.hasContent && session.totalAudioDurationMs == 0, "legacy fixture has no audio")
        for content in SessionExportContent.allCases {
            for format in SessionExportFormat.allCases {
                let name = "\(content.rawValue).\(format.fileExtension)"
                let expected = try Data(contentsOf: fixtures.appendingPathComponent("expected/\(name)"))
                let actual = Data(SessionExport.render(session, format: format, content: content, zone: shanghai).utf8)
                if actual != expected {
                    FileHandle.standardError.write(Data("--- \(name) actual:\n".utf8) + actual)
                }
                try check(actual == expected, "export \(name) matches the fixture byte for byte")
            }
        }
        let dialogueDirectory = fixtures.appendingPathComponent("dialogue")
        let dialogue = try SessionFile.decode(Data(contentsOf: dialogueDirectory.appendingPathComponent("session.json")))
        let roundTrip = try SessionFile.decode(dialogue.encoded())
        try check(roundTrip == dialogue && dialogue.rows[2].languages == .init(target: "ja", source: "zh", speaker: "A"),
                  "dialogue metadata round trips at row level")
        for content in SessionExportContent.allCases {
            for format in SessionExportFormat.allCases {
                let name = "\(content.rawValue).\(format.fileExtension)"
                let expected = try Data(contentsOf: dialogueDirectory.appendingPathComponent("expected/\(name)"))
                let output = SessionExport.render(dialogue, format: format, content: content, zone: shanghai)
                try check(Data(output.utf8) == expected, "dialogue export " + name)
            }
        }
        let meta = try JSONSerialization.jsonObject(with: Data(contentsOf: fixtures.appendingPathComponent("expected/meta.json"))) as! [String: Any]
        try check(meta["zone"] as? String == "Asia/Shanghai", "fixture zone")
        let names = meta["file_names"] as! [String: String]
        try check(SessionExport.fileName(session, format: .txt, zone: shanghai) == names["txt"], "txt file name")
        try check(SessionExport.fileName(session, format: .markdown, zone: shanghai) == names["md"], "md file name")
        let expectedAudioName = names["txt"]!.replacingOccurrences(of: ".txt", with: ".m4a")
        try check(SessionExport.audioFileName(session, zone: shanghai) == expectedAudioName, "m4a audio file name")
        for (index, item) in (meta["default_titles"] as! [[String: Any]]).enumerated() {
            let rows = try JSONDecoder().decode([SessionFile.Row].self, from: JSONSerialization.data(withJSONObject: item["rows"]!))
            let title = SessionExport.defaultTitle(createdAtMs: (item["created_at_ms"] as! NSNumber).int64Value, rows: rows, zone: shanghai)
            try check(title == item["expected"] as? String, "default title \(index): \(title)")
        }
        // Audio-only default title rule (#88).
        let audioOnlyTitle = SessionExport.defaultTitle(createdAtMs: session.createdAtMs, rows: [], zone: shanghai, hasAudio: true)
        try check(audioOnlyTitle == "11-23 14:05 录音会话", "audio-only default title: \(audioOnlyTitle)")
        let emptyNoAudioTitle = SessionExport.defaultTitle(createdAtMs: session.createdAtMs, rows: [], zone: shanghai, hasAudio: false)
        try check(emptyNoAudioTitle == "11-23 14:05 新会话", "empty no-audio default title: \(emptyNoAudioTitle)")

        // An empty session has only the header.
        let empty = SessionFile(id: SessionFile.newID(), title: "", createdAtMs: session.createdAtMs, updatedAtMs: session.createdAtMs)
        try check(SessionExport.render(empty, format: .txt, content: .bilingual, zone: shanghai) == "\n2026-11-23 14:05\n", "empty txt")
        try check(SessionExport.render(empty, format: .markdown, content: .source, zone: shanghai) == "# \n\n2026-11-23 14:05\n", "empty md")
        try check(SessionExport.fileName(empty, format: .txt, zone: shanghai) == "声笺 2026-11-23 14-05.txt", "untitled file name")
        try check(SessionExport.audioFileName(empty, zone: shanghai) == "声笺 2026-11-23 14-05.m4a", "untitled m4a file name")
    }

    /// Cases computed by scripts/make_session_export_fixtures.py in scripts/test_sessions.sh.
    static func referenceCases() throws {
        guard let path = ProcessInfo.processInfo.environment["RECORDER_SESSION_CASES"] else {
            throw Failure(description: "RECORDER_SESSION_CASES is not set; run scripts/test_sessions.sh")
        }
        let cases = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))) as! [String: [[String]]]
        for pair in cases["clean"]! { try check(SessionExport.clean(pair[0]) == pair[1], "clean \(pair[0].debugDescription)") }
        for pair in cases["md_escape"]! {
            try check(SessionExport.markdownEscape(SessionExport.clean(pair[0])) == pair[1], "markdown escape \(pair[0].debugDescription) → \(pair[1])")
        }
        let created: Int64 = 1795413900000
        for pair in cases["file_names"]! {
            let file = SessionFile(id: SessionFile.newID(), title: pair[0], createdAtMs: created, updatedAtMs: created)
            try check(SessionExport.fileName(file, format: .txt, zone: shanghai) == pair[1], "file name \(pair[0].debugDescription)")
        }
        for pair in cases["titles"]! {
            let rows = [SessionFile.Row(segment: 0, offsetMs: 0, source: pair[0], translation: "")]
            try check(SessionExport.defaultTitle(createdAtMs: created, rows: rows, zone: shanghai) == pair[1], "title \(pair[0].debugDescription)")
        }
    }

    static func store() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("recorder-sessions-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SessionStore(directory: root.appendingPathComponent("sessions"))
        try check(store.list().isEmpty, "missing directory lists nothing")

        let fixture = try SessionFile.decode(Data(contentsOf: fixtures.appendingPathComponent("session.json")))
        try store.save(fixture)
        try check(mode(store.directory.path) == 0o700, "directory is 0700")
        let path = store.directory.appendingPathComponent(fixture.id + ".json").path
        try check(mode(path) == 0o600, "file is 0600")
        try check(store.load(id: fixture.id) == fixture, "round trip")
        let json = try String(contentsOfFile: path, encoding: .utf8)
        try check(json.contains("\"schema_version\" : 1") && json.contains("\"title_edited\" : true"), "schema fields written")

        var open = SessionFile(id: SessionFile.newID(), title: "t", createdAtMs: 1000, updatedAtMs: 2000,
                               segments: [.init(startedAtMs: 1000, targetLanguage: nil, mode: "local_asr")])
        try store.save(open)
        let openJSON = try String(contentsOf: store.directory.appendingPathComponent(open.id + ".json"), encoding: .utf8)
        try check(openJSON.contains("\"ended_at_ms\" : null") && openJSON.contains("\"target_language\" : null"), "nulls are explicit")
        open.rows.append(.init(segment: 0, offsetMs: 500, source: "你好", translation: ""))
        open.updatedAtMs = 3000
        try store.save(open)
        try check(store.load(id: open.id) == open, "overwrite in place")
        try check(store.list().map(\.id) == [fixture.id, open.id], "list sorted by last update, newest first")

        // Skipped, never deleted: corrupt JSON, a newer schema, a dangling segment, an id/file mismatch, a non-UUID name.
        let future = SessionFile.newID(), corrupt = SessionFile.newID(), dangling = SessionFile.newID(), mismatch = SessionFile.newID()
        var futureObject = try JSONSerialization.jsonObject(with: open.encoded()) as! [String: Any]
        futureObject["schema_version"] = 2; futureObject["id"] = future
        var danglingObject = try JSONSerialization.jsonObject(with: open.encoded()) as! [String: Any]
        danglingObject["id"] = dangling; danglingObject["rows"] = [["segment": 3, "kind": "text", "offset_ms": 0, "source": "x", "translation": ""]]
        let writes: [(String, Data)] = [
            (future, try JSONSerialization.data(withJSONObject: futureObject)),
            (corrupt, Data("{\"schema_version\": 1, \"id\": ".utf8)),
            (dangling, try JSONSerialization.data(withJSONObject: danglingObject)),
            (mismatch, try open.encoded()),
            ("notes", Data("{}".utf8)),
        ]
        for (name, data) in writes { try data.write(to: store.directory.appendingPathComponent(name + ".json")) }
        try check(store.list().map(\.id) == [fixture.id, open.id], "unreadable files are skipped")
        try check(store.load(id: future) == nil && store.load(id: mismatch) == nil, "future and mismatched files do not load")
        for (name, _) in writes {
            try check(FileManager.default.fileExists(atPath: store.directory.appendingPathComponent(name + ".json").path), "\(name) is kept")
        }
        try check(store.load(id: "../escape") == nil && store.load(id: fixture.id.uppercased()) == nil, "only lowercase UUID ids")

        let renamed = try store.rename(id: open.id, title: "新标题", nowMs: 1_900_000_000_000)
        try check(renamed?.title == "新标题" && renamed?.titleEdited == true && store.load(id: open.id)?.updatedAtMs == 1_900_000_000_000, "rename")
        try check(store.list().first?.id == open.id, "rename moves the session up")
        try store.delete(id: open.id)
        try store.delete(id: open.id)
        try check(store.load(id: open.id) == nil && store.list().map(\.id) == [fixture.id], "delete is idempotent")
        try store.deleteAll()
        let left = try FileManager.default.contentsOfDirectory(atPath: store.directory.path)
        try check(left.isEmpty, "delete all removes every session file: \(left)")
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: store.directory.path).filter { $0.hasSuffix(".tmp") }
        try check(leftovers.isEmpty, "no temporary files")
    }

    static func groups() throws {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = shanghai
        let now = Date(timeIntervalSince1970: 1795413900) // 2026-11-23 14:05 +08:00
        func ms(_ text: String) -> Int64 {
            let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = shanghai; formatter.dateFormat = "yyyy-MM-dd HH:mm"
            return SessionFile.nowMs(formatter.date(from: text)!)
        }
        let cases: [(String, SessionGroup)] = [
            ("2026-11-23 00:00", .today), ("2026-11-23 13:00", .today), ("2026-11-22 23:59", .yesterday),
            ("2026-11-22 00:00", .yesterday), ("2026-11-21 23:59", .week), ("2026-11-17 00:00", .week),
            ("2026-11-16 23:59", .earlier),
        ]
        for (text, group) in cases {
            try check(SessionGroup.of(updatedAtMs: ms(text), now: now, calendar: calendar) == group, "group of \(text)")
        }
    }

    static func audioSchemaAndSecurity() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("recorder-audio-schema-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SessionStore(directory: root.appendingPathComponent("sessions"))
        let id = SessionFile.newID()
        let otherID = SessionFile.newID()

        // Path traversal guards.
        try check(store.resolveAudioURL(for: id, relativePath: "audio/\(id)/seg-0.m4a") == store.segmentAudioURL(for: id, segment: 0), "valid audio path resolves")
        try check(store.resolveAudioURL(for: id, relativePath: "audio/\(id)/../\(otherID)/seg-0.m4a") == nil, "rejects .. traversal")
        try check(store.resolveAudioURL(for: id, relativePath: "audio/\(otherID)/seg-0.m4a") == nil, "rejects cross-session path")
        try check(store.resolveAudioURL(for: id, relativePath: "/etc/passwd") == nil, "rejects absolute path")
        try check(store.resolveAudioURL(for: id, relativePath: "audio/\(id)/sub/seg-0.m4a") == nil, "rejects nested subpath")
        try check(store.resolveAudioURL(for: id, relativePath: "audio/\(id)/..") == nil, "rejects dotdot filename")
        try check(store.resolveAudioURL(for: "../escape", relativePath: "audio/../escape/seg-0.m4a") == nil, "rejects invalid session id")

        // Segment audio fields round-trip & audio-only hasContent.
        let rel = SessionFile.audioRelativePath(sessionID: id, segmentIndex: 0)
        let audioOnly = SessionFile(
            id: id,
            title: "11-23 14:05 录音会话",
            titleEdited: false,
            createdAtMs: 1795413900000,
            updatedAtMs: 1795413905000,
            segments: [.init(
                startedAtMs: 1795413900000,
                endedAtMs: 1795413905000,
                targetLanguage: nil,
                mode: "local_asr",
                audioFile: rel,
                audioDurationMs: 5000,
                audioMime: SessionFile.audioMimeType
            )],
            rows: []
        )
        try check(audioOnly.hasAudio && audioOnly.hasContent && audioOnly.totalAudioDurationMs == 5000, "audio-only session hasContent")
        try store.save(audioOnly)
        let loaded = store.load(id: id)
        try check(loaded == audioOnly, "segment audio metadata round trips")
        let rawJSON = try String(contentsOf: store.sessionFileURL(for: id), encoding: .utf8)
        try check(rawJSON.contains("\"audio_file\" : \"\(rel)\""), "audio_file written")
        try check(rawJSON.contains("\"audio_duration_ms\" : 5000"), "audio_duration_ms written")
        try check(rawJSON.contains("\"audio_mime\" : \"audio/mp4\""), "audio_mime written")
        try check(rawJSON.contains("\"schema_version\" : 1"), "schema_version stays 1")

        // Directory permissions 0700.
        let audioDir = try store.prepareAudioDirectory(for: id)
        try check(mode(store.directory.path) == 0o700, "sessions dir 0700")
        try check(mode(store.audioRoot.path) == 0o700, "audio root dir 0700")
        try check(mode(audioDir.path) == 0o700, "session audio dir 0700")
        let audioRootValues = try store.audioRoot.resourceValues(forKeys: [.isExcludedFromBackupKey])
        try check(audioRootValues.isExcludedFromBackup == true, "audio root excluded from backup")
        try check(store.resolveAudioURL(for: id, relativePath: "audio/\(id)/unrelated.m4a") == nil, "requires canonical segment name")
        try check(store.resolveAudioURL(for: id, relativePath: "audio/\(id)/seg-00.m4a") == nil, "rejects aliases")
        let fm = FileManager.default
        let external = root.appendingPathComponent("outside")
        try fm.createDirectory(at: external, withIntermediateDirectories: false)
        let marker = external.appendingPathComponent("seg-0.m4a.tmp")
        try Data("untouched".utf8).write(to: marker)
        let linkedDir = store.audioDirectory(for: otherID)!
        try fm.createSymbolicLink(at: linkedDir, withDestinationURL: external)
        try check((try? store.prepareAudioDirectory(for: otherID)) == nil, "rejects symlinked parent on capture")
        try fm.createSymbolicLink(at: audioDir.appendingPathComponent("seg-0.m4a"), withDestinationURL: marker)
        try check(store.resolveAudioURL(for: id, relativePath: rel) == nil, "rejects symlinked file on playback")
        SessionAudioRecovery.recover(store: store)
        try check(fm.fileExists(atPath: marker.path), "recovery does not follow symlinked session directories")
    }

    static func audioRecordingMergeAndRecovery() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("recorder-audio-e2e-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SessionStore(directory: root.appendingPathComponent("sessions"))
        let sid = SessionFile.newID()

        // 1. Low disk space guard (< 100 MB) prevents starting without touching disk.
        let lowDiskRecorder = SessionAudioRecorder(
            store: store,
            sessionID: sid,
            segmentIndex: 0,
            freeSpaceProvider: { _ in 50 * 1024 * 1024 }
        )
        var lowSpaceRejected = false
        do { try lowDiskRecorder.start() } catch { lowSpaceRejected = true }
        try check(lowSpaceRejected, "low disk space (< 100 MB) rejects start")
        let degradedID = SessionFile.newID()
        var spaceChecks = 0
        var warnings = 0
        let degraded = SessionAudioRecorder(store: store, sessionID: degradedID, segmentIndex: 0, chunkDurationSeconds: 0.4,
                                            freeSpaceProvider: { _ in
            spaceChecks += 1
            return spaceChecks == 1 ? 500_000_000 : 0
        })
        degraded.onFailure = { _ in warnings += 1 }
        try degraded.start()
        degraded.append(Data(count: SessionAudioRecorder.maxBufferedBytes + 2))
        try check(degraded.droppedChunkCount == 1, "bounded capture drops oversized PCM")
        degraded.append(sinePCM16(durationSeconds: 0.4))
        degraded.append(sinePCM16(durationSeconds: 0.4))
        guard case .ready(_, let partialDuration) = degraded.stop() else {
            throw Failure(description: "low disk during capture lost the recorded prefix")
        }
        try check(warnings == 1 && partialDuration < 500, "mid-session low space stops recording once and keeps valid prefix")
        try store.delete(id: degradedID)

        // 2. Short recording (1.2s PCM16 -> 16 kHz mono AAC-LC .m4a, mode 0600).
        let rec0 = SessionAudioRecorder(store: store, sessionID: sid, segmentIndex: 0, chunkDurationSeconds: 4.0)
        try rec0.start()
        let pcm0 = sinePCM16(durationSeconds: 1.2, frequency: 440.0)
        let strideBytes = 3200 // 100 ms chunks
        for offset in stride(from: 0, to: pcm0.count, by: strideBytes) {
            rec0.append(pcm0[offset..<min(pcm0.count, offset + strideBytes)])
        }
        let stop0 = rec0.stop()
        let seg0Rel: String
        let seg0Dur: Int64
        switch stop0 {
        case .ready(let rel, let dur):
            seg0Rel = rel; seg0Dur = dur
        default:
            throw Failure(description: "expected immediate short recording")
        }
        let seg0URL = store.resolveAudioURL(for: sid, relativePath: seg0Rel)!
        try check(FileManager.default.fileExists(atPath: seg0URL.path), "seg-0.m4a created")
        try check(mode(seg0URL.path) == 0o600, "seg-0.m4a permissions 0600")
        try check(seg0Dur >= 1000 && seg0Dur <= 1500, "seg-0.m4a duration ~1200ms (got \(seg0Dur))")
        // Verify encoded audio format is 16 kHz mono AAC playable by AVAudioPlayer & AVAudioFile.
        let readFile0 = try AVAudioFile(forReading: seg0URL)
        try check(Int(readFile0.fileFormat.sampleRate.rounded()) == 16000 && readFile0.fileFormat.channelCount == 1,
                  "seg-0.m4a format is 16 kHz mono")
        let player0 = try AVAudioPlayer(contentsOf: seg0URL)
        try check(player0.duration >= 1.0 && player0.duration <= 1.5, "seg-0.m4a playable via AVAudioPlayer")
        try check(!FileManager.default.fileExists(atPath: store.audioDirectory(for: sid)!.appendingPathComponent("seg-0.part").path),
                  "seg-0.part removed after finalize")

        // 3. Long recording (0.5s checkpoints over 1.3s PCM -> passthrough remux to seg-1.m4a).
        let rec1 = SessionAudioRecorder(store: store, sessionID: sid, segmentIndex: 1, chunkDurationSeconds: 0.5)
        try rec1.start()
        let pcm1 = sinePCM16(durationSeconds: 1.3, frequency: 660.0)
        for offset in stride(from: 0, to: pcm1.count, by: strideBytes) {
            rec1.append(pcm1[offset..<min(pcm1.count, offset + strideBytes)])
        }
        let stop1 = rec1.stop()
        let seg1Rel: String
        let seg1Dur: Int64
        switch stop1 {
        case .merging(let job):
            try check(job.chunkURLs.count == 1 && job.chunkURLs[0].pathExtension == "aac", "single continuous ADTS stream")
            guard let merged = await SessionAudioRecorder.completeMerge(job) else {
                throw Failure(description: "ADTS passthrough remux failed")
            }
            seg1Rel = merged.relativePath; seg1Dur = merged.durationMs
        default:
            throw Failure(description: "expected an asynchronous remux job")
        }
        let seg1URL = store.resolveAudioURL(for: sid, relativePath: seg1Rel)!
        try check(FileManager.default.fileExists(atPath: seg1URL.path) && mode(seg1URL.path) == 0o600, "seg-1.m4a exists 0600")
        try check(abs(seg1Dur - 1300) <= 64, "no cumulative AAC priming across checkpoints (got \(seg1Dur))")
        let aac = try AVAudioFile(forReading: seg1URL)
        try check(aac.fileFormat.streamDescription.pointee.mFormatID == kAudioFormatMPEG4AAC, "AAC-LC stream")
        let tracks = try await AVURLAsset(url: seg1URL).loadTracks(withMediaType: .audio)
        let bitRate = try await tracks[0].load(.estimatedDataRate)
        try check((44_000...58_000).contains(bitRate), "AAC targets 48 kbps (got \(bitRate))")
        try store.save(SessionFile(
            id: sid,
            title: "双段正常录音",
            titleEdited: true,
            createdAtMs: 1795413900000,
            updatedAtMs: 1795413905000,
            segments: [
                .init(startedAtMs: 1795413900000, endedAtMs: 1795413901200, targetLanguage: nil, mode: "local_asr",
                      audioFile: seg0Rel, audioDurationMs: seg0Dur, audioMime: SessionFile.audioMimeType),
                .init(startedAtMs: 1795413902000, endedAtMs: 1795413903300, targetLanguage: nil, mode: "local_asr",
                      audioFile: seg1Rel, audioDurationMs: seg1Dur, audioMime: SessionFile.audioMimeType),
            ],
            rows: []
        ))

        // 4. Multi-segment lossless passthrough export merge (seg-0 + seg-1).
        let exportedURL = root.appendingPathComponent("exported-combined.m4a")
        try await SessionAudioMerger.merge(urls: [seg0URL, seg1URL], to: exportedURL, privatePermissions: false)
        let combinedDuration = SessionAudioMerger.audioDurationMs(of: exportedURL)
        try check(combinedDuration >= 2100 && combinedDuration <= 3000, "combined export duration ~2500ms (got \(combinedDuration))")
        let combinedPlayer = try AVAudioPlayer(contentsOf: exportedURL)
        try check(combinedPlayer.duration >= 2.1, "combined export playable via AVAudioPlayer")

        // 5. Crash recovery Case A: existing JSON with open segment + interrupted seg-0.part and truncated ADTS tail.
        let crashSID1 = SessionFile.newID()
        let crashFile1 = SessionFile(
            id: crashSID1,
            title: "11-23 14:05 测试中断",
            titleEdited: false,
            createdAtMs: 1795413900000,
            updatedAtMs: 1795413901000,
            segments: [.init(startedAtMs: 1795413900000, endedAtMs: nil, targetLanguage: nil, mode: "local_asr")],
            rows: [.init(segment: 0, offsetMs: 100, source: "测试中断", translation: "")]
        )
        try store.save(crashFile1)
        let crashRec1 = SessionAudioRecorder(store: store, sessionID: crashSID1, segmentIndex: 0, chunkDurationSeconds: 0.4)
        try crashRec1.start()
        crashRec1.append(sinePCM16(durationSeconds: 0.95, frequency: 520.0))
        crashRec1.flushForTesting() // simulates a hard kill with a non-finalized ADTS stream
        let partDir1 = store.audioDirectory(for: crashSID1)!.appendingPathComponent("seg-0.part")
        let streamURL = partDir1.appendingPathComponent("stream.aac")
        try check(mode(streamURL.path) == 0o600, "ADTS stream protected while recording")
        let writer = try FileHandle(forWritingTo: streamURL)
        try writer.seekToEnd()
        try writer.write(contentsOf: Data([0xff, 0xf1, 0x60, 0x40, 0x29, 0x1f, 0xfc, 0x01]))
        try writer.close()

        // 6. Crash recovery Case B: NO session JSON on disk + interrupted seg-0.part -> synthesizes audio-only SessionFile!
        let crashSID2 = SessionFile.newID()
        let crashRec2 = SessionAudioRecorder(store: store, sessionID: crashSID2, segmentIndex: 0, chunkDurationSeconds: 0.4)
        try crashRec2.start()
        crashRec2.append(sinePCM16(durationSeconds: 0.5, frequency: 330.0))
        crashRec2.flushForTesting()

        // 7. Crash recovery Case C: orphan audio dir with no JSON and only corrupt data + leftover .tmp.
        let orphanSID = SessionFile.newID()
        let orphanDir = try store.prepareAudioDirectory(for: orphanSID)
        try Data("junk".utf8).write(to: orphanDir.appendingPathComponent("seg-0.m4a.tmp"))
        let orphanPart = orphanDir.appendingPathComponent("seg-0.part")
        try FileManager.default.createDirectory(at: orphanPart, withIntermediateDirectories: true)
        try Data("bad".utf8).write(to: orphanPart.appendingPathComponent("chunk-000000.m4a"))

        // 8. Crash recovery Case D: future schema v2 JSON must NEVER be overwritten or deleted.
        let futureSID = SessionFile.newID()
        let futureJSON = Data("{\"schema_version\":2,\"id\":\"\(futureSID)\"}".utf8)
        try futureJSON.write(to: store.sessionFileURL(for: futureSID))
        let futureAudioDir = try store.prepareAudioDirectory(for: futureSID)
        try Data("future-audio".utf8).write(to: futureAudioDir.appendingPathComponent("seg-0.m4a"))

        // 9. Legacy chunk directory with valid chunks, an interrupted tail, and a stale share cache.
        let chunkID = SessionFile.newID()
        let chunkRoot = try store.prepareAudioDirectory(for: chunkID)
        let chunks = chunkRoot.appendingPathComponent("seg-3.part")
        let shareCache = chunkRoot.appendingPathComponent(".share-\(UUID().uuidString)")
        let fm = FileManager.default
        try fm.createDirectory(at: chunks, withIntermediateDirectories: false)
        try fm.createDirectory(at: shareCache, withIntermediateDirectories: false)
        try fm.copyItem(at: seg0URL, to: chunks.appendingPathComponent("chunk-000000.m4a"))
        try fm.copyItem(at: seg1URL, to: chunks.appendingPathComponent("chunk-000001.m4a"))
        try Data("bad".utf8).write(to: chunks.appendingPathComponent("chunk-000002.m4a"))
        // 10. Kill after atomic rename, before the JSON or a new continuation segment was committed.
        let published = store.segmentAudioURL(for: sid, segment: 3)!
        try fm.copyItem(at: seg1URL, to: published)
        try fm.copyItem(at: seg1URL, to: published.deletingLastPathComponent().appendingPathComponent("seg-9999999999.m4a"))
        let report = SessionAudioRecovery.recover(store: store, skipSessionIDs: [chunkID])
        try check(report.recoveredSegments == 3, "recovered 3 interrupted segments (got \(report.recoveredSegments))")
        let patched = store.load(id: sid)!
        try check(patched.segments.count == 4 && patched.segments[3].hasAudio, "published recording restored after interrupted JSON save")
        try check(patched.segments[3].endedAtMs! - patched.segments[3].startedAtMs == seg1Dur, "restored continuation length")
        try check(fm.fileExists(atPath: chunks.path), "skips active recording")
        let legacy = SessionAudioRecovery.recover(store: store)
        try check(legacy.recoveredSegments == 1 && legacy.createdSessions == 1, "recovers intact rolling chunks")
        try check(store.load(id: chunkID)?.segments.first?.audioFile == "audio/\(chunkID)/seg-0.m4a", "orphan first segment renumbered")
        try check(!fm.fileExists(atPath: shareCache.path), "removes abandoned sharing cache")
        try check(!SessionAudioRecovery.recover(store: store).changed, "recovery is idempotent")
        try check(report.createdSessions == 1, "synthesized 1 audio-only session (got \(report.createdSessions))")
        try check(report.cleanedOrphans == 1, "cleaned 1 orphan audio dir (got \(report.cleanedOrphans))")
        try check(report.cleanedTemps >= 1, "cleaned leftover .tmp files")

        let recovered1 = store.load(id: crashSID1)!
        try check(recovered1.segments[0].hasAudio && recovered1.segments[0].endedAtMs != nil, "Case A patched existing session")
        let recovered1URL = store.resolveAudioURL(for: crashSID1, relativePath: recovered1.segments[0].audioFile!)!
        try check(FileManager.default.fileExists(atPath: recovered1URL.path) && mode(recovered1URL.path) == 0o600, "Case A seg-0.m4a 0600")
        try check(!FileManager.default.fileExists(atPath: partDir1.path), "Case A .part cleaned")

        let recovered2 = store.load(id: crashSID2)!
        try check(recovered2.hasAudio && recovered2.hasContent && recovered2.rows.isEmpty, "Case B created audio-only session")
        try check(recovered2.title.hasSuffix(" 录音会话"), "Case B audio-only default title: \(recovered2.title)")

        try check(!FileManager.default.fileExists(atPath: orphanDir.path), "Case C orphan dir removed")
        let readFuture = try Data(contentsOf: store.sessionFileURL(for: futureSID))
        try check(readFuture == futureJSON, "Case D v2 JSON untouched")
        try check(FileManager.default.fileExists(atPath: futureAudioDir.appendingPathComponent("seg-0.m4a").path), "Case D v2 audio untouched")
    }

    static func audioTimelineAndStorageCleanup() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("recorder-audio-cleanup-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SessionStore(directory: root.appendingPathComponent("sessions"))

        // Build two sessions: one text+audio (3 segments: audio, no-audio, audio), one audio-only.
        let s1 = SessionFile.newID()
        let s2 = SessionFile.newID()
        let d1 = try store.prepareAudioDirectory(for: s1)
        let d2 = try store.prepareAudioDirectory(for: s2)
        let f1a = d1.appendingPathComponent("seg-0.m4a")
        let f1c = d1.appendingPathComponent("seg-2.m4a")
        let f2a = d2.appendingPathComponent("seg-0.m4a")
        try Data(repeating: 0xAA, count: 4096).write(to: f1a)
        try Data(repeating: 0xBB, count: 2048).write(to: f1c)
        try Data(repeating: 0xCC, count: 1024).write(to: f2a)

        let textAndAudio = SessionFile(
            id: s1,
            title: "有文字也有录音",
            titleEdited: true,
            createdAtMs: 1000,
            updatedAtMs: 5000,
            segments: [
                .init(startedAtMs: 1000, endedAtMs: 11000, targetLanguage: nil, mode: "local_asr",
                      audioFile: SessionFile.audioRelativePath(sessionID: s1, segmentIndex: 0), audioDurationMs: 10_000, audioMime: "audio/mp4"),
                .init(startedAtMs: 12000, endedAtMs: 15000, targetLanguage: nil, mode: "local_asr"),
                .init(startedAtMs: 16000, endedAtMs: 24000, targetLanguage: nil, mode: "local_asr",
                      audioFile: SessionFile.audioRelativePath(sessionID: s1, segmentIndex: 2), audioDurationMs: 8_000, audioMime: "audio/mp4"),
            ],
            rows: [
                .init(segment: 0, offsetMs: 2500, source: "第一段", translation: ""),
                .init(segment: 1, offsetMs: 1000, source: "第二段无录音", translation: ""),
                .init(segment: 2, offsetMs: 3000, source: "第三段", translation: ""),
            ]
        )
        let audioOnly = SessionFile(
            id: s2,
            title: "11-23 14:05 录音会话",
            titleEdited: false,
            createdAtMs: 2000,
            updatedAtMs: 6000,
            segments: [
                .init(startedAtMs: 2000, endedAtMs: 7000, targetLanguage: nil, mode: "local_asr",
                      audioFile: SessionFile.audioRelativePath(sessionID: s2, segmentIndex: 0), audioDurationMs: 5_000, audioMime: "audio/mp4"),
            ],
            rows: []
        )
        try store.save(textAndAudio)
        try store.save(audioOnly)

        // Verify virtual timeline math.
        let timeline = SessionAudioTimeline.build(session: textAndAudio, resolveURL: { store.resolveAudioURL(for: $0, relativePath: $1) })
        try check(timeline.totalDurationMs == 18_000 && timeline.entries.count == 2, "timeline stitches audio segments only")
        try check(timeline.hasAudio(forSegment: 0) && !timeline.hasAudio(forSegment: 1) && timeline.hasAudio(forSegment: 2), "timeline segment presence")
        try check(timeline.timelinePosition(forSegment: 0, offsetMs: 2500) == 2500, "timeline seg 0 seek")
        try check(timeline.timelinePosition(forSegment: 0, offsetMs: 99_999) == 10_000, "timeline seg 0 clamps upper bound")
        try check(timeline.timelinePosition(forSegment: 0, offsetMs: -500) == 0, "timeline seg 0 clamps lower bound")
        try check(timeline.timelinePosition(forSegment: 1, offsetMs: 1000) == nil, "timeline skips segment without audio")
        try check(timeline.timelinePosition(forSegment: 2, offsetMs: 3000) == 13_000, "timeline seg 2 adds preceding duration")
        let located = timeline.locate(timelineMs: 13_000)!
        try check(located.entryIndex == 1 && located.localOffsetMs == 3000, "timeline reverse locate")

        // Verify storage size and clearAllAudio via SessionLibrary.
        let library = SessionLibrary(store: store, persist: true)
        try check(library.totalAudioBytes() == 4096 + 2048 + 1024, "totalAudioBytes exact: \(library.totalAudioBytes())")
        try check(library.summaries.count == 2 && library.summaries.allSatisfy(\.hasAudio), "both sessions show hasAudio")

        let removed = try library.clearAllAudio()
        try check(removed == [s2], "clearAllAudio removes pure-audio session only")
        try check(library.totalAudioBytes() == 0, "audio bytes zero after clearAllAudio")
        try check(library.summaries.map(\.id) == [s1], "text session preserved in summaries")
        try check(library.summaries[0].hasAudio == false, "text session summary no longer hasAudio")
        let reloaded = store.load(id: s1)!
        try check(reloaded.rows == textAndAudio.rows && !reloaded.hasAudio, "text rows untouched, audio metadata cleared")
        try check(store.load(id: s2) == nil, "pure-audio session JSON removed")

        // Verify delete(id:) deletes audio directory too.
        let s3 = SessionFile.newID()
        let d3 = try store.prepareAudioDirectory(for: s3)
        try Data(repeating: 0x11, count: 512).write(to: d3.appendingPathComponent("seg-0.m4a"))
        try store.save(SessionFile(id: s3, title: "x", createdAtMs: 1, updatedAtMs: 1,
                                   segments: [.init(startedAtMs: 1, endedAtMs: 2, targetLanguage: nil, mode: "local_asr",
                                                    audioFile: SessionFile.audioRelativePath(sessionID: s3, segmentIndex: 0),
                                                    audioDurationMs: 1000, audioMime: "audio/mp4")]))
        try store.delete(id: s3)
        try check(!FileManager.default.fileExists(atPath: d3.path), "delete(id:) removes audio/<id>/")
    }
}
