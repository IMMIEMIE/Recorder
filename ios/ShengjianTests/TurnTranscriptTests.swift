import XCTest
@testable import Shengjian

final class TurnTranscriptTests: XCTestCase {
    func testEmptyFinalNeverCommitsTheLastPreview() {
        var transcript = TurnSpeech.Transcript()
        XCTAssertTrue(transcript.update("preview"))
        XCTAssertEqual(transcript.confirmedText(for: ""), "")
        XCTAssertEqual(transcript.confirmedText(for: "…"), "")
        XCTAssertTrue(transcript.update("confirmed"))
        XCTAssertEqual(transcript.confirmedText(for: "confirmed"), "confirmed")
    }

    func testSeparateWordTimeRangesAreOneQuestion() {
        var transcript = TurnSpeech.Transcript()
        XCTAssertTrue(transcript.update("where", span: 0..<0.4))
        XCTAssertTrue(transcript.update("is", span: 0.4..<0.6))
        XCTAssertTrue(transcript.update("the nearest station?", span: 0.8..<1.6))
        XCTAssertEqual(transcript.text, "where is the nearest station?")
        XCTAssertEqual(DuoSentences.segment(transcript.text, finished: true).lines, [transcript.text])
    }

    func testRepeatedCumulativeTextWithShiftedTimeDoesNotDuplicateTheFirstWord() {
        var transcript = TurnSpeech.Transcript()
        XCTAssertTrue(transcript.update("Go.", span: 0..<0.4))
        XCTAssertTrue(transcript.update("Go to the station.", span: 0.4..<2))
        XCTAssertEqual(transcript.text, "Go to the station.")
    }

    func testMatchingInitialInARevisedHypothesisDoesNotRestoreOldWords() {
        var transcript = TurnSpeech.Transcript()
        XCTAssertTrue(transcript.update("I left. I", span: 0.1..<1))
        XCTAssertTrue(transcript.update("I stayed. I waited.", span: 0.1..<2))
        XCTAssertEqual(transcript.text, "I stayed. I waited.")
    }

    func testNonoverlappingAudioKeepsRepeatedWordsAndEmptyFinal() throws {
        var transcript = TurnSpeech.Transcript()
        XCTAssertTrue(transcript.update("Sure", span: 0.1..<0.7))
        XCTAssertTrue(transcript.update("Sure.", span: 0.1..<0.8))
        XCTAssertTrue(transcript.update("Sure.", span: 1.3..<1.9))
        XCTAssertFalse(transcript.update("Sure.", span: 1.3..<1.9))
        XCTAssertFalse(transcript.update("…"))
        XCTAssertEqual(try transcript.result.get(), "Sure.\nSure.")
    }

    func testOverlappingAudioCanCorrectTheWholeDraft() {
        var transcript = TurnSpeech.Transcript()
        XCTAssertTrue(transcript.update("I'll go to Paris.", span: 0.2..<1.7))
        XCTAssertTrue(transcript.update("I'll go to Berlin.", span: 0.2..<1.9))
        XCTAssertEqual(transcript.text, "I'll go to Berlin.")
    }

    func testTimestampResetAndSharedBeginningDoNotEraseEarlierSentence() throws {
        var transcript = TurnSpeech.Transcript()
        XCTAssertTrue(transcript.update("我要去北京。", span: 0.3..<1.7))
        XCTAssertTrue(transcript.update("我要", span: 0..<0.4))
        XCTAssertTrue(transcript.update("我要去上海。", span: 0..<1.8))
        XCTAssertEqual(try transcript.result.get(), "我要去北京。\n我要去上海。")
    }

    func testUntimedRolloverAndCumulativeFinalKeepEachUtteranceOnce() throws {
        var transcript = TurnSpeech.Transcript()
        XCTAssertTrue(transcript.update("第一句。"))
        XCTAssertTrue(transcript.update("第二句。"))
        XCTAssertEqual(transcript.text, "第一句。\n第二句。")
        XCTAssertTrue(transcript.update("第三"))
        XCTAssertTrue(transcript.update("第一句！第二句。 第三句。"))
        XCTAssertEqual(try transcript.result.get(), "第一句！第二句。 第三句。")
    }

    func testEqualRangesAreRevisionsEvenWithNoPunctuation() {
        var transcript = TurnSpeech.Transcript()
        XCTAssertTrue(transcript.update("第一句", span: 0..<1))
        XCTAssertTrue(transcript.update("第二句", span: 0..<1))
        XCTAssertEqual(transcript.text, "第二句")
    }

    func testChangingUnconfirmedWordsDoesNotFreezeTheTail() {
        var transcript = TurnSpeech.Transcript()
        XCTAssertTrue(transcript.update("Go"))
        XCTAssertTrue(transcript.update("Go left"))
        XCTAssertTrue(transcript.update("Go right"))
        XCTAssertEqual(transcript.text, "Go right")
    }

    func testContinuousDictationAndRollingTail() throws {
        var transcript = TurnSpeech.Transcript()
        XCTAssertTrue(transcript.update("第一句。"))
        XCTAssertTrue(transcript.update("第一句！第二句。第"))
        XCTAssertEqual(transcript.text, "第一句！第二句。第")
        XCTAssertTrue(transcript.update("第三句"))
        XCTAssertTrue(transcript.update("第三句？"))
        XCTAssertEqual(try transcript.result.get(), "第一句！第二句。\n第三句？")
    }
}
