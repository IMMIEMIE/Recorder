import Foundation
import XCTest
@testable import Shengjian

final class DuplexAudioTests: XCTestCase {
    private func pcm(_ rate: Int, _ samples: Int, _ signal: (Double) -> Double) -> Data {
        var values = [Int16]()
        for i in 0..<samples {
            values.append(Int16(signal((Double(i) + 0.5) / Double(rate))))
        }
        return values.withUnsafeBytes { Data($0) }
    }

    // Deliberately non-periodic so the delay search must use rendered, not queued, audio.
    private func far(_ t: Double) -> Double { 8_000 * sin(2 * .pi * (240 * t + 360 * t * t)) }
    private func near(_ t: Double) -> Double { 5_000 * sin(2 * .pi * (750 * t + 40 * t * t)) }
    private var reference: Data { pcm(24_000, 24_000, far) }
    private var microphone: Data { pcm(16_000, 1_600, near) }
    private var echo: Data { pcm(16_000, 1_600) { far($0) * 0.3 } }

    func testPreservesNearSpeechAndDucksPlayback() {
        let filter = DuplexAudio()
        filter.appendPlayback(reference)
        let mixed = pcm(16_000, 1_600) { near($0) + far($0) * 0.1 }
        XCTAssertEqual(filter.capture(mixed, playedFrames: 2_400, loudspeaker: true), mixed)
        XCTAssertTrue(filter.ducking)
        for i in 0..<3 {
            _ = filter.capture(Data(count: 3_200), playedFrames: 4_800 + 2_400 * i, loudspeaker: true)
        }
        XCTAssertFalse(filter.ducking)
    }

    func testFiltersEchoOnlyForRecognition() {
        let filter = DuplexAudio()
        let audio = reference
        filter.appendPlayback(audio.prefix(14))
        filter.appendPlayback(audio.dropFirst(14))
        let raw = echo
        // 75 ms acoustic delay, with plenty of unplayed audio already queued.
        XCTAssertEqual(filter.capture(raw, playedFrames: 4_200, loudspeaker: true), Data(count: raw.count))
        XCTAssertEqual(raw, echo)
        XCTAssertFalse(filter.ducking)
        XCTAssertEqual(filter.capture(microphone, playedFrames: 6_600, loudspeaker: true), microphone)
        XCTAssertTrue(filter.ducking)
    }

    func testEchoCanFallBetweenTwoReferenceSamples() {
        let filter = DuplexAudio()
        filter.appendPlayback(reference)
        let echo = pcm(16_000, 1_600) { far($0 + 0.000125) * 0.3 }
        XCTAssertEqual(filter.capture(echo, playedFrames: 4_200, loudspeaker: true), Data(count: echo.count))
        XCTAssertFalse(filter.ducking)
    }

    func testHeadphonesBypassAndRestoreVolume() {
        let filter = DuplexAudio()
        filter.appendPlayback(reference)
        _ = filter.capture(microphone, playedFrames: 2_400, loudspeaker: true)
        XCTAssertTrue(filter.ducking)
        XCTAssertEqual(filter.capture(echo, playedFrames: 2_400, loudspeaker: false), echo)
        XCTAssertFalse(filter.ducking)
        XCTAssertEqual(filter.capture(microphone, playedFrames: 0, loudspeaker: true), microphone)
        XCTAssertFalse(filter.ducking)
    }

    func testQuieterOverlappingVoiceSurvivesEvenWhenCorrelationIsHigh() {
        let filter = DuplexAudio()
        filter.appendPlayback(reference)
        let mixed = pcm(16_000, 1_600) { far($0) * 0.6 + near($0) * 0.10 }
        XCTAssertEqual(filter.capture(mixed, playedFrames: 2_400, loudspeaker: true), mixed)
        let tail = mixed.prefix(320)
        XCTAssertEqual(filter.capture(tail, playedFrames: 2_640, loudspeaker: true), tail)
    }

    func testNoSuppressionOfFutureAudioOrUnrelatedShortSound() {
        let filter = DuplexAudio()
        filter.appendPlayback(reference)
        let future = pcm(16_000, 1_600) { far($0 + 0.6) * 0.3 }
        XCTAssertEqual(filter.capture(future, playedFrames: 2_400, loudspeaker: true), future)
        _ = filter.capture(microphone, playedFrames: 0, loudspeaker: false)
        _ = filter.capture(microphone.prefix(800), playedFrames: 3_000, loudspeaker: true)
        XCTAssertFalse(filter.ducking)
    }
}
