import XCTest
@testable import Shengjian

final class DuoInboxTests: XCTestCase {
    private func page() -> DuoSnapshot {
        let line = DuoLine(id: UUID(), speaker: .phone, original: "Hello", translation: "你好", final: true)
        return DuoSnapshot(revision: 10, stage: .ready, lines: [line])
    }

    func testOfflineTranscriptSurvivesRepeatedDropsAndUnchangedReconnect() {
        var inbox = DuoInbox()
        let original = page()
        XCTAssertTrue(inbox.receive(original))
        for _ in 0..<100 { inbox.disconnect() }
        XCTAssertFalse(inbox.online)
        XCTAssertEqual(inbox.snapshot, original)
        XCTAssertTrue(inbox.receive(original))
        XCTAssertTrue(inbox.online)
        XCTAssertFalse(inbox.receive(original))
        var newer = original
        newer.revision += 1
        newer.lines[0].translation = "您好"
        XCTAssertTrue(inbox.receive(newer))
        XCTAssertEqual(inbox.snapshot, newer)
    }

    func testIdleRelaunchAndUnrelatedClosureCannotEraseCachedPage() {
        var inbox = DuoInbox()
        let old = page()
        XCTAssertTrue(inbox.receive(old))
        inbox.disconnect()
        XCTAssertTrue(inbox.receive(DuoSnapshot()))
        XCTAssertTrue(inbox.receive(DuoSnapshot(endedSessionID: UUID())))
        XCTAssertFalse(inbox.online)
        XCTAssertEqual(inbox.snapshot, old)
        let fresh = DuoSnapshot(stage: .ready)
        XCTAssertTrue(inbox.receive(fresh))
        XCTAssertTrue(inbox.online)
        XCTAssertEqual(inbox.snapshot, fresh)
        XCTAssertFalse(inbox.receive(old))
    }

    func testDismissOnlyHidesLocalOfflinePage() {
        var inbox = DuoInbox()
        let old = page()
        XCTAssertTrue(inbox.receive(old))
        inbox.dismiss()
        XCTAssertEqual(inbox.snapshot, old)
        inbox.disconnect()
        inbox.dismiss()
        XCTAssertNil(inbox.snapshot)
        XCTAssertFalse(inbox.online)
        XCTAssertTrue(inbox.receive(old))
        XCTAssertEqual(inbox.snapshot, old)
    }
}
