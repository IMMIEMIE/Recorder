import XCTest
@testable import Shengjian

@MainActor
private final class FakeTurnRecognizer: TurnRecognizer {
    var usesModelFinals = false
    var provisionalEnding = false
    private(set) var finalized: ((String, Int64) -> Void)?
    private(set) var languages: [String] = []
    private(set) var received: [Data] = []
    private(set) var finishes = 0
    private(set) var partial: ((String) -> Void)?
    private(set) var ended: ((Result<String, Error>) -> Void)?

    func start(language: String, partial: @escaping (String) -> Void,
               finalized: @escaping (String, Int64) -> Void,
               ended: @escaping (Result<String, Error>) -> Void) async throws {
        self.finalized = finalized
        languages.append(language)
        self.partial = partial
        self.ended = ended
    }

    func append(_ pcm: Data) { received.append(pcm) }
    func finish() { finishes += 1 }
    func cancel() { partial = nil; finalized = nil; ended = nil }
}

@MainActor
private final class FakeDuoReader: DuoReading {
    private(set) var texts: [String] = []
    private(set) var languages: [String] = []
    private(set) var stops = 0

    func speak(_ text: String, language: String) -> Bool {
        texts.append(text)
        languages.append(language)
        return true
    }

    func stop() { stops += 1 }
}

@MainActor
private final class TestDuoTranslator: DuoTranslating {
    var requests: [String] = []
    func translate(_ job: GraphTranslationJob) async throws -> GraphTranslationOutput {
        XCTAssertFalse(job.ai)
        XCTAssertTrue(job.automatic)
        XCTAssertEqual(job.texts.count, 1)
        requests.append(job.texts[0])
        await Task.yield()
        return GraphTranslationOutput(translations: ["Sentence \(requests.count)"], source: "zh-Hans")
    }
    func cancel() {}
}

@MainActor
final class PhoneDuoTests: XCTestCase {
    func testModelDraftAndTemporaryPeriodAreNeverTranslatedOrSpoken() async throws {
        let voice = FakeDuoReader()
        let (pair, speech, library, _) = try await makePair(voice: voice)
        speech.usesModelFinals = true
        pair.connection(true)
        pair.begin(watch: "en", phone: "zh")
        pair.readIncoming = true
        let turn = UUID()
        pair.receive(.start(turn))
        try await waitForMicrophone(pair)
        for i in 0..<260 { pair.receive(.audio(turn, i, Data(repeating: 0, count: 8000))) }
        XCTAssertEqual(speech.finishes, 0)
        XCTAssertEqual(speech.received.count, 260)
        speech.partial?("Go.")
        let row = try XCTUnwrap(pair.state.lines.first?.id)
        for draft in ["Go to", "Go to the station, get a ticket and take the train to the airport."] {
            speech.partial?(draft)
            XCTAssertEqual(pair.state.lines.map(\.original), [draft])
            XCTAssertNil(pair.translation)
        }
        XCTAssertTrue(voice.texts.isEmpty)
        XCTAssertNil(library.recordingID)
        let sentence = "Go to the station, get a ticket and take the train to the airport."
        speech.finalized?(sentence, 4200)
        XCTAssertEqual(pair.state.lines.first?.id, row)
        let job = try XCTUnwrap(pair.translation)
        XCTAssertEqual(job.texts, [sentence])
        speech.partial?("Go.")
        speech.finalized?("Go.", 600)
        pair.translated(job.id, .success(.init(translations: ["去车站买票，乘火车去机场。"], source: "en")))
        let next = try XCTUnwrap(pair.translation)
        XCTAssertEqual(next.texts, ["Go."])
        pair.translated(next.id, .success(.init(translations: ["走吧。"], source: "en")))
        XCTAssertEqual(voice.texts, ["去车站买票，乘火车去机场。", "走吧。"])
        XCTAssertTrue(pair.listening)
        pair.receive(.end(turn, 260))
        speech.ended?(.success(""))
        XCTAssertEqual(pair.state.stage, .ready)
        XCTAssertEqual(library.selected?.rows.map(\.source), [sentence, "Go."])
        XCTAssertEqual(voice.texts.count, 2)
    }

    func testRevisedPunctuationDoesNotLockInAnOldBoundaryOrSpeakTwice() async throws {
        let voice = FakeDuoReader()
        let (pair, speech, _, _) = try await makePair(voice: voice)
        pair.connection(true)
        pair.begin(watch: "en", phone: "zh")
        pair.readIncoming = true
        let turn = UUID()
        pair.receive(.start(turn))
        try await waitForMicrophone(pair)
        pair.receive(.audio(turn, 0, Data([1, 0])))
        speech.partial?("Go.")
        let first = try XCTUnwrap(pair.translation)
        pair.translated(first.id, .success(.init(translations: ["走吧。"], source: "en")))
        speech.partial?("Go to")
        XCTAssertNil(pair.translation)
        speech.partial?("Go to the station.")
        let correction = try XCTUnwrap(pair.translation)
        XCTAssertEqual(correction.texts, ["Go to the station."])
        pair.translated(correction.id, .success(.init(translations: ["去车站。"], source: "en")))
        XCTAssertEqual(pair.state.lines.map(\.translation), ["去车站。"])
        XCTAssertEqual(voice.texts, ["走吧。"])
    }

    func testDictationPreviewDoesNotTurnTemporaryPeriodOrMetadataIntoASentence() async throws {
        let (phone, speech, _, _) = try await makePair()
        phone.connection(true)
        phone.begin(watch: "zh", phone: "en")
        phone.tapPhone()
        try await waitForMicrophone(phone)
        speech.provisionalEnding = true
        speech.partial?("Go.")
        XCTAssertNil(phone.translation)
        speech.provisionalEnding = false
        speech.partial?("Go to the station")
        XCTAssertNil(phone.translation)
        speech.provisionalEnding = true
        speech.partial?("Go to the station.")
        XCTAssertNil(phone.translation)
        speech.provisionalEnding = false
        speech.partial?("Go to the station.")
        XCTAssertEqual(phone.translation?.texts, ["Go to the station."])
        XCTAssertEqual(phone.state.lines.count, 1)
    }

    func testStopImmediatelyAfterRolloverKeepsConfirmedTail() async throws {
        let (pair, speech, library, _) = try await makePair()
        pair.connection(true)
        pair.begin(watch: "en", phone: "zh")
        let turn = UUID()
        pair.receive(.start(turn))
        try await waitForMicrophone(pair)
        speech.partial?("Tickets are ready. The")
        let frame = Data(repeating: 0, count: 8000)
        for i in 0..<164 { pair.receive(.audio(turn, i, frame)) }
        speech.ended?(.success("Tickets are ready. The."))
        pair.receive(.end(turn, 164))
        XCTAssertEqual(library.selected?.rows.map(\.source), ["Tickets are ready.", "The"])
    }

    func testWindowChangeCarriesUnfinishedWordsIntoNextModelSentence() async throws {
        let (pair, speech, library, _) = try await makePair()
        pair.connection(true)
        pair.begin(watch: "en", phone: "zh")
        let turn = UUID()
        pair.receive(.start(turn))
        try await waitForMicrophone(pair)
        speech.partial?("Tickets are ready. The")
        let first = try XCTUnwrap(pair.translation)
        let tail = try XCTUnwrap(pair.state.lines.last?.id)
        let frame = Data(repeating: 0, count: 8000)
        for i in 0..<164 { pair.receive(.audio(turn, i, frame)) }
        XCTAssertEqual(speech.finishes, 1)
        speech.ended?(.success("Tickets are ready. The."))
        XCTAssertEqual(library.selected?.rows.map(\.source), ["Tickets are ready."])
        pair.receive(.audio(turn, 164, frame))
        try await waitForSegment(2, in: speech)
        speech.partial?("train is")
        XCTAssertEqual(pair.state.lines.last?.original, "The train is")
        XCTAssertEqual(pair.state.lines.last?.id, tail)
        pair.translated(first.id, .success(.init(translations: ["票已备好。"], source: "en")))
        XCTAssertNil(pair.translation)
        pair.receive(.end(turn, 165))
        speech.ended?(.success("train is here."))
        let next = try XCTUnwrap(pair.translation)
        XCTAssertEqual(next.texts, ["The train is here."])
        pair.translated(next.id, .success(.init(translations: ["火车到了。"], source: "en")))
        XCTAssertEqual(library.selected?.rows.map(\.source), ["Tickets are ready.", "The train is here."])
    }

