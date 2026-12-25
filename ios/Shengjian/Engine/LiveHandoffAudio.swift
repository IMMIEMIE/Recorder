import Foundation

/// PCM16 mono at 16 kHz. One instance per lane, used on its serialized capture path.
struct LiveHandoffAudio {
    enum Reason { case recovery, languageSwitch }
    let reason: Reason
    private let capacity: Int
    private var bytes = Data()
    var count: Int { bytes.count }
    mutating func restore(_ prefix: Data) { bytes = prefix + bytes }
    private var nextSendMs: Int64 = 0

    init(_ reason: Reason) {
        self.reason = reason
        capacity = (reason == .recovery ? 1_000 : 5_000) * 32
    }

    mutating func append(_ pcm: Data) {
        precondition(pcm.count.isMultiple(of: 2))
        if pcm.count >= capacity {
            bytes = Data(pcm.suffix(capacity))
        } else {
            let excess = bytes.count + pcm.count - capacity
            if excess > 0 { bytes.removeFirst(excess) }
            bytes.append(pcm)
        }
    }

    /// #25 permits the recent second at attach. A planned handoff sends up to 100 ms at a time
    /// at 1.25x; a delayed timer tick never releases a five-second burst.
    mutating func poll(nowMs: Int64) -> Data? {
        guard !bytes.isEmpty, reason == .recovery || nowMs >= nextSendMs else { return nil }
        let count = reason == .recovery ? bytes.count : min(bytes.count, 3_200)
        let audio = Data(bytes.prefix(count))
        bytes.removeFirst(count)
        if reason == .languageSwitch { nextSendMs = nowMs + Int64((count + 39) / 40) }
        return audio
    }
}

/// Translate a cloud timestamp back into the capture timeline. A new span is only needed
/// after a drop or reconnect, so ordinary recording uses constant space.
struct AudioTimeline {
    private var spans: [(offset: Int, capture: Int)] = []
    private(set) var sent = 0

    mutating func record(bytes: Int, at captured: Int) {
        if let last = spans.last, last.capture + sent - last.offset == captured {
            sent += bytes
            return
        }
        spans.append((sent, captured))
        sent += bytes
        if spans.count > 512 { spans.removeFirst() }
    }

    func milliseconds(for sample: Int, fallback: Int) -> Int64 {
        let offset = min(sent / 2, max(0, sample)) * 2
        guard let span = spans.last(where: { $0.offset <= offset }) else { return Int64(fallback / 32) }
        return Int64((span.capture + offset - span.offset) / 32)
    }
}


/// One budget across both dialogue lanes, initial opens, preference changes and retries.
struct ConnectionBudget {
    private var opened: [Int64] = []
    private(set) var limitedUntil: Int64 = 0

    mutating func limit(until time: Int64) { limitedUntil = max(limitedUntil, time) }

    mutating func earliest(now: Int64) -> Int64 {
        opened.removeAll { now - $0 >= 60_000 }
        return max(limitedUntil, opened.count < 8 ? now : opened[0] + 60_000)
    }

    mutating func record(_ now: Int64) { opened.append(now) }
}

/// Apply backpressure by skipping real-time audio, never by growing an unbounded queue.
struct UploadPressure {
    enum Decision: Equatable { case send, skip, stalled, resumed(seconds: Int) }
    private var dropped = 0
    private var lowest = 0
    private var progressAt: Int64 = 0
    var congested: Bool { dropped > 0 }

    mutating func evaluate(queued: Int, count: Int, now: Int64) -> Decision {
        if !congested && queued <= 48_000 { return .send }
        if congested && queued < 9_600 {
            let seconds = max(1, (dropped + 16_000) / 32_000)
            dropped = 0
            return .resumed(seconds: seconds)
        }
        if !congested || queued < lowest {
            lowest = queued
            progressAt = now
        }
        dropped += count
        return now - progressAt >= 8_000 ? .stalled : .skip
    }
}
