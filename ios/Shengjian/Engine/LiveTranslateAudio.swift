import Foundation

/// Reassembles PCM16 samples across websocket messages; duplicate events never replay sound.
struct LiveTranslateAudioDecoder {
    private var seen = RecentIDs()
    private var completed = RecentIDs()
    private var tails: [String: UInt8] = [:]

    mutating func consume(_ event: [String: Any]) throws -> Data? {
        guard let type = event["type"] as? String, ["response.audio.delta", "response.audio.done"].contains(type) else { return nil }
        if let id = event["event_id"] as? String, !seen.insert(id) { return nil }
        guard let item = event["item_id"] as? String else { throw AIError.message(tr("err_audio_missing_item_id")) }
        guard !completed.contains(item) else { return nil }
        if type == "response.audio.done" {
            completed.insert(item)
            guard tails.removeValue(forKey: item) == nil else { throw AIError.message(tr("err_audio_incomplete")) }
            return nil
        }
        guard let encoded = event["delta"] as? String, let chunk = Data(base64Encoded: encoded) else {
            throw AIError.message(tr("err_audio_invalid_format"))
        }
        var data = Data()
        if let tail = tails.removeValue(forKey: item) { data.append(tail) }
        data.append(chunk)
        if data.count % 2 == 1 { tails[item] = data.removeLast() }
        return data.isEmpty ? nil : data
    }
    var hasIncompleteSample: Bool { !tails.isEmpty }

}

/// Delayed mode releases whole utterances only after source, translation and audio are final.
/// It uses the server's source/output associations, including when those arrive after the audio.
struct LiveTranslatePlaybackQueue {
    let timing: LiveTranslatePlaybackTiming
    private var decoder = LiveTranslateAudioDecoder()
    private var buffers: [String: Data] = [:]
    private var audioDone = RecentIDs()
    private var released = RecentIDs()
    private var bufferedBytes = 0

    init(timing: LiveTranslatePlaybackTiming) {
        self.timing = timing
    }

    var hasPendingAudio: Bool { bufferedBytes > 0 }
    var hasIncompleteSample: Bool { decoder.hasIncompleteSample }

    mutating func consume(_ event: [String: Any], transcripts: LiveTranslateEvents) throws -> [Data] {
        let pcm = try decoder.consume(event)
        if timing == .streaming { return pcm.map { [$0] } ?? [] }
        if let id = event["item_id"] as? String {
            if let pcm, !released.contains(id) {
                guard bufferedBytes + pcm.count <= 24000 * 2 * 30 else {
                    throw AIError.message(tr("err_audio_pending_timeout"))
                }
                buffers[id, default: Data()].append(pcm); bufferedBytes += pcm.count
            }
            if event["type"] as? String == "response.audio.done" { audioDone.insert(id) }
        }
        var ready: [Data] = []
        for source in transcripts.order {
            guard let row = transcripts.rows[source] else { continue }
            let waiting = row.outputs.filter { !released.contains($0) }
            if !row.outputs.isEmpty && waiting.isEmpty { continue }
            // An earlier utterance must not be overtaken by later completed output.
            guard row.source.done else { break }
            if row.outputs.isEmpty {
                if row.source.text.isEmpty { continue }
                break
            }
            guard waiting.allSatisfy({ audioDone.contains($0) && transcripts.outputs[$0]?.done == true }) else { break }
            for output in waiting {
                released.insert(output)
                if let data = buffers.removeValue(forKey: output) {
                    bufferedBytes -= data.count; ready.append(data)
                }
            }
        }
        return ready
    }
}

/// Match translated audio to a finalized source ID for dialogue routing. Never retain played audio.
struct LiveTranslateReplayCache {
    private var decoder = LiveTranslateAudioDecoder()
    private var pending: [String: Data] = [:]
    private var arrivalOrder: [String] = []
    private var done = RecentIDs()
    private var rejected = RecentIDs()
    private var finalized = RecentIDs()
    private var pendingBytes = 0
    private let capacity = 24_000 * 2 * 30

    private mutating func take(_ id: String) -> Data? {
        guard let bytes = pending.removeValue(forKey: id) else { return nil }
        pendingBytes -= bytes.count
        arrivalOrder.removeAll { $0 == id }
        return bytes
    }

    mutating func consume(_ event: [String: Any], transcripts: LiveTranslateEvents) -> [(String, Data)] {
        var clips: [(String, Data)] = []
        let id = event["item_id"] as? String ?? ""
        do {
            if let pcm = try decoder.consume(event), !rejected.contains(id) {
                // A missing source/final cannot reserve the entire cache against later clips.
                if (pending[id]?.count ?? 0) + pcm.count > capacity {
                    _ = take(id)
                    rejected.insert(id)
                } else {
                    if pending[id] == nil { arrivalOrder.append(id) }
                    while pendingBytes + pcm.count > capacity || arrivalOrder.count > 200 {
                        guard let oldest = arrivalOrder.first else { break }
                        _ = take(oldest)
                        rejected.insert(oldest)
                        if oldest == id { break }
                    }
                    if !rejected.contains(id) {
                        pending[id, default: Data()].append(pcm)
                        pendingBytes += pcm.count
                    }
                }
            }
            if event["type"] as? String == "response.audio.done" { done.insert(id) }
        } catch {
            _ = take(id)
            rejected.insert(id)
        }
        for source in transcripts.order {
            guard !finalized.contains(source), let row = transcripts.rows[source], row.source.done,
                  !row.outputs.isEmpty, transcripts.translation(for: row).done,
                  row.outputs.allSatisfy({ done.contains($0) || rejected.contains($0) }) else { continue }
            finalized.insert(source)
            var pcm = Data()
            for output in row.outputs {
                if let data = take(output) { pcm.append(data) }
            }
            guard !pcm.isEmpty, pcm.count <= capacity,
                  row.outputs.allSatisfy({ !rejected.contains($0) }) else { continue }
            clips.append((source, pcm))
        }
        return clips
    }
}
