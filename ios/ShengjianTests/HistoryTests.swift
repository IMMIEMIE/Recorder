import XCTest
@testable import Shengjian

final class HistoryTests: XCTestCase {
    private var directory: URL!
    private var store: SessionStore!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        let id = UUID().uuidString
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(id, isDirectory: true)
        store = SessionStore(directory: directory)
        defaults = try XCTUnwrap(UserDefaults(suiteName: id))
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: directory.lastPathComponent)
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }

    @MainActor
    func testOnlyFinalTextIsPersistedInDisplayOrder() async throws {
        let library = SessionLibrary(store: store, defaults: defaults)
        library.begin(targetLanguage: "zh")
        let id = try XCTUnwrap(library.recordingID)
        var first = LiveRow(id: "a", startMs: 100, source: "first")
        let second = LiveRow(id: "b", startMs: 200, source: "second", translation: "interim",
                             sourceDone: true, targetLanguage: "ja", languageSwitch: "日本語")
        library.update(rows: [first, second])
        library.flush()
        await library.waitForIO()
        let partial = try XCTUnwrap(store.load(id: id))
        XCTAssertEqual(partial.rows.map(\.source), ["second"])
        XCTAssertEqual(partial.rows.first?.translation, "")
        XCTAssertNil(partial.segments.first?.endedAtMs)

        first.sourceDone = true
        library.update(rows: [first, second])
        first.translation = "第一"
        first.translationDone = true
        library.update(rows: [first, second, LiveRow(id: "break", startMs: 300, marker: "dropped")])
        library.update(rows: [LiveRow(id: "c", startMs: 350, source: "last", sourceDone: true)])
        library.finish()
        await library.waitForIO()

        let final = try XCTUnwrap(store.load(id: id))
        XCTAssertNotNil(final.segments.first?.endedAtMs)
        XCTAssertEqual(final.rows.map(\.source), ["first", "second", "", "last"])
        XCTAssertEqual(final.rows.map(\.translation), ["第一", "", "", ""])
        XCTAssertEqual(final.rows[1].languages.languageSwitch, "日本語")
        XCTAssertEqual(final.rows[2].kind, .break)
        XCTAssertTrue(final.title.hasSuffix(" first"))
        XCTAssertFalse(String(decoding: try final.encoded(), as: UTF8.self).contains("interim"))
        let flags = try directory.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(flags.isExcludedFromBackup, true)
    }

    @MainActor
    func testContinueRenameBrowseAndClear() async throws {
        let library = SessionLibrary(store: store, defaults: defaults)
        library.begin(targetLanguage: "zh")
        let id = try XCTUnwrap(library.recordingID)
        library.update(rows: [.init(id: "1", startMs: 200, source: "Hello", sourceDone: true)])
        library.finish()
        library.rename(id: id, title: "First")
        library.begin(targetLanguage: "ja")
        library.selectedID = nil
        library.delete(id: id)
        library.deleteAll()
        XCTAssertEqual(library.sessions.count, 1)
        library.update(rows: [.init(id: "2", startMs: 10, source: "Again", sourceDone: true)])
        XCTAssertTrue(library.transcript(live: []).isEmpty)
        library.finish()
        await library.waitForIO()
        let reopened = SessionLibrary(store: store, defaults: defaults)
        await reopened.waitForIO()
        reopened.selectedID = id
        let file = try XCTUnwrap(reopened.selected)
        XCTAssertEqual(file.title, "First")
        XCTAssertEqual(file.segments.map(\.targetLanguage), ["zh", "ja"])
        XCTAssertEqual(file.rows.map(\.segment), [0, 1])
        let rows = reopened.transcript(live: [])
        XCTAssertEqual(rows.count, 3)
        XCTAssertFalse(rows[1].marker.isEmpty)
        XCTAssertTrue(SessionExport.render(file, format: .txt, content: .source).contains("【继续录制 "))
        reopened.rename(id: id, title: "  ")
        XCTAssertTrue(reopened.selected?.title.hasSuffix(" Hello") == true)
        reopened.deleteAll()
        await reopened.waitForIO()
        XCTAssertTrue(store.list().isEmpty)
        XCTAssertNil(reopened.selectedID)
    }

    @MainActor
    func testCanceledAndMemoryOnlySessionsNeverPersist() async throws {
        let library = SessionLibrary(store: store, defaults: defaults)
        library.begin(targetLanguage: "zh")
        library.update(rows: [.init(id: "partial", startMs: 0, source: "still speaking")])
        library.finish()
        XCTAssertTrue(library.sessions.isEmpty)
        library.saveSessions = false
        library.begin(targetLanguage: nil)
        library.update(rows: [.init(id: "private", startMs: 0, source: "private", sourceDone: true)])
        library.finish()
        library.saveSessions = true
        library.rename(id: try XCTUnwrap(library.selectedID), title: "Temporary")
        await library.waitForIO()
        XCTAssertTrue(store.list().isEmpty)
        XCTAssertEqual(library.selected?.rows.first?.source, "private")
        library.begin(targetLanguage: "en")
        XCTAssertFalse(library.shouldRecordAudio)
        library.finish()
        library.selectedID = nil
        library.begin(targetLanguage: "en")
        XCTAssertTrue(library.shouldRecordAudio)
        library.update(rows: [.init(id: "gap", startMs: 0, marker: "interrupted")])
        library.finish()
        XCTAssertNil(library.selected)
        await library.waitForIO()
        XCTAssertTrue(store.list().isEmpty)
    }

    func testMarkdownAndDialogueExport() throws {
        let stamp: Int64 = 1_795_413_900_000
        let zone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let file = SessionRecord(id: SessionRecord.newID(), title: "A/B #1", createdAtMs: stamp, updatedAtMs: stamp,
            segments: [.init(startedAtMs: stamp, targetLanguage: "zh", mode: "live_translate")],
            rows: [.init(segment: 0, offsetMs: 0, source: "Good *morning*.\r\n", translation: "早上好。",
                         languages: .init(target: "zh", source: "en", speaker: "A", languageSwitch: "中文"))])
        let header = "# A/B \\#1\n\n2026-11-23 14:05\n\n"
        let body = "*【译文语言已切换为 中文】*\n\nA：Good \\*morning\\*.  \n**早上好。**\n"
        XCTAssertEqual(SessionExport.render(file, format: .markdown, content: .bilingual, zone: zone), header + body)
        XCTAssertEqual(SessionExport.fileName(file, format: .txt, zone: zone), "声笺 2026-11-23 14-05 A_B #1.txt")
        XCTAssertTrue(SessionExport.render(file, format: .txt, content: .translation, zone: zone).hasSuffix("A：早上好。\n"))
        XCTAssertEqual(try SessionRecord.decode(file.encoded()), file)
        var invalid = file
        invalid.rows[0].segment = 1
        XCTAssertThrowsError(try SessionRecord.decode(invalid.encoded()))
        invalid.id = "../invalid"
        XCTAssertThrowsError(try store.save(invalid))
    }

    func testDiagnosticsRedactBeforeSavingAndPruneAfterThirtyDays() throws {
        var now = Date(timeIntervalSince1970: 1_795_413_900)
        let logs = ErrorLogStore(directory: directory, clock: { now }, appVersion: "1.0")
        let secret = "TestSecret42"
        var profile = LiveServiceProfile()
        profile.endpoint = "wss://user:password@Example.com/ws?key=hidden"
        let diagnostics = LiveEndDiagnostics(httpStatus: 403, closeCode: 1008, traceID: secret,
                                            reason: "x-api-key: mismatch. Bearer abcdef")
        logs.record(profile: profile, diagnostics: diagnostics, secret: secret, category: "test_connection",
                    message: "Error: " + secret, params: ["targetLanguage": "zh", "transcript": "private"])
        let entry = try XCTUnwrap(logs.readEntriesNow().first)
        XCTAssertEqual(entry.endpoint, "wss://example.com/ws")
        XCTAssertEqual(entry.platform, "iOS")
        XCTAssertEqual(entry.sessionParams, ["targetLanguage": "zh"])
        XCTAssertNil(entry.traceID)
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        let data = try String(contentsOf: file, encoding: .utf8)
        for forbidden in [secret, "abcdef", "password", "hidden", "mismatch", "private"] {
            XCTAssertFalse(entry.report.contains(forbidden))
            XCTAssertFalse(data.contains(forbidden))
        }
        now.addTimeInterval(29 * 86400)
        XCTAssertEqual(logs.readEntriesNow().count, 1)
        now.addTimeInterval(86400)
        XCTAssertTrue(logs.readEntriesNow().isEmpty)
    }

    func testSegmentAudioFieldsCompatibilityAndAudioFileName() throws {
        let stamp: Int64 = 1_795_413_900_000
        let zone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let id = SessionRecord.newID()

        // Legacy v1 segment without audio fields omits them on encode and decodes cleanly.
        let legacy = SessionRecord(
            id: id, title: "周会：Q4 *计划* #1 / 草稿?", titleEdited: true,
            createdAtMs: stamp, updatedAtMs: stamp,
            segments: [.init(startedAtMs: stamp, endedAtMs: stamp + 5000, targetLanguage: "zh", mode: "live_translate")],
            rows: [.init(segment: 0, offsetMs: 100, source: "Hello", translation: "你好")]
        )
        let legacyJSON = String(decoding: try legacy.encoded(), as: UTF8.self)
        XCTAssertFalse(legacyJSON.contains("audio_file"))
        XCTAssertFalse(legacyJSON.contains("audio_duration_ms"))
        XCTAssertFalse(legacyJSON.contains("audio_mime"))
        XCTAssertFalse(legacy.hasAudio)
        XCTAssertEqual(legacy.totalAudioDurationMs, 0)
        XCTAssertEqual(SessionExport.audioFileName(legacy, zone: zone), "声笺 2026-11-23 14-05 周会：Q4 _计划_ #1 _ 草稿_.m4a")

        var blankTitle = legacy
        blankTitle.title = "   "
        XCTAssertEqual(SessionExport.audioFileName(blankTitle, zone: zone), "声笺 2026-11-23 14-05.m4a")

        // Segment with audio metadata round-trips and updates computed properties.
        let withAudio = SessionRecord(
            id: id,
            title: SessionExport.defaultTitle(createdAtMs: stamp, rows: [], hasAudio: true, zone: zone),
            createdAtMs: stamp,
            updatedAtMs: stamp + 12_345,
            segments: [
                .init(
                    startedAtMs: stamp,
                    endedAtMs: stamp + 12_345,
                    targetLanguage: "zh",
                    mode: "live_translate",
                    audioFile: SessionRecord.relativeAudioPath(sessionID: id, segmentIndex: 0),
                    audioDurationMs: 12_345,
                    audioMime: SessionRecord.Segment.audioMimeType
                )
            ],
            rows: []
        )
        XCTAssertEqual(withAudio.title, "11-23 14:05 录音会话")
        XCTAssertEqual(SessionExport.defaultTitle(createdAtMs: stamp, rows: [], zone: zone), "11-23 14:05 新会话")
        XCTAssertTrue(withAudio.hasAudio)
        XCTAssertTrue(withAudio.hasContent)
        XCTAssertEqual(withAudio.totalAudioDurationMs, 12_345)

        let encoded = try withAudio.encoded()
        let jsonString = String(decoding: encoded, as: UTF8.self)
        XCTAssertTrue(jsonString.contains("\"audio_file\""))
        XCTAssertTrue(jsonString.contains("\"audio_duration_ms\" : 12345"))
        XCTAssertTrue(jsonString.contains("\"audio_mime\" : \"audio/mp4\""))
        XCTAssertEqual(try SessionRecord.decode(encoded), withAudio)
    }

    func testResolveAudioURLRejectsPathTraversalAndForeignSessions() throws {
        let id = SessionRecord.newID()
        let otherID = SessionRecord.newID()
        let validPath = "audio/\(id)/seg-0.m4a"
        let resolved = try XCTUnwrap(store.resolveAudioURL(for: id, relativePath: validPath))
        XCTAssertEqual(resolved.lastPathComponent, "seg-0.m4a")

        let attacks = [
            "",
            "../\(id).json",
            "audio/\(id)/../\(otherID)/seg-0.m4a",
            "audio/\(otherID)/seg-0.m4a",
            "audio/\(id)/sub/seg-0.m4a",
            "audio/\(id)/..",
            "audio/\(id)/.",
            "/etc/passwd",
            "audio/\(id)\\seg-0.m4a",
            "seg-0.m4a",
        ]
        for bad in attacks {
            XCTAssertNil(store.resolveAudioURL(for: id, relativePath: bad), "Should reject \(bad)")
        }
        XCTAssertNil(store.resolveAudioURL(for: "../bad", relativePath: validPath))

        // Symlink pointing outside sessions/audio/<id>/ must also be rejected.
        let audioDir = try store.ensureAudioDirectory(for: id)
        let outsideFile = directory.appendingPathComponent("secret.txt")
        try Data("secret".utf8).write(to: outsideFile)
        let symlink = audioDir.appendingPathComponent("escape.m4a")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: outsideFile)
        XCTAssertNil(store.resolveAudioURL(for: id, relativePath: "audio/\(id)/escape.m4a"))
        let linkedDir = try XCTUnwrap(store.audioDirectory(for: otherID))
        try FileManager.default.createSymbolicLink(at: linkedDir, withDestinationURL: audioDir)
        XCTAssertNil(store.resolveAudioURL(for: otherID, relativePath: "audio/\(otherID)/seg-0.m4a"))
        XCTAssertThrowsError(try store.ensureAudioDirectory(for: otherID))
    }

    func testAudioTimelineMultiSegmentSeekAndMapping() throws {
        let id = SessionRecord.newID()
        let audioDir = try store.ensureAudioDirectory(for: id)
        let seg1URL = audioDir.appendingPathComponent("seg-1.m4a")
        let seg3URL = audioDir.appendingPathComponent("seg-3.m4a")
        try Data("a".utf8).write(to: seg1URL)
        try Data("b".utf8).write(to: seg3URL)

        let record = SessionRecord(
            id: id, title: "Multi", createdAtMs: 1_000, updatedAtMs: 50_000,
            segments: [
                .init(startedAtMs: 1_000, endedAtMs: 5_000, targetLanguage: "en", mode: "live_translate"),
                .init(startedAtMs: 10_000, endedAtMs: 20_000, targetLanguage: "en", mode: "live_translate",
                      audioFile: "audio/\(id)/seg-1.m4a", audioDurationMs: 10_000, audioMime: "audio/mp4"),
                .init(startedAtMs: 25_000, endedAtMs: 30_000, targetLanguage: "en", mode: "live_translate"),
                .init(startedAtMs: 35_000, endedAtMs: 40_000, targetLanguage: "en", mode: "live_translate",
                      audioFile: "audio/\(id)/seg-3.m4a", audioDurationMs: 5_000, audioMime: "audio/mp4"),
            ],
            rows: []
        )

        let timeline = SessionAudioTimeline(session: record, store: store, checkFileExists: true)
        XCTAssertEqual(timeline.entries.count, 2)
        XCTAssertEqual(timeline.totalDurationMs, 15_000)
        XCTAssertFalse(timeline.hasAudio(forSegment: 0))
        XCTAssertTrue(timeline.hasAudio(forSegment: 1))
        XCTAssertFalse(timeline.hasAudio(forSegment: 2))
        XCTAssertTrue(timeline.hasAudio(forSegment: 3))

        XCTAssertNil(timeline.seekMs(forRowSegment: 0, offsetMs: 1_000))
        XCTAssertEqual(timeline.seekMs(forRowSegment: 1, offsetMs: 3_500), 3_500)
        XCTAssertEqual(timeline.seekMs(forRowSegment: 3, offsetMs: 2_000), 12_000)
        XCTAssertEqual(timeline.seekMs(forRowSegment: 3, offsetMs: -250), 10_000)
        XCTAssertEqual(timeline.seekMs(forRowSegment: 3, offsetMs: 99_000), 15_000)

        let loc0 = try XCTUnwrap(timeline.location(forGlobalMs: 4_200))
        XCTAssertEqual(loc0.entryIndex, 0)
        XCTAssertEqual(loc0.localOffsetMs, 4_200)
        let loc1 = try XCTUnwrap(timeline.location(forGlobalMs: 12_500))
        XCTAssertEqual(loc1.entryIndex, 1)
        XCTAssertEqual(loc1.localOffsetMs, 2_500)
        XCTAssertEqual(SessionAudioTimeline.formatTime(ms: 65_000), "1:05")
        XCTAssertEqual(SessionAudioTimeline.formatTime(ms: 3_661_000), "1:01:01")
    }

    @MainActor
    func testAudioOnlySessionRetentionAndClearAllAudio() async throws {
        let library = SessionLibrary(store: store, defaults: defaults)
        await library.waitForIO()
        XCTAssertTrue(library.saveAudio)
        XCTAssertTrue(library.shouldRecordAudio)

        library.saveSessions = false
        XCTAssertFalse(library.shouldRecordAudio)
        library.saveSessions = true
        XCTAssertTrue(library.shouldRecordAudio)

        // 1. Audio-only session (no text rows) must be retained with "录音会话" default title.
        library.begin(targetLanguage: "en")
        let audioOnlyID = try XCTUnwrap(library.recordingID)
        let audioOnlyDir = try store.ensureAudioDirectory(for: audioOnlyID)
        let audioOnlyFile = audioOnlyDir.appendingPathComponent("seg-0.m4a")
        try Data(repeating: 0xAA, count: 4096).write(to: audioOnlyFile)
        library.finish(segmentAudio: RecordedSegmentAudio(
            relativePath: SessionRecord.relativeAudioPath(sessionID: audioOnlyID, segmentIndex: 0),
            durationMs: 4_200,
            mimeType: SessionRecord.Segment.audioMimeType
        ))
        await library.waitForIO()

        let loadedAudioOnly = try XCTUnwrap(store.load(id: audioOnlyID))
        XCTAssertTrue(loadedAudioOnly.rows.isEmpty)
        XCTAssertTrue(loadedAudioOnly.hasAudio)
        XCTAssertTrue(loadedAudioOnly.hasContent)
        XCTAssertTrue(loadedAudioOnly.title.hasSuffix(" 录音会话"))
        XCTAssertEqual(loadedAudioOnly.segments.first?.audioDurationMs, 4_200)

        // 2. Text + audio session keeps text when clearAllAudio() runs, while audio-only session is removed.
        library.selectedID = nil
        library.begin(targetLanguage: "zh")
        let textAudioID = try XCTUnwrap(library.recordingID)
        library.update(rows: [.init(id: "r1", startMs: 500, source: "Keep this transcript", translation: "保留此文字", sourceDone: true, translationDone: true)])
        let textAudioDir = try store.ensureAudioDirectory(for: textAudioID)
        try Data(repeating: 0xBB, count: 2048).write(to: textAudioDir.appendingPathComponent("seg-0.m4a"))
        library.finish(segmentAudio: RecordedSegmentAudio(
            relativePath: SessionRecord.relativeAudioPath(sessionID: textAudioID, segmentIndex: 0),
            durationMs: 3_000,
            mimeType: SessionRecord.Segment.audioMimeType
        ))
        await library.waitForIO()

        XCTAssertEqual(store.totalAudioBytes(), 6144)
        XCTAssertEqual(library.audioStorageBytes, 6144)

        library.clearAllAudio()
        await library.waitForIO()

        XCTAssertEqual(store.totalAudioBytes(), 0)
        XCTAssertEqual(library.audioStorageBytes, 0)
        XCTAssertNil(store.load(id: audioOnlyID), "Audio-only session must be removed when audio is cleared")
        let remaining = try XCTUnwrap(store.load(id: textAudioID))
        XCTAssertFalse(remaining.hasAudio)
        XCTAssertEqual(remaining.rows.map(\.source), ["Keep this transcript"])
        XCTAssertNil(remaining.segments.first?.audioFile)
        XCTAssertNil(remaining.segments.first?.audioDurationMs)
        XCTAssertNil(remaining.segments.first?.audioMime)
    }

    @MainActor
    func testDeleteSessionAndDeleteAllRemoveAudioFiles() async throws {
        let library = SessionLibrary(store: store, defaults: defaults)
        await library.waitForIO()

        library.begin(targetLanguage: "en")
        let id1 = try XCTUnwrap(library.recordingID)
        let dir1 = try store.ensureAudioDirectory(for: id1)
        try Data(repeating: 1, count: 1024).write(to: dir1.appendingPathComponent("seg-0.m4a"))
        library.finish(segmentAudio: RecordedSegmentAudio(
            relativePath: SessionRecord.relativeAudioPath(sessionID: id1, segmentIndex: 0),
            durationMs: 1_000,
            mimeType: "audio/mp4"
        ))
        await library.waitForIO()

        library.selectedID = nil
        library.begin(targetLanguage: "en")
        let id2 = try XCTUnwrap(library.recordingID)
        let dir2 = try store.ensureAudioDirectory(for: id2)
        try Data(repeating: 2, count: 2048).write(to: dir2.appendingPathComponent("seg-0.m4a"))
        library.finish(segmentAudio: RecordedSegmentAudio(
            relativePath: SessionRecord.relativeAudioPath(sessionID: id2, segmentIndex: 0),
            durationMs: 2_000,
            mimeType: "audio/mp4"
        ))
        await library.waitForIO()

        library.delete(id: id1)
        await library.waitForIO()
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir1.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir2.path))
        XCTAssertEqual(store.totalAudioBytes(), 2048)

        library.deleteAll()
        await library.waitForIO()
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.audioRoot.path))
        XCTAssertEqual(store.totalAudioBytes(), 0)
    }
}
