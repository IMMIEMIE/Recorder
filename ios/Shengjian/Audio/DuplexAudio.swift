import Foundation

/// Compare short microphone blocks with the audio actually rendered. This supplements system
/// echo cancellation. The 4 kHz, mono reference is only used for matching, never for recording.
/// Keep enough history for the player’s maximum 30 seconds of future audio plus capture latency.
final class DuplexAudio {
    private static let block = 100 // 25 ms at 4 kHz
    private static let blockBytes = block * 4 * 2 // 16 kHz PCM16
    private static let delay = 1_000 // 250 ms for speaker-to-microphone delay
    private var reference = [Float](repeating: 0, count: 31 * 4_000)
    private var written = 0
    private var sum = 0
    private var partial = 0
    private var nearBlocks = 0
    private var hold = 0
    var ducking: Bool { hold > 0 }

    /// Called on the 24 kHz PCM16 path. Packet boundaries need not align to 4 kHz.
    func appendPlayback(_ pcm: Data) {
        pcm.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            for i in 0..<(bytes.count / 2) {
                sum += Int(bytes.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))
                partial += 1
                if partial == 6 {
                    reference[written % reference.count] = Float(sum) / 6
                    written += 1
                    sum = 0
                    partial = 0
                }
            }
        }
    }

    /// Returns the recognition copy. The unmodified capture stays available for local recording.
    func capture(_ pcm: Data, playedFrames: Int, loudspeaker: Bool) -> Data {
        guard loudspeaker, playedFrames > 0 else {
            nearBlocks = 0
            hold = 0
            return pcm
        }
        let blocks = pcm.count / Self.blockBytes
        let end = min(written, playedFrames / 6)
        let start = max(0, written - reference.count, end - blocks * Self.block - Self.delay)
        guard end > start else { return pcm }
        let history = (start..<end).map { reference[$0 % reference.count] }
        var input = [Float](repeating: 0, count: Self.block)
        var output = pcm
        pcm.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            for block in 0..<blocks {
                let offset = block * Self.blockBytes
                var energy: Float = 0
                for i in input.indices {
                    var sum = 0
                    for j in 0..<4 {
                        sum += Int(bytes.loadUnaligned(fromByteOffset: offset + i * 8 + j * 2, as: Int16.self))
                    }
                    input[i] = Float(sum) / 4
                    energy += input[i] * input[i]
                }
                let limit = history.count - (blocks - block - 1) * Self.block
                let match = Self.matchSquared(history, end: limit, input: input, energy: energy)
                // The unexplained energy in the least-squares fit protects even a quieter
                // simultaneous talker. Leave ambiguous blocks and short flush tails intact.
                let residual = energy * (1 - match)
                if match >= 0.86 * 0.86 && residual < Float(Self.block) * 160 * 160 {
                    let first = output.startIndex + offset
                    output.resetBytes(in: first..<(first + Self.blockBytes))
                }
                // 50 ms of independent speech above roughly -38 dBFS, then a 300 ms release.
                nearBlocks = energy >= Float(Self.block) * 410 * 410 && match < 0.45 * 0.45 ? nearBlocks + 1 : 0
                hold = nearBlocks >= 2 ? 12 : max(0, hold - 1)
            }
        }
        return output
    }

    private static func matchSquared(_ history: [Float], end: Int, input: [Float], energy: Float) -> Float {
        guard energy > 0, end >= block else { return 0 }
        var peak: Float = 0
        for start in max(0, end - block - delay)...(end - block) {
            var cross: Float = 0
            var power: Float = 0
            for i in input.indices {
                let y = history[start + i]
                power += y * y
                cross += input[i] * y
            }
            guard power > 0 else { continue }
            let score = cross * cross / (energy * power)
            peak = max(peak, score)
            // Refine plausible alignments to 1/16 ms. Otherwise a fractional acoustic delay
            // can look like a quieter second source.
            guard score >= 0.5, start + block < end else { continue }
            for phase in 1...3 {
                let fraction = Float(phase) * 0.25
                cross = 0
                power = 0
                for i in input.indices {
                    let y = history[start + i] * (1 - fraction) + history[start + i + 1] * fraction
                    power += y * y
                    cross += input[i] * y
                }
                if power > 0 { peak = max(peak, cross * cross / (energy * power)) }
            }
        }
        return peak
    }
}
