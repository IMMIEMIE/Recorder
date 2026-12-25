import AVFoundation
import XCTest
@testable import Shengjian

final class AudioTests: XCTestCase {
    private func pcm(_ values: [Int16]) -> Data { values.withUnsafeBytes { Data($0) } }

    func testSaturationMissingChannelAndPartialSample() {
        var mixer = AudioMixer()
        let input = pcm([32_000, -31_000, -100, 200])
        mixer.push(input.prefix(3), fromSystem: false)
        mixer.push(input.dropFirst(3), fromSystem: false)
        mixer.push(pcm([1_000, -2_000, 300]), fromSystem: true)
        XCTAssertEqual(mixer.take(flushing: true), pcm([.max, .min, 200, 200]))
        XCTAssertEqual(mixer.available, 0)
        mixer.push(pcm([7]), fromSystem: true)
        XCTAssertEqual(mixer.take(), pcm([7]) + Data(count: 3198))
    }

    func testBoundedDelayAndSilenceDetection() {
        var mixer = AudioMixer()
        mixer.push(pcm([789]) + Data(count: AudioMixer.chunkBytes * 5), fromSystem: false)
        XCTAssertEqual(mixer.available, 16_000)
        XCTAssertEqual(mixer.take(), Data(count: AudioMixer.chunkBytes))
        mixer.push(pcm([10]), fromSystem: true)
        _ = mixer.take()
        for _ in 0..<69 {
            mixer.push(pcm([99]), fromSystem: false)
            _ = mixer.take()
        }
        XCTAssertFalse(mixer.reportedSilence)
        _ = mixer.take()
        XCTAssertTrue(mixer.reportedSilence)
        XCTAssertEqual(AudioMixer.level(Data(count: 3_200)), 0)
        XCTAssertEqual(AudioMixer.level(pcm([.min, .max])), 1)
    }

    func testPCMConversionAcrossRouteChanges() throws {
        let converter = PCMConverter()
        for rate in [48_000, 44_100, 16_000] {
            let count = AVAudioFrameCount(rate / 10)
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 2))
            let input = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count))
            input.frameLength = count
            for channel in 0..<2 {
                for frame in 0..<Int(count) { input.floatChannelData?[channel][frame] = 0.5 }
            }
            // The resampler emits uneven blocks and retains a partial filter
            // window. The mixer, not the converter, sets the packet size.
            var audio = Data()
            for _ in 0..<10 { audio.append(try converter.convert(input)) }
            XCTAssertEqual(Double(audio.count), 32_000, accuracy: 1_024)
            XCTAssertTrue(audio.count.isMultiple(of: 2))
            XCTAssertGreaterThan(AudioMixer.level(audio), 0.75)
        }
    }

    @MainActor
    func testPlaybackRejectsMalformedOrOversizeBuffersWithoutStartingHardware() async {
        let speaker = SpeechOutputPlayer()
        XCTAssertThrowsError(try speaker.append(Data([123]), sampleRate: 24_000, volume: 1) {})
        XCTAssertThrowsError(try speaker.append(Data(count: 1_440_002), sampleRate: 24_000, volume: 1) {})
        XCTAssertNil(speaker.engine)
        XCTAssertFalse(speaker.playing)
    }
}
