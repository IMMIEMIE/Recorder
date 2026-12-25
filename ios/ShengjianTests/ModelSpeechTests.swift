import CoreMedia
import XCTest
@testable import Shengjian

final class ModelSpeechTests: XCTestCase {
    private func span(_ start: Int64, _ end: Int64) -> CMTimeRange {
        CMTimeRange(start: CMTime(value: start, timescale: 1000),
                    end: CMTime(value: end, timescale: 1000))
    }

    func testDraftPunctuationAndSingleWordsDoNotCreateFinalResults() {
        var cursor = ModelSpeech.Cursor()
        XCTAssertEqual(cursor.receive(" Go.", range: span(0, 400), final: false), .draft("Go."))
        XCTAssertEqual(cursor.receive("Go to", range: span(0, 700), final: false), .draft("Go to"))
        XCTAssertEqual(cursor.receive("Go to the station", range: span(0, 1400), final: true),
                       .committed("Go to the station", 1400))
    }

    func testRepeatedAudioIsIgnoredButIdenticalSpeechAtAnotherTimeIsKept() {
        var cursor = ModelSpeech.Cursor()
        XCTAssertEqual(cursor.receive("好。", range: span(200, 900), final: true), .committed("好。", 900))
        XCTAssertNil(cursor.receive("好。", range: span(200, 900), final: true))
        XCTAssertNil(cursor.receive("好", range: span(200, 800), final: false))
        XCTAssertEqual(cursor.receive("好。", range: span(1250, 1900), final: true), .committed("好。", 1000))
        XCTAssertEqual(cursor.receive("走吧。", range: span(1900, 2150), final: true), .committed("走吧。", 250))
    }

    func testEmptyOrInvalidRangesCannotAdvanceTheTranscript() {
        var cursor = ModelSpeech.Cursor()
        XCTAssertNil(cursor.receive("  ", range: span(0, 200), final: true))
        XCTAssertNil(cursor.receive("无效", range: .invalid, final: true))
        XCTAssertNil(cursor.receive("无效", range: span(100, 100), final: true))
        XCTAssertEqual(cursor.receive("完成", range: span(0, 500), final: true), .committed("完成", 500))
    }
}
