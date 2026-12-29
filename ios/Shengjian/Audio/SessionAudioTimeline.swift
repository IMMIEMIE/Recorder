import Foundation

/// Virtual continuous timeline stitched across all recorded audio segments of a session.
struct SessionAudioTimeline: Equatable, Sendable {
    struct Entry: Equatable, Sendable {
        let segmentIndex: Int
        let url: URL
        let startMs: Int64
        let durationMs: Int64

        var endMs: Int64 { startMs + durationMs }
    }

    let entries: [Entry]
    let totalDurationMs: Int64

    var isEmpty: Bool { entries.isEmpty || totalDurationMs <= 0 }

    init(entries: [Entry]) {
        self.entries = entries
        self.totalDurationMs = entries.last?.endMs ?? 0
    }

    init(session: SessionRecord, store: SessionStore, checkFileExists: Bool = true) {
        var built: [Entry] = []
        var cursor: Int64 = 0
        let fm = FileManager.default
        for (index, segment) in session.segments.enumerated() {
            guard segment.hasValidAudio,
                  let relativePath = segment.audioFile,
                  relativePath == SessionRecord.relativeAudioPath(sessionID: session.id, segmentIndex: index),
                  let durationMs = segment.audioDurationMs, durationMs <= Int64.max - cursor,
                  let url = store.resolveAudioURL(for: session.id, relativePath: relativePath) else { continue }
            if checkFileExists && !fm.fileExists(atPath: url.path) { continue }
            built.append(Entry(segmentIndex: index, url: url, startMs: cursor, durationMs: durationMs))
            cursor += durationMs
        }
        self.entries = built
        self.totalDurationMs = cursor
    }

    func hasAudio(forSegment segmentIndex: Int) -> Bool {
        entries.contains { $0.segmentIndex == segmentIndex }
    }

    /// Maps a global virtual timeline position (ms) to `(entryIndex, localOffsetMs)`.
    func location(forGlobalMs globalMs: Int64) -> (entryIndex: Int, localOffsetMs: Int64)? {
        guard !entries.isEmpty else { return nil }
        let clamped = min(max(0, globalMs), totalDurationMs)
        for (idx, entry) in entries.enumerated() {
            let isLast = idx == entries.count - 1
            if clamped < entry.endMs || isLast {
                let local = min(max(0, clamped - entry.startMs), entry.durationMs)
                return (idx, local)
            }
        }
        return nil
    }

    /// Computes global seek position (ms) for a row in `segmentIndex` at `offsetMs`:
    /// sum of preceding audio segments' durations + clamp(offsetMs, 0, segment.audioDurationMs).
    func seekMs(forRowSegment segmentIndex: Int, offsetMs: Int64) -> Int64? {
        guard let entry = entries.first(where: { $0.segmentIndex == segmentIndex }) else { return nil }
        let clamped = min(max(0, offsetMs), entry.durationMs)
        return entry.startMs + clamped
    }

    /// Formats milliseconds as `m:ss` (or `h:mm:ss` for >= 1 hour).
    static func formatTime(ms: Int64) -> String {
        let totalSeconds = max(0, Int((Double(ms) / 1000.0).rounded(.down)))
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let seconds = totalSeconds % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%d:%02d", minutes, seconds)
    }
}
