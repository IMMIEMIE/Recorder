import Foundation
import os

enum AudioSource: String, CaseIterable, Codable {
    case microphone, system
    case mixed = "system_and_mic"

    var usesMicrophone: Bool { self != .system }
    var usesSystemAudio: Bool { self != .microphone }
}

/// Bounded 100 ms chunks. Mixed capture has two independent clocks, so each tick
/// pads the shorter lane and drains both without waiting for protected/silent media.
struct AudioMixer {
    static let chunkBytes = 3_200
    private static let capacity = chunkBytes * 5

    private var mic = Data()
    private var system = Data()
    private var silenceTicks = 0
    private(set) var reportedSilence = false
    var available: Int { max(mic.count, system.count) }

    mutating func push(_ pcm: Data, fromSystem: Bool) {
        if fromSystem { Self.append(pcm, to: &system) }
        else { Self.append(pcm, to: &mic) }
    }

    fileprivate static func append(_ pcm: Data, to buffer: inout Data) {
        buffer.append(pcm)
        if buffer.count > capacity {
            // Drop whole samples only, preserving alignment on split packets.
            buffer.removeFirst((buffer.count - capacity + 1) & ~1)
        }
    }

    mutating func take(flushing: Bool = false) -> Data {
        let count = flushing ? min(Self.chunkBytes, available & ~1) : Self.chunkBytes
        let a = Self.consume(&mic, count)
        let b = Self.consume(&system, count)
        if !reportedSilence {
            silenceTicks = b.contains(where: { $0 != 0 }) ? 0 : silenceTicks + 1
            reportedSilence = silenceTicks >= 70
        }
        if a.count == count && b.isEmpty { return a }
        if b.count == count && a.isEmpty { return b }
        var result = Data(count: count)
        result.withUnsafeMutableBytes { (out: UnsafeMutableRawBufferPointer) in
            a.withUnsafeBytes { (left: UnsafeRawBufferPointer) in
                b.withUnsafeBytes { (right: UnsafeRawBufferPointer) in
                    for offset in stride(from: 0, to: count, by: 2) {
                        let x = offset < left.count ? left.loadUnaligned(fromByteOffset: offset, as: Int16.self) : 0
                        let y = offset < right.count ? right.loadUnaligned(fromByteOffset: offset, as: Int16.self) : 0
                        let sum = Int16(clamping: Int(x) + Int(y))
                        out.storeBytes(of: sum, toByteOffset: offset, as: Int16.self)
                    }
                }
            }
        }
        return result
    }

    private static func consume(_ buffer: inout Data, _ count: Int) -> Data {
        let bytes = min(count, buffer.count & ~1)
        let slice = buffer.prefix(bytes)
        buffer.removeFirst(bytes)
        return slice
    }

    /// Compress the useful speech range into 0...1 for a level meter.
    static func level(_ data: Data) -> Float {
        let samples = data.count / 2
        guard samples > 0 else { return 0 }
        var energy: Float = 0
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            for i in 0..<samples {
                let value = Float(raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self)) / 32_768
                energy += value * value
            }
        }
        guard energy > 0 else { return 0 }
        let dB = 10 * log10f(energy / Float(samples))
        return max(0, min(1, (dB + 55) / 50))
    }
}

/// Bound audio *before* a busy main queue as well as in the mixer. At most
/// one pending main-queue block per hardware source, retaining the latest
/// 500 ms. A failed conversion must be delivered even if more data arrives.
final class PCMRelay: Sendable {
    private struct Pending: Sendable {
        var bytes = Data()
        var failed = false
        var scheduled = false
    }

    private let pending = OSAllocatedUnfairLock(initialState: Pending())

    func offer(_ pcm: Data?, to receive: @escaping @MainActor (Data?) -> Void) {
        let schedule = pending.withLock { state in
            if let pcm { AudioMixer.append(pcm, to: &state.bytes) }
            else { state.failed = true }
            if state.scheduled { return false }
            state.scheduled = true
            return true
        }
        if schedule {
            DispatchQueue.main.async {
                let data = self.pending.withLock { state -> Data? in
                    defer { state = Pending() }
                    return state.failed ? nil : state.bytes
                }
                receive(data)
            }
        }
    }
}
