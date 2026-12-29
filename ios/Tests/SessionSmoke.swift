import AVFoundation
import Foundation

/// Exercise the iOS history and audio code on the macOS test host without a microphone or simulator.
extension EngineSmoke {
    private struct ExportMeta: Decodable {
        struct Title: Decodable {
            let created_at_ms: Int64
            let rows: [SessionRecord.Row]
            let expected: String
        }

        let zone: String
        let file_names: [String: String]
        let default_titles: [Title]
    }

    static func sessionSmoke() async throws {
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("tests/fixtures/session_export")
        let meta = try JSONDecoder().decode(ExportMeta.self, from: Data(contentsOf: fixtures.appendingPathComponent("expected/meta.json")))
        guard let zone = TimeZone(identifier: meta.zone) else { throw Failure("fixture time zone") }
        for fixture in [fixtures, fixtures.appendingPathComponent("dialogue")] {
            var record = try SessionRecord.decode(Data(contentsOf: fixture.appendingPathComponent("session.json")))
            // Add the optional v1 keys before checking the legacy text output.
            record.segments[0].audioFile = SessionRecord.relativeAudioPath(sessionID: record.id, segmentIndex: 0)
            record.segments[0].audioMime = "audio/mp4"
            record.segments[0].audioDurationMs = 1_000
            try check(try SessionRecord.decode(record.encoded()) == record, "v1 audio metadata round trip")
            for format in SessionExportFormat.allCases {
                if fixture == fixtures {
                    try check(SessionExport.fileName(record, format: format, zone: zone) == meta.file_names[format.fileExtension],
                              "export filename")
                }
                for content in SessionExportContent.allCases {
                    let name = "\(content.rawValue).\(format.fileExtension)"
                    let expected = try Data(contentsOf: fixture.appendingPathComponent("expected/\(name)"))
                    let rendered = SessionExport.render(record, format: format, content: content, zone: zone)
                    try check(Data(rendered.utf8) == expected, "export \(fixture.lastPathComponent)/\(name)")
                }
            }
        }
        for test in meta.default_titles {
            try check(SessionExport.defaultTitle(createdAtMs: test.created_at_ms, rows: test.rows, zone: zone) == test.expected,
                      "default title")
        }
        print("PASS iOS history · 12 byte-for-byte exports, titles, filenames and v1 audio metadata")

        var reducer = SonioxTokenReducer()
        _ = reducer.consume([["text": "confirmed", "is_final": true],
                             ["text": " draft", "is_final": false],
                             ["text": "preview", "translation_status": "translation", "is_final": false]])
        let closed = reducer.finishAll()
        try check(closed.count == 1 && closed[0].source == "confirmed" && closed[0].translation.isEmpty,
                  "only confirmed Soniox tokens survive disconnect")

        let fm = FileManager.default
        let id = SessionRecord.newID()
        let root = fm.temporaryDirectory.appendingPathComponent("ios-audio-\(id)", isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let store = SessionStore(directory: root)
        let recorder = RawAudioRecorder(store: store)
        let samples = (0..<24_000).map { Int16(8_000 * sin(Double($0) * 0.1)) }
        let pcm = samples.withUnsafeBytes { Data($0) }
        try check(recorder.start(sessionID: id, segmentIndex: 0), "audio start")
        recorder.append(pcm)
        guard let audio = await recorder.finish(),
              let file = store.resolveAudioURL(for: id, relativePath: audio.relativePath) else {
            throw Failure("recorded audio")
        }
        try check((1300...1800).contains(audio.durationMs), "audio duration")
        guard let track = try await AVURLAsset(url: file).loadTracks(withMediaType: .audio).first,
              let format = try await track.load(.formatDescriptions).first,
              let info = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee else {
            throw Failure("audio track")
        }
        try check(info.mFormatID == kAudioFormatMPEG4AAC && info.mSampleRate == 16_000 && info.mChannelsPerFrame == 1,
                  "AAC format")
        try check(try file.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true, "backup exclusion")

        // Simulate a kill after atomic .m4a publication but before creating the initial JSON.
        let suite = UserDefaults(suiteName: id)!
        defer { suite.removePersistentDomain(forName: id) }
        let library = SessionLibrary(store: store, defaults: suite)
        try check(!library.loaded && !library.shouldRecordAudio, "recovery gate")
        await library.waitForIO()
        guard let recovered = library.sessions.first else { throw Failure("audio-only startup recovery") }
        try check(recovered.title.hasSuffix(" 录音会话") && recovered.totalAudioDurationMs == audio.durationMs, "audio-only title")
        let share = try await SessionAudioMerger.prepareFriendlyShareURL(for: recovered, store: store)

        // A failed remux must not discard this segment's only copy. Truncate its last frame
        // and ensure startup recovers the complete prefix into a previously absent segment.
        let folder = file.deletingLastPathComponent()
        let part = folder.appendingPathComponent("seg-1.aac.part")
        try check(recorder.start(sessionID: id, segmentIndex: 1), "continue recording")
        recorder.append(pcm)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ((try? part.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) < 1_000 {
            try check(.now < deadline, "ADTS write timeout")
            try await Task.sleep(for: .milliseconds(10))
        }
        try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
        try check(await recorder.finish() == nil, "read-only destination")
        _ = await SessionAudioRecovery.recoverAndClean(store: store)
        try check(fm.fileExists(atPath: part.path), "preserve ADTS after transient failure")
        library.selectedID = id
        library.saveAudio = false
        library.begin(targetLanguage: "zh")
        try check(library.activeSegmentIndex == 2, "failed remux reserves its segment even with recording off")
        let unknown = LiveRow(id: "third", startMs: 0, source: "meeting", translation: "会议",
                              sourceDone: true, translationDone: true, committed: true, speaker: "unknown",
                              sourceLanguage: "en", targetLanguage: "zh", translationA: "会议",
                              translationADone: true, translationB: "会議", translationBDone: true)
        library.update(rows: [unknown])
        library.finish()
        await library.waitForIO()
        let caption = library.transcript(live: []).last
        try check(caption?.translationA == "会议" && caption?.translationB == "会議", "two captions survive stop")
        let history = try String(decoding: library.selected!.encoded(), as: UTF8.self)
        try check(!history.contains("会議"), "v1 only persists the owner's translation")
        library.saveAudio = true
        try check(!fm.fileExists(atPath: share.path), "startup removes stale shares")
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        let bytes = try Data(contentsOf: part)
        try bytes.dropLast(3).write(to: part)
        _ = await SessionAudioRecovery.recoverAndClean(store: store)
        guard let resumed = store.load(id: id), resumed.segments.count == 3,
              let duration = resumed.segments[1].audioDurationMs else { throw Failure("recover second segment") }
        let last = resumed.segments[1]
        try check(!resumed.segments[2].hasValidAudio && resumed.rows.last?.segment == 2, "recovery cannot attach old audio to later text")
        try check(last.endedAtMs == last.startedAtMs + duration && duration > 1_000, "recovered segment end")
        try check(!fm.fileExists(atPath: part.path), "remove recovered ADTS")
        let merged = try await SessionAudioMerger.prepareFriendlyShareURL(for: resumed, store: store)
        let mergedDuration = await SessionAudioMerger.durationMs(of: merged)
        try check(abs(mergedDuration - resumed.totalAudioDurationMs) < 150, "multi-segment export")
        try store.delete(id: id)
        try check(store.totalAudioBytes() == 0 && !fm.fileExists(atPath: merged.path), "delete recording and share")
        let disabled = RawAudioRecorder(store: store, availableSpace: { _ in 1 })
        try check(!disabled.start(sessionID: id, segmentIndex: 0), "low storage")
        disabled.append(pcm)
        try check(await disabled.finish() == nil, "low storage must not record")
        library.selectedID = nil
        library.saveSessions = false
        library.begin(targetLanguage: "en")
        library.update(rows: [.init(id: "private", startMs: 0, source: "temporary", sourceDone: true)])
        library.finish()
        library.saveSessions = true
        library.begin(targetLanguage: "en")
        try check(!library.shouldRecordAudio, "resuming a memory-only session")
        library.finish()
        await library.waitForIO()
        try check(store.list().isEmpty, "memory-only session must stay private")
        print("PASS iOS original audio · AAC recording, interrupted writes, recovery, merge, deletion and privacy switches")
    }
}
