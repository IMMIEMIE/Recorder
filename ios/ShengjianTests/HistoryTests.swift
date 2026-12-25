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
}
