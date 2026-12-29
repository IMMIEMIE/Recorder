import AVFoundation
import Security
import XCTest
@testable import Shengjian

final class RawAudioTests: XCTestCase {
    private var directory: URL!
    private var store: SessionStore!

    override func setUpWithError() throws {
        let id = UUID().uuidString.lowercased()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("shengjian-rawaudio-\(id)", isDirectory: true)
        store = SessionStore(directory: directory)
    }

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }

    private func makeSinePCM(seconds: Double, frequency: Double = 440.0) -> Data {
        let sampleCount = Int((16_000.0 * seconds).rounded())
        var data = Data(count: sampleCount * 2)
        data.withUnsafeMutableBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            for i in 0..<sampleCount {
                let value = sin(2.0 * Double.pi * frequency * Double(i) / 16_000.0) * 14_000.0
                samples[i] = Int16(value)
            }
        }
        return data
    }

    private func streamPCM(_ pcm: Data, to recorder: RawAudioRecorder) {
        let chunkSize = AudioMixer.chunkBytes
        var offset = 0
        while offset < pcm.count {
            let end = min(offset + chunkSize, pcm.count)
            recorder.append(pcm.subdata(in: offset..<end))
            offset = end
        }
    }

    func testRawAudioRecorderEncodes16kMonoAACAndPlayableM4A() async throws {
        let sessionID = SessionRecord.newID()
        let recorder = RawAudioRecorder(store: store)
        XCTAssertTrue(recorder.start(sessionID: sessionID, segmentIndex: 0))

        streamPCM(makeSinePCM(seconds: 1.5, frequency: 440), to: recorder)
        let finishResult = await recorder.finish()
        let recorded = try XCTUnwrap(finishResult)

        XCTAssertEqual(recorded.relativePath, "audio/\(sessionID)/seg-0.m4a")
        XCTAssertEqual(recorded.mimeType, "audio/mp4")
        XCTAssertGreaterThanOrEqual(recorded.durationMs, 1_300)
        XCTAssertLessThanOrEqual(recorded.durationMs, 1_900)

        let fileURL = try XCTUnwrap(store.resolveAudioURL(for: sessionID, relativePath: recorded.relativePath))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
        let backupFlag = try fileURL.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        XCTAssertEqual(backupFlag, true)

        // Verify audio format: 16 kHz, 1 channel, AAC-LC.
        let asset = AVURLAsset(url: fileURL, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(tracks.count, 1)
        let descriptions = try await tracks[0].load(.formatDescriptions)
        let asbd = try XCTUnwrap(CMAudioFormatDescriptionGetStreamBasicDescription(try XCTUnwrap(descriptions.first))).pointee
        XCTAssertEqual(asbd.mSampleRate, 16_000, accuracy: 1.0)
        XCTAssertEqual(asbd.mChannelsPerFrame, 1)
        XCTAssertEqual(asbd.mFormatID, kAudioFormatMPEG4AAC)

        let player = try AVAudioPlayer(contentsOf: fileURL)
        XCTAssertTrue(player.prepareToPlay())
        XCTAssertGreaterThan(player.duration, 1.2)
        XCTAssertGreaterThan(store.totalAudioBytes(), 0)
    }

    func testCrashRecoveryRestoresTruncatedADTSCreatesAudioOnlySessionAndCleansOrphans() async throws {
        // Produce a valid ADTS stream by capturing a real .aac.part before remuxing.
        let seedID = SessionRecord.newID()
        let seedRecorder = RawAudioRecorder(store: store)
        XCTAssertTrue(seedRecorder.start(sessionID: seedID, segmentIndex: 0))
        streamPCM(makeSinePCM(seconds: 1.6, frequency: 520), to: seedRecorder)
        // Wait briefly so the serial encoder flushes frames, then inspect or finish a clean sample.
        // Instead, create a valid ADTS stream via finish() of a helper? No: after finish() .aac.part is removed;
        // let's snapshot .aac.part right after flushing by encoding > 1.2 s so syncEveryFrames flushes it to disk.
        let seedDir = try XCTUnwrap(store.audioDirectory(for: seedID))
        let seedPart = seedDir.appendingPathComponent("seg-0.aac.part")
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while (try? Data(contentsOf: seedPart).count) ?? 0 < 2000 {
            guard ContinuousClock.now < deadline else { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let capturedADTS = try Data(contentsOf: seedPart)
        XCTAssertGreaterThan(ADTSStreamValidator.validPrefixLength(of: capturedADTS), 1000)
        seedRecorder.cancel()
        try? FileManager.default.removeItem(at: seedDir)

        // Append corrupted trailing bytes simulating a hard crash mid-frame write.
        var truncatedCrashADTS = capturedADTS
        truncatedCrashADTS.append(contentsOf: [0xFF, 0xF1, 0x5C, 0x40, 0x3F]) // incomplete ADTS header/frame

        // Case 1: Existing JSON with unclosed segment + crashed seg-0.aac.part + stray .m4a.tmp.
        let idWithJSON = SessionRecord.newID()
        let existing = SessionRecord(
            id: idWithJSON, title: "11-23 14:05 Hello", createdAtMs: 1_795_413_900_000, updatedAtMs: 1_795_413_901_000,
            segments: [.init(startedAtMs: 1_795_413_900_000, endedAtMs: nil, targetLanguage: "zh", mode: "live_translate")],
            rows: [.init(segment: 0, offsetMs: 100, source: "Hello", translation: "你好")]
        )
        try store.save(existing)
        let dir1 = try store.ensureAudioDirectory(for: idWithJSON)
        try truncatedCrashADTS.write(to: dir1.appendingPathComponent("seg-0.aac.part"))
        try Data("partial".utf8).write(to: dir1.appendingPathComponent("seg-0.m4a.tmp"))

        // Case 2: No JSON on disk + crashed seg-0.aac.part -> must synthesize audio-only v1 SessionRecord.
        let idWithoutJSON = SessionRecord.newID()
        let dir2 = try store.ensureAudioDirectory(for: idWithoutJSON)
        try truncatedCrashADTS.write(to: dir2.appendingPathComponent("seg-0.aac.part"))

        // Case 3: Orphan directory with corrupt/unrecoverable bytes and no JSON -> must be deleted.
        let orphanID = SessionRecord.newID()
        let dir3 = try store.ensureAudioDirectory(for: orphanID)
        try Data([0x00, 0x01, 0x02]).write(to: dir3.appendingPathComponent("seg-0.aac.part"))
        try Data("tmp".utf8).write(to: dir3.appendingPathComponent("seg-0.m4a.tmp"))

        let report = await SessionAudioRecovery.recoverAndClean(store: store)
        XCTAssertTrue(report.recoveredSessionIDs.contains(idWithJSON))
        XCTAssertTrue(report.recoveredSessionIDs.contains(idWithoutJSON))
        XCTAssertGreaterThanOrEqual(report.cleanedOrphans, 2)

        // Verify Case 1
        let recovered1 = try XCTUnwrap(store.load(id: idWithJSON))
        XCTAssertEqual(recovered1.segments[0].audioFile, "audio/\(idWithJSON)/seg-0.m4a")
        XCTAssertGreaterThan(recovered1.segments[0].audioDurationMs ?? 0, 800)
        XCTAssertEqual(recovered1.segments[0].audioMime, "audio/mp4")
        XCTAssertNotNil(recovered1.segments[0].endedAtMs)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir1.appendingPathComponent("seg-0.aac.part").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir1.appendingPathComponent("seg-0.m4a.tmp").path))
        let player1 = try AVAudioPlayer(contentsOf: try XCTUnwrap(store.segmentAudioURL(for: idWithJSON, segment: 0)))
        XCTAssertTrue(player1.prepareToPlay())

        // Verify Case 2
        let recovered2 = try XCTUnwrap(store.load(id: idWithoutJSON))
        XCTAssertTrue(recovered2.rows.isEmpty)
        XCTAssertTrue(recovered2.hasAudio)
        XCTAssertTrue(recovered2.title.hasSuffix(" 录音会话"))
        XCTAssertEqual(recovered2.segments.count, 1)
        XCTAssertGreaterThan(recovered2.segments[0].audioDurationMs ?? 0, 800)
        let player2 = try AVAudioPlayer(contentsOf: try XCTUnwrap(store.segmentAudioURL(for: idWithoutJSON, segment: 0)))
        XCTAssertTrue(player2.prepareToPlay())

        // Verify Case 3
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir3.path))
    }

    func testMultiSegmentLosslessMergeExportsPlayableM4A() async throws {
        let sessionID = SessionRecord.newID()

        let rec0 = RawAudioRecorder(store: store)
        XCTAssertTrue(rec0.start(sessionID: sessionID, segmentIndex: 0))
        streamPCM(makeSinePCM(seconds: 1.2, frequency: 440), to: rec0)
        let seg0Result = await rec0.finish()
        let seg0 = try XCTUnwrap(seg0Result)

        let rec1 = RawAudioRecorder(store: store)
        XCTAssertTrue(rec1.start(sessionID: sessionID, segmentIndex: 1))
        streamPCM(makeSinePCM(seconds: 1.4, frequency: 660), to: rec1)
        let seg1Result = await rec1.finish()
        let seg1 = try XCTUnwrap(seg1Result)

        let singleSession = SessionRecord(
            id: sessionID, title: "Single", createdAtMs: 1_795_413_900_000, updatedAtMs: 1_795_413_902_000,
            segments: [.init(startedAtMs: 1_795_413_900_000, endedAtMs: 1_795_413_901_200, targetLanguage: "en", mode: "live_translate",
                             audioFile: seg0.relativePath, audioDurationMs: seg0.durationMs, audioMime: seg0.mimeType)],
            rows: []
        )
        let singleExport = try await SessionAudioMerger.prepareExportURL(for: singleSession, store: store)
        XCTAssertFalse(singleExport.isTemporary)
        XCTAssertEqual(singleExport.url.lastPathComponent, "seg-0.m4a")

        let multiSession = SessionRecord(
            id: sessionID, title: "Multi Merge", createdAtMs: 1_795_413_900_000, updatedAtMs: 1_795_413_905_000,
            segments: [
                .init(startedAtMs: 1_795_413_900_000, endedAtMs: 1_795_413_901_200, targetLanguage: "en", mode: "live_translate",
                      audioFile: seg0.relativePath, audioDurationMs: seg0.durationMs, audioMime: seg0.mimeType),
                .init(startedAtMs: 1_795_413_903_000, endedAtMs: 1_795_413_904_400, targetLanguage: "en", mode: "live_translate",
                      audioFile: seg1.relativePath, audioDurationMs: seg1.durationMs, audioMime: seg1.mimeType),
            ],
            rows: []
        )
        let mergedExport = try await SessionAudioMerger.prepareExportURL(for: multiSession, store: store)
        defer { try? FileManager.default.removeItem(at: mergedExport.url.deletingLastPathComponent()) }
        XCTAssertTrue(mergedExport.isTemporary)
        XCTAssertTrue(mergedExport.url.lastPathComponent.hasSuffix(".m4a"))

        let share = try await SessionAudioMerger.prepareFriendlyShareURL(for: singleSession, store: store)
        XCTAssertTrue(FileManager.default.fileExists(atPath: share.path))

        let mergedDurationMs = await SessionAudioMerger.durationMs(of: mergedExport.url)
        let expectedSum = seg0.durationMs + seg1.durationMs
        XCTAssertEqual(Double(mergedDurationMs), Double(expectedSum), accuracy: 300.0)

        let player = try AVAudioPlayer(contentsOf: mergedExport.url)
        XCTAssertTrue(player.prepareToPlay())
        XCTAssertGreaterThan(player.duration, 2.2)
        try store.clearAllAudio()
        XCTAssertFalse(FileManager.default.fileExists(atPath: share.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: mergedExport.url.path))
    }

    func testLowStorageDegradesWithoutBlocking() async throws {
        let sessionID = SessionRecord.newID()
        let recorder = RawAudioRecorder(
            store: store,
            minimumFreeBytes: 100 * 1024 * 1024,
            availableSpace: { _ in 50 * 1024 * 1024 }
        )
        let degraded = expectation(description: "low storage degraded")
        recorder.onDegraded = { reason in
            if reason == .lowStorage { degraded.fulfill() }
        }
        XCTAssertFalse(recorder.start(sessionID: sessionID, segmentIndex: 0))
        await fulfillment(of: [degraded], timeout: 2.0)
        recorder.append(makeSinePCM(seconds: 0.2))
        let result = await recorder.finish()
        XCTAssertNil(result)
    }

    @MainActor
    func testRecorderModelAudioOnlySessionAndToggleOff() async throws {
        let suiteID = UUID().uuidString.lowercased()
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteID))
        let endpoint = "wss://\(suiteID).invalid/live"
        let account = "livetranslate:" + endpoint
        defer {
            let query = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: Bundle.main.bundleIdentifier!,
                kSecAttrAccount as String: account,
            ] as [String: Any]
            SecItemDelete(query as CFDictionary)
            suite.removePersistentDomain(forName: suiteID)
        }

        var sockets: [FakeLiveSession] = []
        let engine = TranslationEngine(monitorNetwork: false, factory: { _ in
            let s = FakeLiveSession()
            sockets.append(s)
            return s
        })
        let model = RecorderModel(defaults: suite, store: store, engine: engine)
        model.options.liveActivity = false
        try model.apply(LiveTranslateConfiguration(endpoint: endpoint), key: "test-key")
        let capture: RecorderModel.Capture = { _, _, _ in }

        // 1. Audio-only recording (no finalized text) must be preserved with "录音会话" title.
        model.start(capture: capture)
        let deadline1 = ContinuousClock.now.advanced(by: .seconds(3))
        while model.preparing, ContinuousClock.now < deadline1 {
            try await Task.sleep(for: .milliseconds(10))
        }
        let socket1 = try XCTUnwrap(sockets.last)
        socket1.onReady?()
        let pcm = makeSinePCM(seconds: 1.0, frequency: 440)
        var offset = 0
        while offset < pcm.count {
            let end = min(offset + AudioMixer.chunkBytes, pcm.count)
            model.ingestCapturedPCM(pcm.subdata(in: offset..<end))
            offset = end
        }
        model.stop()
        socket1.onEnd?(nil)
        await model.library.waitForIO()

        let saved = try XCTUnwrap(store.list().first)
        XCTAssertTrue(saved.rows.isEmpty)
        XCTAssertTrue(saved.hasAudio)
        XCTAssertTrue(saved.title.hasSuffix(" 录音会话"))
        XCTAssertGreaterThan(saved.totalAudioDurationMs, 700)

        // 2. With saveAudio == false, no audio file is created for the new session.
        model.library.selectedID = nil
        model.library.saveAudio = false
        XCTAssertTrue(model.canPlayHistory)
        model.audioPlayer.load(session: saved, store: store)
        XCTAssertTrue(model.audioPlayer.hasPlayableAudio)
        model.start(capture: capture)
        XCTAssertFalse(model.canPlayHistory)
        XCTAssertFalse(model.audioPlayer.hasPlayableAudio)
        let deadline2 = ContinuousClock.now.advanced(by: .seconds(3))
        while model.preparing, ContinuousClock.now < deadline2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        let socket2 = try XCTUnwrap(sockets.last)
        socket2.onReady?()
        model.library.selectedID = saved.id
        model.audioPlayer.load(session: saved, store: store)
        XCTAssertFalse(model.canPlayHistory)
        XCTAssertFalse(model.audioPlayer.seekToRow(segment: 0, offsetMs: 0))
        model.ingestCapturedPCM(makeSinePCM(seconds: 0.5, frequency: 440))
        socket2.text("1", "Text only", "纯文字")
        model.stop()
        socket2.onEnd?(nil)
        await model.library.waitForIO()

        let textOnly = try XCTUnwrap(store.list().first(where: { $0.id != saved.id }))
        XCTAssertFalse(textOnly.hasAudio)
        XCTAssertEqual(textOnly.rows.map(\.source), ["Text only"])
    }
}