    func testFullWatchTurnStreamsWithoutWaitingForTheViewOrEndOfCapture() async throws {
        let voice = FakeDuoReader(), translator = TestDuoTranslator()
        let (phone, speech, _, _) = try await makePair(voice: voice, translator: translator)
        phone.connection(true)
        phone.begin(watch: "zh", phone: "en")
        phone.readIncoming = true
        let id = UUID()
        phone.receive(.start(id))
        try await waitForMicrophone(phone)
        let frame = Data(repeating: 1, count: 8000)
        var transcript = ""
        // 160 quarter-second frames and eight partial results. All sentences
        // must be submitted even if several partials precede the first answer.
        for sequence in 0..<160 {
            phone.receive(.audio(id, sequence, frame))
            if sequence % 20 == 19 {
                transcript += "第\(sequence / 20 + 1)句。"
                speech.partial?(transcript)
            }
        }
        let limit = ContinuousClock.now.advanced(by: .seconds(2))
        while voice.texts.count < 8, ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(speech.received.count, 160)
        XCTAssertTrue(phone.listening)
        XCTAssertEqual(translator.requests.joined(), transcript)
        XCTAssertEqual(voice.texts, (1...8).map { "Sentence \($0)" })
        phone.receive(.end(id, 160))
        speech.ended?(.success(transcript.replacingOccurrences(of: "。", with: "！")))
        XCTAssertEqual(phone.state.stage, .ready)
        XCTAssertEqual(phone.state.lines.map(\.translation), voice.texts)
        XCTAssertEqual(voice.texts.count, 8)
    }

    func testLocalTranslatorRejectsCloudJobsAndPassesThroughNumbers() async throws {
        let engine = DuoTranslator()
        let local = GraphTranslationJob(id: UUID(), texts: ["3.50"], source: "en",
                                        target: "zh-Hans", ai: false, automatic: true)
        let output = try await engine.translate(local)
        XCTAssertEqual(output.translations, ["3.50"])
        let invalid = GraphTranslationJob(id: UUID(), texts: ["Test"], source: "en",
                                          target: "zh-Hans", ai: true, automatic: true)
        do {
            _ = try await engine.translate(invalid)
            XCTFail("Unexpected cloud request")
        } catch { XCTAssertEqual(error.localizedDescription, tr("gt_privacy")) }
    }

    func testLastDraftIsPublishedEvenWhenNoFurtherWordsArrive() async throws {
        let (phone, speech, _, _) = try await makePair()
        phone.connection(true)
        phone.begin(watch: "zh", phone: "en")
        phone.tapPhone()
        try await waitForMicrophone(phone)
        let before = phone.outgoing.revision
        speech.partial?("Come")
        speech.partial?("Come with me")
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertGreaterThan(phone.outgoing.revision, before)
        XCTAssertEqual(phone.outgoing.lines.last?.original, "Come with me")
    }

    func testWatchDiscoveryTracksInstallationAndRealDisconnect() {
        var watch = WatchPresence()
        XCTAssertEqual(watch.update(activated: false, paired: false, installed: false, reachable: false), .checking)
        XCTAssertEqual(watch.update(activated: true, paired: false, installed: false, reachable: false), .unpaired)
        XCTAssertEqual(watch.update(activated: true, paired: true, installed: false, reachable: false), .notInstalled)
        XCTAssertEqual(watch.update(activated: true, paired: true, installed: true, reachable: false), .waiting)
        XCTAssertEqual(watch.update(activated: true, paired: true, installed: true, reachable: true,
                                    received: false), .connected)
        XCTAssertNil(watch.expires)
        XCTAssertEqual(watch.update(activated: true, paired: true, installed: true, reachable: false), .waiting)
    }

    func testIncomingHelloBridgesStaleInstallStateUntilExpiryOrUnpair() {
        let start = ContinuousClock.now
        var watch = WatchPresence()
        XCTAssertEqual(watch.update(activated: true, paired: true, installed: false, reachable: false,
                                    received: true, now: start), .connected)
        XCTAssertEqual(watch.update(activated: true, paired: true, installed: true, reachable: false,
                                    now: start.advanced(by: .seconds(5))), .connected)
        XCTAssertEqual(watch.update(activated: true, paired: true, installed: true, reachable: false,
                                    now: start.advanced(by: .seconds(9))), .waiting)
        XCTAssertNil(watch.expires)
        XCTAssertEqual(watch.update(activated: true, paired: true, installed: true, reachable: false,
                                    received: true), .connected)
        XCTAssertEqual(watch.update(activated: true, paired: false, installed: false, reachable: false), .unpaired)
        XCTAssertNil(watch.expires)
    }

    func testWatchStatusUpdatesNeverStartMicrophonesOrTransferConversationToAnotherWatch() async throws {
        let (pair, speech, library, _) = try await makePair()
        XCTAssertEqual(pair.watchStatus, .checking)
        for status: WatchStatus in [.unsupported, .unpaired, .notInstalled, .waiting, .connected] {
            pair.connection(status)
            XCTAssertEqual(pair.watchStatus, status)
            XCTAssertEqual(pair.reachable, status == .connected)
            XCTAssertFalse(pair.active)
            XCTAssertFalse(pair.phoneCanSpeak)
        }
        pair.begin(watch: "zh", phone: "en")
        let id = pair.state.sessionID
        pair.connection(.waiting)
        XCTAssertTrue(pair.phoneCanSpeak)
        pair.connection(.connected)
        XCTAssertTrue(pair.phoneCanSpeak)
        XCTAssertEqual(pair.state.sessionID, id)
        pair.connection(.checking)
        pair.connection(.connected)
        XCTAssertNotEqual(pair.state.sessionID, id)
        XCTAssertFalse(pair.active)
        XCTAssertTrue(speech.languages.isEmpty)
        XCTAssertNil(library.recordingID)
    }

    func testLateRepliesCannotReopenAnEndedConversationOrReplaySpeech() {
        var cursor = DuoSnapshotCursor()
        var original = DuoSnapshot(stage: .ready)
        XCTAssertTrue(cursor.accept(original, resuming: true))
        XCTAssertFalse(cursor.accept(original, resuming: false))
        XCTAssertTrue(cursor.accept(original, resuming: true))
        var next = original
        next.revision += 1
        XCTAssertTrue(cursor.accept(next, resuming: false))
        XCTAssertFalse(cursor.accept(original, resuming: true))
        XCTAssertTrue(cursor.accept(DuoSnapshot(), resuming: false))
        original.revision = 100
        XCTAssertFalse(cursor.accept(original, resuming: true))
        XCTAssertTrue(cursor.accept(DuoSnapshot(stage: .ready), resuming: false))
        XCTAssertFalse(cursor.accept(next, resuming: false))
    }

    func testBacklogBatchesWithoutMixingAudioOrDelayingTurnEnd() throws {
        let first = UUID(), second = UUID()
        let frame = Data(repeating: 2, count: 8_000)
        var queue = (0..<7).map { DuoPacket.audio(first, $0, frame) }
        queue += [.end(first, 7), .start(second), .audio(second, 0, frame), .cancel(second)]
        let original = queue
        var received: [DuoPacket] = []
        var counts: [Int] = []
        while !queue.isEmpty {
            let batch = DuoPacket.takeNext(from: &queue)
            counts.append(batch.count)
            let data = try PropertyListEncoder().encode(batch)
            XCTAssertLessThan(data.count, 52_000)
            received += try PropertyListDecoder().decode([DuoPacket].self, from: data)
        }
        XCTAssertEqual(received, original)
        XCTAssertEqual(counts, [5, 2, 1, 1, 1, 1])
    }

