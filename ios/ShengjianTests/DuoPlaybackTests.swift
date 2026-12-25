import XCTest
@testable import Shengjian

final class DuoPlaybackTests: XCTestCase {
    private func line(_ translation: String = "你好。", turn: UUID? = nil) -> DuoLine {
        DuoLine(id: UUID(), speaker: .phone, original: "Hello.", translation: translation,
                final: !translation.isEmpty, turnID: turn)
    }

    func testRevisedOrWithdrawnTranslationIsOnlyDeliveredOnce() {
        var history = DuoPlaybackHistory()
        let start = DuoSnapshot(stage: .listening, speaker: .phone)
        var page = start
        page.lines = [line()]
        XCTAssertEqual(history.incoming(page, after: start), ["你好。"])
        var draft = page
        draft.lines[0].final = false
        draft.lines[0].translation = ""
        XCTAssertEqual(history.incoming(draft, after: page), [])
        page.lines[0].translation = "您好！"
        XCTAssertEqual(history.incoming(page, after: draft), [])
        XCTAssertEqual(history.incoming(start, after: page), [])
        XCTAssertEqual(history.incoming(page, after: start), [])
    }

    func testCoalescedRepeatedWordsAreSpokenOncePerDistinctRowAndTurn() {
        var history = DuoPlaybackHistory()
        let turn = UUID()
        let start = DuoSnapshot(stage: .listening, speaker: .phone, turnID: turn)
        var page = start
        page.lines = [line(turn: turn), line(turn: turn)]
        XCTAssertEqual(history.incoming(page, after: start), ["你好。", "你好。"])
        XCTAssertEqual(history.incoming(page, after: start), [])
        var next = page
        next.turnID = UUID()
        next.lines.append(line(turn: next.turnID))
        XCTAssertEqual(history.incoming(next, after: page), ["你好。"])
        var ready = next
        ready.turnID = nil
        ready.speaker = nil
        ready.stage = .ready
        XCTAssertEqual(history.incoming(ready, after: next), [])
    }

    func testReconnectAndMutedPagesAreBaselinesEvenAfterDraftCorrections() {
        var history = DuoPlaybackHistory()
        var page = DuoSnapshot(stage: .listening, speaker: .phone, lines: [line()])
        XCTAssertEqual(history.incoming(page, after: nil), [])
        let baseline = page
        page.lines.append(line("第二句。"))
        // Muted: delivery is still consumed, but the caller does not play it.
        _ = history.incoming(page, after: baseline)
        var wake = page
        wake.lines.append(line("第三句。"))
        XCTAssertEqual(history.incoming(wake, after: nil), [])
        var drafts = wake
        for i in drafts.lines.indices { drafts.lines[i].final = false }
        XCTAssertEqual(history.incoming(drafts, after: wake), [])
        wake.lines.append(line("第四句。"))
        XCTAssertEqual(history.incoming(wake, after: drafts), ["第四句。"])
    }

    func testFailedLineCanSucceedOnceWithoutReplayingExpandedHistory() {
        var history = DuoPlaybackHistory()
        var failed = line("")
        failed.failed = true
        let previous = DuoSnapshot(stage: .ready, lines: [failed])
        XCTAssertEqual(history.incoming(previous, after: nil), [])
        var retry = previous
        retry.lines[0].failed = nil
        retry.lines[0].translation = "重试成功。"
        retry.lines[0].final = true
        retry.lines.insert(line("更早的历史。"), at: 0)
        XCTAssertEqual(history.incoming(retry, after: previous), ["重试成功。"])
        XCTAssertEqual(history.incoming(retry, after: previous), [])
    }

    func testNewSessionAndPhoneReceiverClaimsStayIndependent() {
        var history = DuoPlaybackHistory()
        let incoming = DuoLine(id: UUID(), speaker: .watch, original: "你好。", translation: "Hello.", final: true)
        let session = UUID()
        XCTAssertTrue(history.claim(incoming, sessionID: session))
        XCTAssertFalse(history.claim(incoming, sessionID: session))
        XCTAssertTrue(history.claim(incoming, sessionID: UUID()))
        let watchPage = DuoSnapshot(stage: .listening, speaker: .watch)
        var watchSpeech = watchPage
        watchSpeech.lines = [incoming]
        XCTAssertEqual(history.incoming(watchSpeech, after: watchPage), [])
    }
}
