import XCTest
@testable import Shengjian

final class DuoAudioCursorTests: XCTestCase {
    private var cursor = DuoAudioCursor()
    private let turn = UUID()

    private func livePage() -> DuoSnapshot {
        var page = DuoSnapshot(stage: .listening, speaker: .phone, turnID: turn)
        page.serviceName = "Seed"
        page.providerAudio = true
        page.audioTurnID = turn
        return page
    }

    private func claim(_ sequence: Int, _ page: DuoSnapshot,
                       sessionID: UUID? = nil, turnID: UUID? = nil, enabled: Bool = true) -> Bool {
        cursor.accept(sessionID: sessionID ?? page.sessionID, turnID: turnID ?? turn, sequence: sequence,
                      page: page, enabled: enabled)
    }

    func testMutedPacketsAndLostAcknowledgementsNeverReplay() {
        var page = livePage()
        XCTAssertFalse(claim(-1, page))
        XCTAssertTrue(claim(0, page))
        page.revision += 1
        XCTAssertFalse(claim(0, page))
        XCTAssertFalse(claim(1, page, enabled: false))
        XCTAssertFalse(claim(1, page))
        XCTAssertTrue(claim(4, page))
        XCTAssertFalse(claim(3, page))
    }

    func testFinalAudioCanOutliveCaptionsButCannotCrossTurnsOrSessions() {
        var page = livePage()
        XCTAssertFalse(claim(0, page, sessionID: UUID()))
        XCTAssertFalse(claim(0, page, turnID: UUID()))
        XCTAssertTrue(claim(0, page))
        page.turnID = nil
        page.speaker = nil
        page.stage = .ready
        XCTAssertTrue(claim(1, page))
        page.stage = .preparing
        page.speaker = .watch
        page.turnID = UUID()
        XCTAssertFalse(claim(2, page))
        page.speaker = .phone
        XCTAssertFalse(claim(2, page))
        page.audioTurnID = page.turnID
        XCTAssertTrue(claim(0, page, turnID: page.turnID))
        XCTAssertFalse(claim(2, page))
        page.stage = .inactive
        XCTAssertFalse(claim(1, page, turnID: page.turnID))
    }

    func testOnlyLocalModeUsesSystemSpeech() {
        var page = livePage()
        XCTAssertFalse(page.usesSystemSpeech)
        XCTAssertFalse(page.captionsOnly)
        page.serviceName = "Soniox"
        page.providerAudio = false
        XCTAssertFalse(page.usesSystemSpeech)
        XCTAssertTrue(page.captionsOnly)
        XCTAssertFalse(claim(0, page))
        page.serviceName = nil
        page.providerAudio = nil
        XCTAssertTrue(page.usesSystemSpeech)
        XCTAssertFalse(page.captionsOnly)
        XCTAssertFalse(claim(0, page))
    }
}