    // The link is never activated. Deliver packets directly, including out-of-order
    // and stale ones. Both capture and recognition stay disconnected from hardware.
    private func makePair(voice: DuoReading? = nil, translator: DuoTranslating? = nil, link: DuoLink? = nil)
        async throws -> (PhoneDuo, FakeTurnRecognizer, SessionLibrary, SessionStore) {
        let name = "Shengjian.DuoTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        let store = SessionStore(directory: directory)
        let library = SessionLibrary(store: store, defaults: defaults)
        let speech = FakeTurnRecognizer()
        let pair = PhoneDuo(library: library, speech: speech, link: link ?? DuoLink(), translator: translator, defaults: defaults,
                            voice: voice, capture: {})
        pair.offline = true
        addTeardownBlock {
            await pair.close()
            await library.waitForIO()
            UserDefaults.standard.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: directory)
        }
        await library.waitForIO()
        return (pair, speech, library, store)
    }

    private func waitForMicrophone(_ pair: PhoneDuo) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while pair.state.stage == .preparing, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(pair.listening)
    }

    private func waitForSegment(_ number: Int, in speech: FakeTurnRecognizer) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while speech.languages.count < number, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(speech.languages.count, number)
    }

    func testPendingTranslationsSurviveRecognitionChangesAndSilentStop() async throws {
        let voice = FakeDuoReader()
        let (phone, speech, library, store) = try await makePair(voice: voice)
        phone.connection(true)
        phone.begin(watch: "zh", phone: "en")
        phone.readIncoming = true
        let turn = UUID()
        phone.receive(.start(turn))
        try await waitForMicrophone(phone)
        phone.receive(.audio(turn, 0, Data([1, 0])))
        let oldPartial = try XCTUnwrap(speech.partial)
        let oldFinal = try XCTUnwrap(speech.ended)
        oldPartial("第一句。第二句。")
        let first = try XCTUnwrap(phone.translation)
        oldFinal(.success("第一句。第二句。"))
        XCTAssertTrue(phone.listening)
        phone.receive(.audio(turn, 1, Data([2, 0])))
        try await waitForSegment(2, in: speech)
        speech.partial?("第三")
        speech.partial?("第三句。第")
        oldPartial("上一段的延迟结果。")
        oldFinal(.success("过期。"))
        speech.partial?("第三句。第四句。")
        let sources = ["第一句。", "第二句。", "第三句。", "第四句。"]
        let translations = ["One.", "Two.", "Three.", "Four."]
        XCTAssertEqual(phone.state.turnID, turn)
        XCTAssertEqual(phone.state.lines.map(\.original), sources)
        XCTAssertEqual(phone.translation?.id, first.id)
        for (source, answer) in zip(sources, translations) {
            let job = try XCTUnwrap(phone.translation)
            XCTAssertEqual(job.texts, [source])
            phone.translated(job.id, .success(.init(translations: [answer], source: "zh-Hans")))
        }
        speech.ended?(.success("第三句。第四句。"))
        XCTAssertTrue(phone.listening)
        XCTAssertEqual(voice.texts, translations)
        phone.receive(.audio(turn, 2, Data([0, 0])))
        try await waitForSegment(3, in: speech)
        phone.receive(.end(turn, 3))
        speech.ended?(.success(""))
        XCTAssertEqual(phone.state.stage, .ready)
        XCTAssertTrue(phone.state.message.isEmpty)
        XCTAssertEqual(phone.state.lines.map(\.translation), translations)
        XCTAssertEqual(voice.texts, translations)
        phone.close()
        await library.waitForIO()
        let rows = try XCTUnwrap(store.list().first).rows
        XCTAssertEqual(rows.map(\.source), sources)
        XCTAssertEqual(rows.map(\.translation), translations)
    }

    func testOneMinuteOfWatchAudioRollsRecognitionWithoutLosingFrames() async throws {
        let (phone, speech, _, _) = try await makePair()
        phone.connection(true)
        phone.begin(watch: "zh", phone: "en")
        let turn = UUID()
        phone.receive(.start(turn))
        try await waitForMicrophone(phone)
        // 240 quarter-second frames cross the former 45-second byte cap.
        let frames = (0..<240).map { Data(repeating: UInt8($0), count: 8_000) }
        for (index, frame) in frames.enumerated() {
            phone.receive(.audio(turn, index, frame))
            // Keep sending for two seconds while the first final is pending.
            if speech.finishes == 1 && speech.languages.count == 1 && index + 1 - speech.received.count == 8 {
                speech.ended?(.success("第一段。"))
                XCTAssertTrue(phone.listening)
                try await waitForSegment(2, in: speech)
            }
        }
        XCTAssertEqual(speech.finishes, 1)
        XCTAssertEqual(speech.languages, ["zh", "zh"])
        XCTAssertEqual(phone.state.turnID, turn)
        XCTAssertTrue(phone.listening)
        XCTAssertEqual(speech.received, frames)
        phone.receive(.end(turn, frames.count))
        speech.ended?(.success("第二段。"))
        for answer in ["First.", "Second."] {
            let job = try XCTUnwrap(phone.translation)
            phone.translated(job.id, .success(.init(translations: [answer], source: "zh-Hans")))
        }
        XCTAssertTrue(phone.phoneCanSpeak)
        XCTAssertEqual(phone.state.lines.map(\.original), ["第一段。", "第二段。"])
    }

    func testStopDuringRolloverDrainsTheBufferedTailExactlyOnce() async throws {
        let (phone, speech, _, _) = try await makePair()
        phone.connection(true)
        phone.begin(watch: "zh", phone: "en")
        let id = UUID()
        phone.receive(.start(id))
        try await waitForMicrophone(phone)
        let quiet = Data(repeating: 0, count: 8_000)
        for i in 0..<164 { phone.receive(.audio(id, i, quiet)) }
        XCTAssertEqual(speech.finishes, 1)
        let tail = Data([3, 0, 4, 0])
        phone.receive(.audio(id, 164, tail))
        phone.receive(.end(id, 165))
        XCTAssertFalse(phone.listening)
        XCTAssertEqual(speech.received.count, 164)
        speech.ended?(.success("先走。"))
        try await waitForSegment(2, in: speech)
        XCTAssertEqual(speech.received.last, tail)
        XCTAssertEqual(speech.received.count, 165)
        XCTAssertEqual(speech.finishes, 2)
        speech.ended?(.success("等我。"))
        for text in ["Go.", "Wait."] {
            let job = try XCTUnwrap(phone.translation)
            phone.translated(job.id, .success(.init(translations: [text], source: "zh-Hans")))
        }
        XCTAssertTrue(phone.phoneCanSpeak)
        XCTAssertEqual(phone.state.lines.map(\.translation), ["Go.", "Wait."])
    }

    func testPhoneTurnKeepsTheSameMicAcrossAnEarlySpeechFinal() async throws {
        let (phone, speech, library, _) = try await makePair()
        phone.connection(true)
        phone.begin(watch: "zh", phone: "en")
        phone.tapPhone()
        try await waitForMicrophone(phone)
        let turn = try XCTUnwrap(phone.state.turnID)
        speech.ended?(.success("Keep talking."))
        XCTAssertTrue(phone.listening)
        XCTAssertEqual(phone.state.turnID, turn)
        XCTAssertEqual(phone.state.speaker, .phone)
        phone.tapPhone()
        let job = try XCTUnwrap(phone.translation)
        phone.translated(job.id, .success(.init(translations: ["继续说。"], source: "en")))
        XCTAssertTrue(phone.phoneCanSpeak)
        XCTAssertEqual(library.selected?.rows.map(\.translation), ["继续说。"])
        XCTAssertEqual(speech.languages, ["en"])
    }

    func testContinuousTurnTrimsOnlyTheDisplayWhileKeepingHistory() async throws {
        let (phone, speech, library, store) = try await makePair()
        phone.connection(true)
        phone.begin(watch: "zh", phone: "en")
        let turn = UUID()
        phone.receive(.start(turn))
        try await waitForMicrophone(phone)
        let sources = (1...210).map { "第\($0)句。" }
        let answers = (1...210).map { "Sentence \($0)." }
        for segment in 0..<5 {
            phone.receive(.audio(turn, segment, Data([1, 0])))
            try await waitForSegment(segment + 1, in: speech)
            let range = segment * 42..<(segment + 1) * 42
            let text = sources[range].joined()
            speech.partial?(text)
            for index in range {
                let job = try XCTUnwrap(phone.translation)
                XCTAssertEqual(job.texts, [sources[index]])
                phone.translated(job.id, .success(.init(translations: [answers[index]], source: "zh-Hans")))
            }
            speech.ended?(.success(text))
        }
        XCTAssertTrue(phone.listening)
        XCTAssertEqual(phone.state.lines.map(\.original), Array(sources.suffix(200)))
        XCTAssertEqual(phone.state.wireValue.lines.map(\.translation), Array(answers.suffix(32)))
        library.flush()
        await library.waitForIO()
        let rows = try XCTUnwrap(store.list().first).rows
        XCTAssertEqual(rows.map(\.source), sources)
        XCTAssertEqual(rows.map(\.translation), answers)
    }

    func testNeitherReachabilityNorRemoteRequestsCanBypassPhoneConsent() async throws {
        let (pair, speech, library, _) = try await makePair()
        let id = UUID()
        pair.begin(watch: "zh", phone: "en")
        XCTAssertFalse(pair.active)
        pair.connection(true)
        pair.begin(watch: "zh", phone: "zh")
        pair.receive(.hello)
        pair.receive(.start(id))
        pair.receive(.audio(id, 0, Data([1, 0])))
        pair.receive(.end(id, 1))
        pair.tapPhone()
        await Task.yield()
        XCTAssertEqual(pair.state.stage, .inactive)
        XCTAssertTrue(speech.languages.isEmpty)
        XCTAssertTrue(speech.received.isEmpty)
        XCTAssertNil(library.recordingID)
    }

    func testOrderedWatchAudioAndPhoneReplyPreserveBothDirectionsInOneSession() async throws {
        let (pair, speech, library, store) = try await makePair()
        pair.connection(true)
        pair.begin(watch: "zh", phone: "en")
        let first = UUID()
        pair.receive(.start(first))
        // The phone has not granted this turn yet.
        pair.receive(.audio(first, 0, Data([9, 9])))
        try await waitForMicrophone(pair)
        let frame = Data(repeating: 3, count: 8000)
        let tail = Data([2, 0])
        pair.receive(.audio(first, 0, frame))
        pair.receive(.audio(first, 1, tail))
        XCTAssertEqual(speech.received, [frame, tail])
        speech.partial?("你")
        speech.partial?("你好")
        XCTAssertEqual(pair.state.lines.map(\.original), ["你好"])
        XCTAssertEqual(pair.state.lines.last?.final, false)
        XCTAssertNil(library.recordingID)
        pair.receive(.end(first, 2))
        XCTAssertEqual(pair.state.stage, .processing)
        XCTAssertEqual(speech.finishes, 1)
        speech.ended?(.success("你好。"))
        let forward = try XCTUnwrap(pair.translation)
        XCTAssertNotEqual(forward.id, first)
        XCTAssertEqual(forward.source, "zh-Hans")
        XCTAssertEqual(forward.target, "en")
        XCTAssertEqual(forward.texts, ["你好。"])
        XCTAssertFalse(forward.ai)
        pair.translated(forward.id, .success(.init(translations: ["Hello."], source: "zh-Hans")))
        XCTAssertEqual(pair.state.stage, .ready)
        let recording = try XCTUnwrap(library.recordingID)

        pair.tapPhone()
        try await waitForMicrophone(pair)
        let second = try XCTUnwrap(pair.state.turnID)
        XCTAssertEqual(speech.languages, ["zh", "en"])
        XCTAssertEqual(pair.state.speaker, .phone)
        // Even a packet with the phone turn ID must not reach its recognizer.
        pair.receive(.audio(second, 0, tail))
        pair.receive(.end(second, 1))
        XCTAssertEqual(speech.received.count, 2)
        XCTAssertTrue(pair.listening)
        pair.tapPhone()
        speech.ended?(.success("Good morning."))
        let reverse = try XCTUnwrap(pair.translation)
        XCTAssertEqual(reverse.source, "en")
        XCTAssertEqual(reverse.target, "zh-Hans")
        XCTAssertFalse(reverse.ai)
        pair.translated(forward.id, .success(.init(translations: ["Stale"], source: "en")))
        XCTAssertEqual(pair.translation?.id, reverse.id)
        pair.translated(reverse.id, .success(.init(translations: ["早上好。"], source: "en")))
        XCTAssertEqual(pair.state.lines.map(\.speaker), [.watch, .phone])
        XCTAssertEqual(pair.state.lines.map(\.translation), ["Hello.", "早上好。"])
        XCTAssertTrue(pair.state.lines.allSatisfy(\.final))
        XCTAssertEqual(library.recordingID, recording)
        pair.close()
        XCTAssertNil(library.recordingID)
        XCTAssertTrue(pair.state.lines.isEmpty)
        await library.waitForIO()
        let history = store.list()
        XCTAssertEqual(history.count, 1)
        let rows = try XCTUnwrap(history.first).rows
        XCTAssertEqual(rows.map(\.source), ["你好。", "Good morning."])
        XCTAssertEqual(rows.map(\.translation), ["Hello.", "早上好。"])
        XCTAssertEqual(rows.map(\.languages), [.init(target: "en", source: "zh", speaker: "A"),
                                               .init(target: "zh", source: "en", speaker: "B")])
    }

    func testInvalidFirstPacketRejectedAndDuplicateAudioNotAppended() async throws {
        let (pair, speech, library, _) = try await makePair()
        pair.connection(true)
        pair.begin(watch: "zh", phone: "en")
        let frame = Data([1, 0])
        for invalid: (UUID) -> DuoPacket in [
            { .audio($0, 1, frame) }, { .audio($0, 0, Data()) },
            { .audio($0, 0, Data([1])) }, { .audio($0, 0, Data(repeating: 1, count: 8002)) },
            { .end($0, 0) }
        ] {
            let id = UUID()
            pair.receive(.start(id))
            try await waitForMicrophone(pair)
            pair.receive(invalid(id))
            XCTAssertEqual(pair.state.stage, .ready)
            XCTAssertFalse(pair.state.message.isEmpty)
        }
        XCTAssertTrue(speech.received.isEmpty)
        let id = UUID()
        pair.receive(.start(id))
        try await waitForMicrophone(pair)
        pair.receive(.audio(id, 0, frame))
        speech.partial?("未完成")
        pair.receive(.audio(id, 0, frame))
        XCTAssertTrue(pair.listening)
        XCTAssertEqual(speech.received, [frame])
        XCTAssertEqual(pair.state.lines.map(\.original), ["未完成"])
        pair.receive(.cancel(id))
        XCTAssertTrue(pair.state.lines.isEmpty)
        XCTAssertNil(pair.translation)
        XCTAssertEqual(speech.finishes, 0)
        XCTAssertTrue(library.sessions.isEmpty)
    }

    func testTurnCollisionDisconnectAndCloseDiscardDelayedCallbacks() async throws {
        let (pair, speech, library, _) = try await makePair()
        pair.connection(true)
        pair.begin(watch: "zh", phone: "en")
        let old = UUID(), next = UUID()
        pair.receive(.start(old))
        try await waitForMicrophone(pair)
        let latePartial = try XCTUnwrap(speech.partial)
        let lateResult = try XCTUnwrap(speech.ended)
        pair.tapPhone()
        pair.receive(.start(next))
        XCTAssertEqual(pair.state.turnID, old)
        XCTAssertEqual(pair.state.speaker, .watch)
        latePartial("临时")
        pair.connection(false)
        XCTAssertTrue(pair.phoneCanSpeak)
        XCTAssertFalse(pair.listening)
        XCTAssertTrue(pair.state.lines.isEmpty)
        pair.receive(.start(next))
        XCTAssertNil(pair.state.turnID)

        pair.connection(true)
        pair.receive(.start(old))
        XCTAssertNil(pair.state.turnID)
        pair.receive(.start(next))
        try await waitForMicrophone(pair)
        latePartial("旧的字幕")
        lateResult(.success("旧的结果"))
        pair.receive(.audio(old, 0, Data([0, 0])))
        pair.receive(.end(old, 1))
        pair.receive(.cancel(old))
        XCTAssertTrue(speech.received.isEmpty)
        XCTAssertTrue(pair.state.lines.isEmpty)
        XCTAssertNil(pair.translation)
        XCTAssertEqual(pair.state.turnID, next)
        let delayed = try XCTUnwrap(speech.ended)
        pair.close()
        delayed(.success("late"))
        pair.receive(.start(UUID()))
        XCTAssertFalse(pair.active)
        XCTAssertTrue(pair.state.lines.isEmpty)
        XCTAssertNil(pair.translation)
        XCTAssertTrue(library.sessions.isEmpty)
    }

    func testSnapshotKeepsRecentLinesWithinMessageBudgetAndPacketsRoundTrip() throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let id = UUID()
        // A character limit alone cannot bound multi-code-point graphemes.
        let text = String(repeating: "声笺👩‍👩‍👧‍👧", count: 900)
        var full = DuoSnapshot(stage: .listening, speaker: .watch, turnID: id)
        full.lines = (0..<24).map { i in
            DuoLine(id: i == 23 ? id : UUID(), speaker: .watch, original: "\(i)" + text,
                    translation: "-\(i)" + text, final: i != 23)
        }
        full.message = text
        let limited = full.wireValue
        XCTAssertLessThanOrEqual(limited.lines.count, 32)
        XCTAssertLessThanOrEqual(limited.message.count, 320)
        XCTAssertLessThanOrEqual(limited.message.utf8.count, 5_000)
        XCTAssertEqual(limited.lines.last?.id, id)
        XCTAssertTrue(limited.lines.allSatisfy { $0.original.count <= 900 && $0.translation.count <= 900 })
        XCTAssertTrue(limited.lines.allSatisfy { $0.original.utf8.count <= 5_000 && $0.translation.utf8.count <= 5_000 })
        XCTAssertTrue(limited.lines.allSatisfy { !$0.original.isEmpty && !$0.translation.isEmpty })
        XCTAssertEqual(full.lines.count, 24)
        let messages: [DuoPacket] = [.hello, .start(id), .audio(id, 0, Data(repeating: 0, count: 8000)),
                                     .end(id, 1), .cancel(id), .snapshot(limited)]
        for message in messages {
            let bytes = try encoder.encode(message)
            XCTAssertLessThanOrEqual(bytes.count, 52_000)
            XCTAssertEqual(try PropertyListDecoder().decode(DuoPacket.self, from: bytes), message)
        }
    }

    func testWatchRolloverQueuesEachSentenceDuringSpeechAndSavesInOrder() async throws {
        let (pair, speech, library, store) = try await makePair()
        pair.connection(true)
        pair.begin(watch: "zh", phone: "en")
        let id = UUID()
        pair.receive(.start(id))
        try await waitForMicrophone(pair)
        pair.receive(.audio(id, 0, Data([1, 0])))
        var transcript = TurnSpeech.Transcript()
        XCTAssertTrue(transcript.update("先去车站。", span: 0.2..<1.5))
        speech.partial?(transcript.text)
        let first = try XCTUnwrap(pair.translation)
        XCTAssertEqual(first.texts, ["先去车站。"])
        let firstLine = try XCTUnwrap(pair.state.lines.first?.id)
        XCTAssertTrue(transcript.update("再买", span: 2..<2.4))
        speech.partial?(transcript.text)
        XCTAssertEqual(pair.translation?.id, first.id)
        XCTAssertTrue(first.automatic)
        XCTAssertFalse(first.ai)
        XCTAssertTrue(transcript.update("再买票。最后", span: 2..<3.7))
        speech.partial?(transcript.text)
        XCTAssertEqual(pair.translation?.id, first.id)
        XCTAssertEqual(pair.state.lines.first?.id, firstLine)
        XCTAssertEqual(pair.state.lines.map(\.original), ["先去车站。", "再买票。", "最后"])
        pair.translated(first.id, .success(.init(translations: ["Go to the station."], source: "zh-Hans")))
        XCTAssertTrue(pair.listening)
        XCTAssertEqual(pair.state.lines.first?.translation, "Go to the station.")
        let second = try XCTUnwrap(pair.translation)
        XCTAssertEqual(second.texts, ["再买票。"])
        pair.receive(.end(id, 1))
        XCTAssertTrue(transcript.update("再买票。最后上车。", span: 2..<4.5))
        speech.ended?(transcript.result)
        XCTAssertEqual(pair.state.stage, .processing)
        XCTAssertEqual(pair.translation?.id, second.id)
        pair.translated(first.id, .success(.init(translations: ["Late."], source: "zh")))
        pair.translated(second.id, .success(.init(translations: ["Buy tickets."], source: "zh")))
        let last = try XCTUnwrap(pair.translation)
        XCTAssertEqual(last.texts, ["最后上车。"])
        pair.translated(last.id, .success(.init(translations: ["Board."], source: "zh")))
        XCTAssertTrue(pair.phoneCanSpeak)
        XCTAssertNil(pair.translation)
        let lines = pair.state.wireValue.lines
        XCTAssertEqual(Set(lines.map(\.id)).count, 3)
        XCTAssertTrue(lines.allSatisfy { $0.turnID == id && $0.final })
        XCTAssertEqual(lines.map(\.translation), ["Go to the station.", "Buy tickets.", "Board."])
        pair.close()
        await library.waitForIO()
        let rows = try XCTUnwrap(store.list().first).rows
        XCTAssertEqual(rows.map(\.source), ["先去车站。", "再买票。", "最后上车。"])
        XCTAssertEqual(rows.map(\.translation), lines.map(\.translation))
    }

    func testPhoneReadsEachWatchSentenceOnceWhileStillListening() async throws {
        let voice = FakeDuoReader()
        let (pair, speech, _, _) = try await makePair(voice: voice)
        pair.connection(.connected)
        pair.begin(watch: "zh", phone: "en")
        pair.readIncoming = true
        let id = UUID()
        pair.receive(.start(id))
        try await waitForMicrophone(pair)
        pair.receive(.audio(id, 0, Data([1, 0])))
        let initialStops = voice.stops
        speech.partial?("你好。")
        let first = try XCTUnwrap(pair.translation)
        pair.translated(first.id, .success(.init(translations: ["Hello."], source: "zh-Hans")))
        XCTAssertEqual(pair.state.stage, .listening)
        XCTAssertEqual(voice.texts, ["Hello."])
        speech.partial?("你好。你好。")
        let second = try XCTUnwrap(pair.translation)
        XCTAssertNotEqual(second.id, first.id)
        pair.translated(second.id, .success(.init(translations: ["Hello."], source: "zh-Hans")))
        XCTAssertEqual(pair.state.stage, .listening)
        XCTAssertEqual(voice.texts, ["Hello.", "Hello."])
        XCTAssertEqual(voice.languages, ["en", "en"])
        XCTAssertEqual(voice.stops, initialStops)
        pair.receive(.end(id, 1))
        speech.ended?(.success("你好。你好。"))
        XCTAssertEqual(pair.state.stage, .ready)
        XCTAssertEqual(voice.texts, ["Hello.", "Hello."])
        XCTAssertEqual(voice.stops, initialStops)
    }

    func testMutingWhileTranslationIsPendingStopsVoiceAndKeepsText() async throws {
        let voice = FakeDuoReader()
        let (pair, speech, _, _) = try await makePair(voice: voice)
        pair.connection(.connected)
        pair.begin(watch: "zh", phone: "en")
        pair.readIncoming = true
        let id = UUID()
        pair.receive(.start(id))
        try await waitForMicrophone(pair)
        pair.receive(.audio(id, 0, Data([1, 0])))
        speech.partial?("你好。")
        let job = try XCTUnwrap(pair.translation)
        let beforeMute = voice.stops
        pair.readIncoming = false
        XCTAssertGreaterThan(voice.stops, beforeMute)
        pair.translated(job.id, .success(.init(translations: ["Hello."], source: "zh-Hans")))
        pair.receive(.end(id, 1))
        speech.ended?(.success("你好。"))
        XCTAssertEqual(pair.state.stage, .ready)
        XCTAssertEqual(pair.state.lines.first?.translation, "Hello.")
        XCTAssertTrue(voice.texts.isEmpty)
    }

    func testCorrectedDraftInvalidatesJobAndNeverReplaysTheWrongSentence() async throws {
        let voice = FakeDuoReader()
        let (pair, speech, library, _) = try await makePair(voice: voice)
        pair.connection(true)
        pair.begin(watch: "zh", phone: "en")
        pair.readIncoming = true
        pair.tapPhone()
        try await waitForMicrophone(pair)
        speech.partial?("Take bus five. Go")
        let stale = try XCTUnwrap(pair.translation)
        speech.partial?("Take bus nine. Go ahead.")
        let current = try XCTUnwrap(pair.translation)
        XCTAssertNotEqual(current.id, stale.id)
        XCTAssertEqual(current.texts, ["Take bus nine."])
        pair.translated(stale.id, .success(.init(translations: ["错了"], source: "en")))
        XCTAssertEqual(pair.state.lines.first?.translation, "")
        let beforeFirst = pair.state
        pair.translated(current.id, .success(.init(translations: ["坐九路车。"], source: "en")))
        XCTAssertTrue(pair.listening)
        XCTAssertEqual(pair.state.incomingTranslations(after: beforeFirst), ["坐九路车。"])
        let prior = pair.state
        pair.tapPhone()
        speech.ended?(.success("Take bus nine. Go ahead. Stop here."))
        let next = try XCTUnwrap(pair.translation)
        XCTAssertEqual(next.texts, ["Go ahead."])
        XCTAssertEqual(pair.state.incomingTranslations(after: prior), [])
        pair.translated(next.id, .success(.init(translations: ["往前走。"], source: "en")))
        XCTAssertEqual(pair.state.stage, .processing)
        XCTAssertEqual(pair.state.incomingTranslations(after: prior), ["往前走。"])
        let beforeLast = pair.state
        let last = try XCTUnwrap(pair.translation)
        pair.translated(last.id, .success(.init(translations: ["在这里停。"], source: "en")))
        XCTAssertEqual(pair.state.stage, .ready)
        XCTAssertEqual(pair.state.incomingTranslations(after: beforeLast), ["在这里停。"])
        XCTAssertEqual(pair.state.incomingTranslations(after: prior), ["往前走。", "在这里停。"])
        XCTAssertEqual(pair.state.incomingTranslations(after: pair.state), [])
        XCTAssertEqual(pair.state.incomingTranslations(after: DuoSnapshot()), [])
        XCTAssertTrue(voice.texts.isEmpty)
        XCTAssertEqual(library.selected?.rows.map(\.translation), ["坐九路车。", "往前走。", "在这里停。"])
    }

    func testFailureDoesNotBlockLaterSentencesAndOfflineRetryUpdatesHistoryInPlace() async throws {
        let (pair, speech, library, store) = try await makePair()
        pair.connection(true)
        pair.begin(watch: "zh", phone: "en")
        pair.tapPhone()
        try await waitForMicrophone(pair)
        pair.tapPhone()
        speech.ended?(.success("Hello. Hello. See you."))
        let failed = try XCTUnwrap(pair.translation)
        pair.translated(failed.id, .failure(AIError.message(tr("gt_install"))))
        XCTAssertEqual(pair.state.message, tr("duo_download"))
        XCTAssertEqual(pair.state.lines.first?.failed, true)
        let retry = try XCTUnwrap(pair.state.lines.first?.id)
        pair.retryTranslation(retry)
        let second = try XCTUnwrap(pair.translation)
        XCTAssertNotEqual(failed.id, second.id)
        XCTAssertEqual(second.texts, ["Hello."])
        pair.translated(second.id, .success(.init(translations: ["你好。"], source: "en")))
        let third = try XCTUnwrap(pair.translation)
        pair.translated(third.id, .success(.init(translations: ["再见。"], source: "en")))
        XCTAssertTrue(pair.phoneCanSpeak)
        pair.connection(false)
        pair.retryTranslation(retry)
        let job = try XCTUnwrap(pair.translation)
        XCTAssertNotEqual(job.id, failed.id)
        XCTAssertFalse(job.ai)
        XCTAssertTrue(job.automatic)
        pair.translated(failed.id, .success(.init(translations: ["无效"], source: "en")))
        pair.translated(job.id, .success(.init(translations: ["您好。"], source: "en")))
        XCTAssertTrue(pair.state.lines.allSatisfy { $0.final && $0.failed != true })
        XCTAssertEqual(pair.state.lines.map(\.translation), ["您好。", "你好。", "再见。"])
        pair.close()
        await library.waitForIO()
        let rows = try XCTUnwrap(store.list().first).rows
        XCTAssertEqual(rows.map(\.translation), ["您好。", "你好。", "再见。"])
    }

    func testGapOrDisconnectFinishesOnlyContiguousSpeechAndKeepsLastUsableDraft() async throws {
        for missing in [true, false] {
            let (pair, speech, library, store) = try await makePair()
            pair.connection(true)
            pair.begin(watch: "zh", phone: "en")
            let turn = UUID()
            pair.receive(.start(turn))
            try await waitForMicrophone(pair)
            pair.receive(.audio(turn, 0, Data([1, 0])))
            speech.partial?("第一句。第二句")
            let first = try XCTUnwrap(pair.translation)
            if missing { pair.receive(.audio(turn, 2, Data([2, 0]))) }
            else { pair.connection(false) }
            XCTAssertEqual(speech.finishes, 1)
            XCTAssertEqual(speech.received, [Data([1, 0])])
            speech.ended?(.failure(AIError.message(tr("turn_speech_interrupted"))))
            pair.translated(first.id, .success(.init(translations: ["First."], source: "zh")))
            let second = try XCTUnwrap(pair.translation)
            pair.translated(second.id, .success(.init(translations: ["Second."], source: "zh")))
            pair.connection(true)
            XCTAssertTrue(pair.phoneCanSpeak)
            XCTAssertEqual(pair.state.wireValue.lines.map(\.translation), ["First.", "Second."])
            XCTAssertFalse(pair.state.message.isEmpty)
            pair.close()
            await library.waitForIO()
            XCTAssertTrue(store.list().isEmpty, "Offline drafts and their translations are display-only")
        }
    }

    func testCloseWithQueueCancelsRemainingWorkAndIgnoresLateAnswer() async throws {
        let (pair, speech, _, _) = try await makePair()
        pair.connection(true)
        pair.begin(watch: "zh", phone: "en")
        pair.tapPhone()
        try await waitForMicrophone(pair)
        speech.partial?("A price is 3.50 euros.\nNext sentence.\nUnfinished")
        let stale = try XCTUnwrap(pair.translation)
        XCTAssertEqual(stale.texts, ["A price is 3.50 euros."])
        pair.close()
        pair.begin(watch: "zh", phone: "en")
        pair.translated(stale.id, .success(.init(translations: ["旧译文"], source: "en")))
        XCTAssertNil(pair.translation)
        XCTAssertTrue(pair.state.lines.isEmpty)
    }

    private func makeConversationWithText() async throws -> (PhoneDuo, FakeTurnRecognizer, SessionLibrary, SessionStore) {
        let result = try await makePair()
        let (pair, speech, library, _) = result
        library.saveSessions = false
        pair.connection(.connected)
        pair.begin(watch: "zh", phone: "en")
        pair.tapPhone()
        try await waitForMicrophone(pair)
        pair.tapPhone()
        speech.ended?(.success("First sentence. Second sentence."))
        for text in ["第一句。", "第二句。"] {
            let job = try XCTUnwrap(pair.translation)
            pair.translated(job.id, .success(.init(translations: [text], source: "en")))
        }
        XCTAssertTrue(pair.phoneCanSpeak)
        return result
    }

    func testSuspendKeepsBothPagesAndBlocksRemoteCaptureUntilResume() async throws {
        let (phone, speech, library, store) = try await makeConversationWithText()
        var watch = DuoInbox()
        let prior = phone.outgoing
        XCTAssertTrue(watch.receive(prior))
        phone.suspend()
        XCTAssertTrue(phone.active)
        XCTAssertFalse(phone.phoneCanSpeak)
        XCTAssertEqual(phone.outgoing.stage, .inactive)
        XCTAssertTrue(phone.outgoing.lines.isEmpty)
        XCTAssertTrue(watch.receive(phone.outgoing))
        XCTAssertFalse(watch.online)
        XCTAssertEqual(watch.snapshot?.lines, prior.lines)
        XCTAssertEqual(phone.state.lines, prior.lines)
        XCTAssertFalse(watch.receive(prior))
        phone.receive(.start(UUID()))
        phone.tapPhone()
        XCTAssertNil(phone.state.turnID)
        phone.resume()
        XCTAssertTrue(phone.phoneCanSpeak)
        XCTAssertTrue(watch.receive(phone.outgoing))
        XCTAssertTrue(watch.online)
        XCTAssertEqual(watch.snapshot?.sessionID, prior.sessionID)
        XCTAssertEqual(watch.snapshot?.lines, prior.lines)
        XCTAssertEqual(speech.languages, ["en"])
        phone.close()
        XCTAssertTrue(watch.receive(phone.outgoing))
        XCTAssertEqual(watch.snapshot?.stage, .inactive)
        XCTAssertTrue(watch.snapshot?.lines.isEmpty == true)
        XCTAssertFalse(watch.receive(prior))
        await library.waitForIO()
        XCTAssertTrue(store.list().isEmpty)
    }

    func testPhoneCanFinishOfflineTurnAndResyncWhenWatchReturns() async throws {
        let (phone, speech, _, _) = try await makeConversationWithText()
        var watch = DuoInbox()
        let previous = phone.outgoing
        XCTAssertTrue(watch.receive(previous))
        watch.disconnect()
        phone.connection(.waiting)
        phone.receive(.start(UUID()))
        XCTAssertNil(phone.state.turnID)
        phone.tapPhone()
        try await waitForMicrophone(phone)
        XCTAssertEqual(phone.state.speaker, .phone)
        speech.partial?("One more.")
        let job = try XCTUnwrap(phone.translation)
        phone.translated(job.id, .success(.init(translations: ["再来一句。"], source: "en")))
        phone.tapPhone()
        speech.ended?(.success("One more."))
        XCTAssertEqual(phone.state.stage, .ready)
        XCTAssertFalse(watch.online)
        XCTAssertEqual(watch.snapshot?.lines, previous.lines)

        phone.connection(.connected)
        XCTAssertTrue(watch.receive(phone.outgoing))
        XCTAssertTrue(watch.online)
        XCTAssertEqual(watch.snapshot?.sessionID, previous.sessionID)
        XCTAssertEqual(watch.snapshot?.lines, phone.state.lines)
        XCTAssertEqual(watch.snapshot?.lines.map(\.translation), ["第一句。", "第二句。", "再来一句。"])
    }

    func testWatchDisappearsThenReconnectsOrChangesWithoutLosingPhonePage() async throws {
        let (phone, speech, _, _) = try await makeConversationWithText()
        let original = phone.state
        for status: WatchStatus in [.waiting, .notInstalled] {
            phone.connection(status)
            XCTAssertTrue(phone.active)
            XCTAssertTrue(phone.phoneCanSpeak)
            XCTAssertEqual(phone.state.lines, original.lines)
            phone.connection(.connected)
            XCTAssertTrue(phone.phoneCanSpeak)
            XCTAssertEqual(phone.outgoing.sessionID, original.sessionID)
        }
        phone.connection(.checking)
        phone.connection(.unpaired)
        phone.connection(.connected)
        XCTAssertTrue(phone.reviewing)
        XCTAssertTrue(phone.active)
        XCTAssertEqual(phone.state.lines, original.lines)
        XCTAssertEqual(phone.outgoing.stage, .inactive)
        XCTAssertTrue(phone.outgoing.lines.isEmpty)
        XCTAssertNotEqual(phone.outgoing.sessionID, original.sessionID)
        phone.receive(.start(UUID()))
        phone.tapPhone()
        XCTAssertNil(phone.state.turnID)
        XCTAssertEqual(speech.languages, ["en"])
        phone.close()
        phone.begin(watch: "zh", phone: "en")
        XCTAssertTrue(phone.phoneCanSpeak)
        XCTAssertTrue(phone.outgoing.lines.isEmpty)
        XCTAssertNotEqual(phone.state.sessionID, original.sessionID)
    }

    func testBackgroundWhileSpeakingStopsCaptureAndDoesNotReplayOlderSnapshot() async throws {
        let (phone, speech, _, _) = try await makeConversationWithText()
        let previous = phone.state.lines
        phone.tapPhone()
        try await waitForMicrophone(phone)
        speech.partial?("One more")
        phone.suspend()
        XCTAssertFalse(phone.listening)
        XCTAssertEqual(speech.finishes, 2)
        speech.ended?(.success("One more."))
        let job = try XCTUnwrap(phone.translation)
        phone.translated(job.id, .success(.init(translations: ["再来一句。"], source: "en")))
        XCTAssertTrue(phone.outgoing.lines.isEmpty)
        phone.resume()
        XCTAssertEqual(Array(phone.state.lines.prefix(2)), previous)
        XCTAssertEqual(phone.outgoing.lines.last?.translation, "再来一句。")
        XCTAssertTrue(phone.phoneCanSpeak)
        XCTAssertEqual(speech.languages, ["en", "en"])
    }
}

