import AVFoundation
import Combine
import Foundation

/// Virtual continuous timeline stitched across all recorded audio segments of a session.
struct SessionAudioTimeline: Equatable {
    struct Entry: Equatable {
        let segmentIndex: Int
        let url: URL
        let startMs: Int64
        let durationMs: Int64
        var endMs: Int64 { startMs + durationMs }
    }

    let sessionID: String
    let entries: [Entry]

    var totalDurationMs: Int64 { entries.last?.endMs ?? 0 }
    var isEmpty: Bool { entries.isEmpty }

    static func build(
        session: SessionFile,
        resolveURL: (String, String) -> URL?,
        fileExists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }
    ) -> SessionAudioTimeline {
        var entries: [Entry] = []
        var cursor: Int64 = 0
        for (index, segment) in session.segments.enumerated() {
            guard segment.hasAudio,
                  let rel = segment.audioFile,
                  let duration = segment.audioDurationMs, duration > 0, duration <= Int64.max - cursor,
                  let url = resolveURL(session.id, rel),
                  fileExists(url) else {
                continue
            }
            entries.append(Entry(segmentIndex: index, url: url, startMs: cursor, durationMs: duration))
            cursor += duration
        }
        return SessionAudioTimeline(sessionID: session.id, entries: entries)
    }

    func hasAudio(forSegment segmentIndex: Int) -> Bool {
        entries.contains { $0.segmentIndex == segmentIndex }
    }

    /// Maps a transcript row's `(segmentIndex, offsetMs)` to the continuous virtual timeline position:
    /// sum of preceding audio segments + clamp(offsetMs, 0, segment.audioDurationMs).
    func timelinePosition(forSegment segmentIndex: Int, offsetMs: Int64) -> Int64? {
        guard let entry = entries.first(where: { $0.segmentIndex == segmentIndex }) else { return nil }
        let clamped = max(0, min(offsetMs, entry.durationMs))
        return entry.startMs + clamped
    }

    /// Locates which segment entry and local millisecond offset corresponds to a virtual timeline position.
    func locate(timelineMs: Int64) -> (entryIndex: Int, localOffsetMs: Int64)? {
        guard !entries.isEmpty else { return nil }
        let clamped = max(0, min(timelineMs, totalDurationMs))
        for (idx, entry) in entries.enumerated() {
            if clamped < entry.endMs || idx == entries.count - 1 {
                let local = max(0, min(clamped - entry.startMs, entry.durationMs))
                return (idx, local)
            }
        }
        return nil
    }

    /// Returns the segment index and segment-local offset currently playing at `timelineMs`.
    func segmentPosition(at timelineMs: Int64) -> (segmentIndex: Int, offsetMs: Int64)? {
        guard let located = locate(timelineMs: timelineMs) else { return nil }
        let entry = entries[located.entryIndex]
        return (entry.segmentIndex, located.localOffsetMs)
    }
}

