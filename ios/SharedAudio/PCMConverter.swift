import AVFoundation

/// One converter per source, confined to its serial capture callback. The cloud
/// protocols use 16 kHz mono signed little-endian PCM, irrespective of the route.
final class PCMConverter {
    private let output = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000,
                                       channels: 1, interleaved: true)!
    private var converter: AVAudioConverter?

    func convert(_ sample: CMSampleBuffer) throws -> Data {
        guard sample.numSamples > 0 else { return Data() }
        guard var description = sample.formatDescription?.audioStreamBasicDescription,
              description.mFormatID == kAudioFormatLinearPCM,
              let format = AVAudioFormat(streamDescription: &description)
        else { throw ConversionError.invalidFormat }
        return try sample.withAudioBufferList { buffers, _ in
            guard let pcm = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: buffers.unsafePointer,
                                             deallocator: nil) else { throw ConversionError.invalidFormat }
            return try convert(pcm)
        }
    }

    func convert(_ pcm: AVAudioPCMBuffer) throws -> Data {
        let input = pcm.format
        guard input.sampleRate > 0, input.channelCount > 0 else { throw ConversionError.invalidFormat }
        if converter?.inputFormat != input {
            converter = AVAudioConverter(from: input, to: output)
            converter?.downmix = true
            converter?.dither = false // digital silence stays detectable
        }
        let capacity = ceil(Double(pcm.frameLength) * output.sampleRate / input.sampleRate) + 64
        guard let converter, capacity <= Double(UInt32.max),
              let buffer = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: UInt32(capacity))
        else { throw ConversionError.invalidFormat }

        var provided = false
        var error: NSError?
        let status = converter.convert(to: buffer, error: &error) { _, result in
            if provided {
                result.pointee = .noDataNow
                return nil
            }
            provided = true
            result.pointee = .haveData
            return pcm
        }
        if let error { throw error }
        guard status != .error, let samples = buffer.int16ChannelData else { throw ConversionError.invalidFormat }
        return Data(bytes: samples[0], count: Int(buffer.frameLength) * 2)
    }

    private enum ConversionError: Error { case invalidFormat }
}