extension PhoneDuoTests {
    func testSeedUsesSharedEndpointAndReturnsAudioOnlyToListener() async throws {
        let voice = FakeDuoReader(), link = DuoLink()
        let (pair, speech, library, _) = try await makePair(voice: voice, link: link)
        var config = LiveTranslateConfiguration(language: "ja", audioOutput: false, volume: 0.45)
        config.catalog.use(.seedLiveInterpret(endpoint: "wss://seed.invalid/v4/translate",
                                              resourceID: "custom-resource", sourceLanguage: "ja"))
        let service = try DuoService(configuration: config, key: "mock-key", reconnect: false)
        let incoming = FakeLiveSession(), outgoing = FakeLiveSession()
        var sessions = [incoming, outgoing]
        pair.offline = false
        pair.resolveService = { service }
        pair.makeEngine = {
            TranslationEngine(monitorNetwork: false, factory: { profile in
                XCTAssertTrue(profile.isVolcAst)
                return sessions.removeFirst()
            })
        }
        var played: [Data] = []
        pair.playPCM = { data, volume in
            XCTAssertEqual(volume, 0.45)
            played.append(data)
            return true
        }
        pair.readIncoming = true
        pair.connection(true)
        pair.begin(watch: "zh", phone: "en")
        XCTAssertEqual(pair.state.serviceName, LiveServiceProfile.volcAstDisplayName)
        XCTAssertEqual(pair.outgoing.providerAudio, true)
        XCTAssertEqual(sessions.count, 2)
        let id = UUID()
        pair.receive(.start(id))
        XCTAssertEqual(pair.state.stage, .preparing)
        let active = try XCTUnwrap(incoming.config)
        let request = SeedLiveInterpretClient.buildStartSessionRequest(sessionID: "mock", connectionID: "mock",
                                                                      configuration: active)
        XCTAssertEqual(request.request?.mode, "s2s")
        XCTAssertEqual(request.request?.sourceLanguage, "zh")
        XCTAssertEqual(request.request?.targetLanguage, "en")
        XCTAssertEqual(request.requestMeta?.resourceID, "custom-resource")
        XCTAssertEqual(active.endpoint, config.endpoint)
        XCTAssertEqual(active.playbackTiming, config.playbackTiming)
        incoming.onReady?()
        try await waitForMicrophone(pair)
        let input = Data([1, 2, 3, 4]), pcm = Data([11, 22, 33, 44])
        pair.receive(.audio(id, 0, input))
        pair.receive(.audio(id, 0, input))
        XCTAssertEqual(incoming.received, input)
        XCTAssertTrue(speech.languages.isEmpty)
        incoming.text("one", "早", final: false)
        let draft = pair.state.lines.first?.id
        incoming.text("one", "早上好", "Good morning.")
        incoming.onEvent?(.audio(pcm))
        incoming.onEvent?(.replayClip(segmentID: "one", pcm: pcm))
        XCTAssertEqual(pair.state.lines.first?.id, draft)
        XCTAssertEqual(played, [pcm])
        XCTAssertTrue(voice.texts.isEmpty)
        XCTAssertNil(pair.translation)
        pair.readIncoming = false
        incoming.onEvent?(.audio(pcm))
        XCTAssertEqual(played, [pcm])
        pair.receive(.end(id, 1))
        XCTAssertTrue(incoming.finishing)
        XCTAssertEqual(pair.state.stage, .processing)
        incoming.text("two", "你好", "Hello.")
        incoming.onEnd?(nil)
        XCTAssertEqual(pair.state.stage, .ready)
        XCTAssertEqual(pair.state.lines.map(\.translation), ["Good morning.", "Hello."])
        link.updateWatchAudio(true)
        pair.tapPhone()
        let other = try XCTUnwrap(outgoing.config)
        XCTAssertEqual(other.profile.sourceLanguage, "en")
        XCTAssertEqual(other.language, "zh")
        XCTAssertTrue(other.audioOutput)
        XCTAssertEqual(pair.state.audioTurnID, pair.state.turnID)
        XCTAssertNotNil(pair.state.audioTurnID)
        let audioID = pair.state.audioTurnID
        outgoing.onReady?()
        try await waitForMicrophone(pair)
        outgoing.text("one", "Welcome.", "欢迎。")
        outgoing.onEvent?(.audio(pcm))
        pair.tapPhone()
        outgoing.onEnd?(nil)
        XCTAssertEqual(pair.state.audioTurnID, audioID)
        XCTAssertEqual(played, [pcm])
        XCTAssertTrue(voice.texts.isEmpty)
        XCTAssertEqual(pair.state.lines.count, 3)
        XCTAssertEqual(library.selected?.rows.map(\.translation), ["Good morning.", "Hello.", "欢迎。"])
        XCTAssertEqual(library.selected?.rows.map(\.languages.speaker), ["A", "A", "B"])
        XCTAssertEqual(service.configuration.profile.sourceLanguage, "ja")
        XCTAssertEqual(service.configuration.language, "ja")
        XCTAssertFalse(service.configuration.audioOutput)
        let json = String(decoding: try JSONEncoder().encode(pair.outgoing), as: UTF8.self)
        XCTAssertFalse(json.contains("mock-key"))
        XCTAssertFalse(json.contains("seed.invalid"))
        pair.close()
        XCTAssertNil(pair.state.audioTurnID)
    }

