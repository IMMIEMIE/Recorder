import AVFoundation
import XCTest
@testable import Shengjian

@MainActor
final class TurnSpeechTests: XCTestCase {
    func testTurnPCMFormatAndSampleBoundaries() throws {
        XCTAssertNil(TurnSpeech.audioBuffer(Data()))
        XCTAssertNil(TurnSpeech.audioBuffer(Data([3])))
        let bytes = Data([0, 128, 255, 255, 0, 0, 1, 0, 255, 127])
        let input = try XCTUnwrap(TurnSpeech.audioBuffer(bytes))
        XCTAssertEqual(input.format.commonFormat, .pcmFormatInt16)
        XCTAssertEqual(input.format.channelCount, 1)
        XCTAssertEqual(input.format.sampleRate, 16_000)
        XCTAssertEqual(input.frameLength, 5)
        let samples = try XCTUnwrap(input.int16ChannelData?[0])
        XCTAssertEqual(Array(UnsafeBufferPointer(start: samples, count: 5)), [.min, -1, 0, 1, .max])
    }

    func testLastMeaningfulPartialSurvivesEmptyFinal() throws {
        var draft = TurnSpeech.Transcript()
        XCTAssertFalse(draft.update("  …  "))
        XCTAssertThrowsError(try draft.result.get())
        XCTAssertTrue(draft.update("在哪"))
        XCTAssertTrue(draft.update("  在哪里？ \n"))
        XCTAssertFalse(draft.update("在哪里？"))
        XCTAssertFalse(draft.update(""))
        XCTAssertEqual(try draft.result.get(), "在哪里？")
        XCTAssertTrue(draft.update("42"))
        XCTAssertEqual(try draft.result.get(), "42")
    }

    func testUnknownLanguageRejectedBeforePermissionsOrAudio() async {
        let speech = TurnSpeech()
        do {
            try await speech.start(language: "invalid", partial: { _ in XCTFail("Unexpected partial") },
                                   ended: { _ in XCTFail("Unexpected completion") })
            XCTFail("An unsupported language must not silently use the keyboard language.")
        } catch {
            XCTAssertEqual(error.localizedDescription, tr("turn_speech_unavailable"))
        }
        speech.append(Data([0, 0]))
        speech.finish()
        speech.cancel()
    }
}