/// Multi-segment continuous local audio player with speed control (0.75x-2.0x) and subtitle seek.
final class SessionAudioPlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    static let supportedRates: [Float] = [0.75, 1.0, 1.25, 1.5, 2.0]

    @Published private(set) var timeline: SessionAudioTimeline?
    @Published private(set) var isPlaying = false
    @Published private(set) var currentTimeMs: Int64 = 0
    @Published private(set) var durationMs: Int64 = 0
    @Published var playbackRate: Float = 1.0
    @Published private(set) var errorMessage = ""

    private var player: AVAudioPlayer?
    private var currentEntryIndex = 0
    private var progressTimer: Timer?

    deinit {
        stop()
    }

    func load(_ newTimeline: SessionAudioTimeline?) {
        let effective = (newTimeline?.isEmpty == false) ? newTimeline : nil
        if timeline == effective { return }
        stop()
        timeline = effective
        durationMs = effective?.totalDurationMs ?? 0
        currentTimeMs = 0
        currentEntryIndex = 0
        errorMessage = ""
    }

    func togglePlayPause() {
        if isPlaying {
            pause()
        } else {
            if durationMs > 0 && currentTimeMs >= durationMs {
                seek(toTimelineMs: 0, autoPlay: true)
            } else {
                play()
            }
        }
    }

    func play() {
        guard let timeline, !timeline.isEmpty else { return }
        errorMessage = ""
        if player == nil {
            let located = timeline.locate(timelineMs: currentTimeMs) ?? (0, 0)
            guard preparePlayer(entryIndex: located.entryIndex, localOffsetMs: located.localOffsetMs) else { return }
        }
        guard let player else { return }
        player.enableRate = true
        player.rate = playbackRate
        if player.play() {
            isPlaying = true
            startProgressTimer()
        } else {
            stopProgressTimer()
            errorMessage = "无法播放本地录音，请检查音频输出设备"
            isPlaying = false
        }
    }

    func pause() {
        player?.pause()
        stopProgressTimer()
        syncCurrentTimeFromPlayer()
        isPlaying = false
    }

    func stop() {
        stopProgressTimer()
        player?.delegate = nil
        player?.stop()
        player = nil
        isPlaying = false
        currentEntryIndex = 0
        currentTimeMs = 0
    }

    func setRate(_ rate: Float) {
        let clamped = Self.supportedRates.contains(rate) ? rate : max(0.5, min(2.0, rate))
        playbackRate = clamped
        if let player {
            player.enableRate = true
            player.rate = clamped
        }
    }

    func seek(toTimelineMs ms: Int64, autoPlay: Bool? = nil) {
        guard let timeline, let located = timeline.locate(timelineMs: ms) else { return }
        errorMessage = ""
        let shouldPlay = autoPlay ?? isPlaying
        if located.entryIndex != currentEntryIndex || player == nil {
            guard preparePlayer(entryIndex: located.entryIndex, localOffsetMs: located.localOffsetMs) else { return }
        } else if let player {
            let maxTime = max(0, player.duration - 0.01)
            player.currentTime = min(maxTime, Double(located.localOffsetMs) / 1000.0)
        }
        let entry = timeline.entries[located.entryIndex]
        currentTimeMs = entry.startMs + located.localOffsetMs
        if shouldPlay {
            play()
        } else {
            pause()
            currentTimeMs = entry.startMs + located.localOffsetMs
        }
    }

    @discardableResult
    func seek(toSegment segmentIndex: Int, offsetMs: Int64, autoPlay: Bool = true) -> Bool {
        guard let timeline,
              let target = timeline.timelinePosition(forSegment: segmentIndex, offsetMs: offsetMs) else {
            return false
        }
        seek(toTimelineMs: target, autoPlay: autoPlay)
        return true
    }

    static func formatTime(_ ms: Int64) -> String {
        let totalSeconds = max(0, Int(ms / 1000))
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let seconds = totalSeconds % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%02d:%02d", minutes, seconds)
    }

    static func formatRate(_ rate: Float) -> String {
        if abs(rate - rate.rounded()) < 0.001 {
            return String(format: "%.1fx", rate)
        }
        if abs(rate * 10 - (rate * 10).rounded()) < 0.001 {
            return String(format: "%.1fx", rate)
        }
        return String(format: "%.2fx", rate)
    }

    private func preparePlayer(entryIndex: Int, localOffsetMs: Int64) -> Bool {
        guard let timeline, timeline.entries.indices.contains(entryIndex) else { return false }
        let entry = timeline.entries[entryIndex]
        player?.delegate = nil
        player?.stop()
        player = nil
        do {
            let next = try AVAudioPlayer(contentsOf: entry.url)
            next.delegate = self
            next.enableRate = true
            next.rate = playbackRate
            next.prepareToPlay()
            if localOffsetMs > 0 {
                let maxTime = max(0, next.duration - 0.01)
                next.currentTime = min(maxTime, Double(localOffsetMs) / 1000.0)
            }
            player = next
            currentEntryIndex = entryIndex
            return true
        } catch {
            stopProgressTimer()
            errorMessage = "无法读取录音文件：\(error.localizedDescription)"
            isPlaying = false
            return false
        }
    }

    private func startProgressTimer() {
        stopProgressTimer()
        let timer = Timer(timeInterval: 0.06, repeats: true) { [weak self] _ in
            self?.syncCurrentTimeFromPlayer()
        }
        RunLoop.main.add(timer, forMode: .common)
        progressTimer = timer
    }

    private func stopProgressTimer() {
        progressTimer?.invalidate()
        progressTimer = nil
    }

    private func syncCurrentTimeFromPlayer() {
        guard let timeline, timeline.entries.indices.contains(currentEntryIndex), let player else { return }
        let entry = timeline.entries[currentEntryIndex]
        let localMs = Int64((player.currentTime * 1000.0).rounded())
        currentTimeMs = min(durationMs, entry.startMs + max(0, min(localMs, entry.durationMs)))
    }

    func audioPlayerDidFinishPlaying(_ finishedPlayer: AVAudioPlayer, successfully flag: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.player === finishedPlayer, self.isPlaying else { return }
            guard let timeline = self.timeline else {
                self.stop()
                return
            }
            if flag && self.currentEntryIndex + 1 < timeline.entries.count {
                let nextIndex = self.currentEntryIndex + 1
                if self.preparePlayer(entryIndex: nextIndex, localOffsetMs: 0) {
                    self.currentTimeMs = timeline.entries[nextIndex].startMs
                    self.play()
                }
            } else {
                self.stopProgressTimer()
                self.isPlaying = false
                self.currentTimeMs = self.durationMs
                self.player?.delegate = nil
                self.player = nil
            }
        }
    }

    func audioPlayerDecodeErrorDidOccur(_ failedPlayer: AVAudioPlayer, error: Error?) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.player === failedPlayer else { return }
            self.stop()
            self.errorMessage = "录音文件解码失败"
        }
    }
}