    func testNoKeyOrFailedCloudStartDoesNotFallBackToLocalSpeech() async throws {
        let (pair, speech, _, _) = try await makePair()
        var config = LiveTranslateConfiguration()
        config.catalog.use(.seedLiveInterpret())
        pair.offline = false
        pair.connection(true)
        pair.resolveService = { try DuoService(configuration: config, key: "", reconnect: false) }
        pair.begin(watch: "zh", phone: "en")
        XCTAssertFalse(pair.active)
        XCTAssertTrue(pair.startError.contains(config.profile.name))
        pair.resolveService = { try DuoService(configuration: config, key: "mock", reconnect: false) }
        let socket = FakeLiveSession()
        pair.makeEngine = { TranslationEngine(monitorNetwork: false, factory: { _ in socket }) }
        pair.begin(watch: "zh", phone: "en")
        pair.tapPhone()
        XCTAssertEqual(socket.config?.audioOutput, false)
        socket.onEnd?(tr("err_auth"))
        XCTAssertEqual(pair.state.stage, .ready)
        XCTAssertEqual(pair.state.message, tr("err_auth"))
        XCTAssertTrue(speech.languages.isEmpty)
        XCTAssertNil(pair.translation)
        pair.close()
        pair.offline = true
        pair.resolveService = { XCTFail("Offline mode must not access credentials"); throw CancellationError() }
        pair.begin(watch: "zh", phone: "en")
        XCTAssertTrue(pair.outgoing.usesSystemSpeech)
        pair.tapPhone()
        try await waitForMicrophone(pair)
        XCTAssertEqual(speech.languages, ["en"])
    }

    func testSpeakerToggleRespectsReceivingDeviceAndIgnoresOldTurn() async throws {
        let link = DuoLink()
        let (pair, speech, _, _) = try await makePair(link: link)
        var config = LiveTranslateConfiguration(audioOutput: true)
        config.catalog.use(.geminiDefault())
        pair.resolveService = { try DuoService(configuration: config, key: "mock", reconnect: false) }
        let muted = FakeLiveSession(), enabled = FakeLiveSession(), captions = FakeLiveSession()
        var sessions = [muted, enabled, captions]
        pair.makeEngine = { TranslationEngine(monitorNetwork: false, factory: { _ in sessions.removeFirst() }) }
        pair.connection(true)
        pair.offline = false
        pair.readIncoming = true
        pair.begin(watch: "ja", phone: "en")
        pair.tapPhone()
        XCTAssertEqual(muted.config?.audioOutput, false)
        muted.onReady?()
        try await waitForMicrophone(pair)
        link.updateWatchAudio(true)
        XCTAssertEqual(enabled.config?.audioOutput, true)
        XCTAssertEqual(enabled.config?.profile.id, config.profile.id)
        enabled.onReady?()
        enabled.text("1", "Good morning!", "おはようございます。")
        pair.abort()
        XCTAssertTrue(enabled.cancelled)
        let old = pair.state.lines
        XCTAssertEqual(old.count, 1)
        enabled.text("2", "Old text", "古い")
        XCTAssertEqual(pair.state.lines, old)
        pair.close()

        config.catalog.use(.sonioxDefault())
        pair.begin(watch: "ja", phone: "en")
        pair.tapPhone()
        XCTAssertEqual(captions.config?.profile.id, config.profile.id)
        XCTAssertEqual(captions.config?.audioOutput, false)
        XCTAssertTrue(pair.state.captionsOnly)
        XCTAssertNil(pair.state.audioTurnID)
        XCTAssertTrue(speech.languages.isEmpty)
    }
}
