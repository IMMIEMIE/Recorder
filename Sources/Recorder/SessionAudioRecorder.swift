import AVFoundation
import Foundation

/// Records an independently recoverable ADTS stream on a bounded serial writer queue.
/// A single AAC encoder per segment avoids accumulating 2112 priming samples at each checkpoint.
final class SessionAudioRecorder {
    static let sampleRate: Double = 16000
    static let channels: Int = 1
    static let bitRate: Int = 48000
    static let chunkDurationSeconds: Double = 4.0
    static let maxBufferedBytes: Int = 128_000 // ~4 s of 16 kHz mono PCM16
    static let minimumFreeBytes: Int64 = 100 * 1024 * 1024 // 100 MB

    static let aacSettings: [String: Any] = [
        AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
        AVSampleRateKey: sampleRate,
        AVNumberOfChannelsKey: channels,
        AVEncoderBitRateKey: bitRate,
        AVEncoderBitRateStrategyKey: AVAudioBitRateStrategy_Constant,
    ]

    struct MergeJob {
        let sessionID: String
        let segmentIndex: Int
        let partDirectory: URL
        let chunkURLs: [URL]
        let destinationURL: URL
        let relativePath: String
        let estimatedDurationMs: Int64
    }

    enum StopResult {
        case none
        case ready(relativePath: String, durationMs: Int64)
        case merging(MergeJob)
    }

    let store: SessionStore
    let sessionID: String
    let segmentIndex: Int
    let chunkMaxFrames: Int
    private let freeSpaceProvider: (URL) -> Int64?

    var onFailure: ((String) -> Void)?

    private let writerQueue = DispatchQueue(label: "recorder.session-audio.writer", qos: .utility)
    private let queueLock = NSLock()
    private var pendingChunks: [Data] = []
    private var bufferedBytes = 0
    private var drainScheduled = false
    private var accepting = false
    private var failed = false
    private(set) var droppedChunkCount = 0

    // Writer-queue-only state.
    private var partDirectory: URL?
    private var destinationURL: URL?
    private var currentFile: AVAudioFile?
    private var framesSinceSpaceCheck = 0
    private(set) var hasRecoverableAudio = false
    private var totalWrittenFrames: Int64 = 0
    private var reportedFailure = false

    init(
        store: SessionStore,
        sessionID: String,
        segmentIndex: Int,
        chunkDurationSeconds: Double = SessionAudioRecorder.chunkDurationSeconds,
        freeSpaceProvider: @escaping (URL) -> Int64? = SessionAudioRecorder.volumeAvailableBytes
    ) {
        self.store = store
        self.sessionID = sessionID
        self.segmentIndex = segmentIndex
        self.chunkMaxFrames = max(1600, Int((chunkDurationSeconds * Self.sampleRate).rounded()))
        self.freeSpaceProvider = freeSpaceProvider
    }

    static func volumeAvailableBytes(at url: URL) -> Int64? {
        var probe = url
        let fm = FileManager.default
        while !fm.fileExists(atPath: probe.path) {
            let parent = probe.deletingLastPathComponent()
            if parent.path == probe.path { break }
            probe = parent
        }
        guard let values = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]) else {
            return nil
        }
        return [values.volumeAvailableCapacityForImportantUsage, values.volumeAvailableCapacity.map(Int64.init)]
            .compactMap { $0 }.min()
    }

    /// Prepares the `seg-<index>.part/` directory and starts accepting PCM16 frames.
    /// Throws if free disk space is below 100 MB or the directory cannot be created.
    func start() throws {
        if let free = freeSpaceProvider(store.directory), free < Self.minimumFreeBytes {
            throw NSError(
                domain: "SessionAudioRecorder",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "磁盘可用空间不足 100 MB，已停止本地录音；实时转写不受影响"]
            )
        }
        let sessionDir = try store.prepareAudioDirectory(for: sessionID)
        let partDir = sessionDir.appendingPathComponent("seg-\(segmentIndex).part", isDirectory: true)
        let fm = FileManager.default
        guard let dest = store.segmentAudioURL(for: sessionID, segment: segmentIndex),
              !fm.fileExists(atPath: dest.path), !SessionStore.isSymlink(dest),
              !SessionStore.isSymlink(partDir) else {
            throw SessionFile.DecodeError.invalid("segment")
        }
        // Never replace a recording that is waiting for recovery.
        try fm.createDirectory(at: partDir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: partDir.path)
        writerQueue.sync {
            self.partDirectory = partDir
            self.destinationURL = dest
            self.currentFile = nil
            self.framesSinceSpaceCheck = 0
            self.hasRecoverableAudio = false
            self.totalWrittenFrames = 0
            self.reportedFailure = false
        }
        queueLock.lock()
        pendingChunks.removeAll()
        bufferedBytes = 0
        drainScheduled = false
        failed = false
        accepting = true
        queueLock.unlock()
    }

    /// Non-blocking bounded enqueue of 16 kHz mono PCM16 bytes. Drops incoming frames when full.
    func append(_ pcm: Data) {
        guard !pcm.isEmpty else { return }
        queueLock.lock()
        guard accepting && !failed else {
            queueLock.unlock()
            return
        }
        if bufferedBytes + pcm.count > Self.maxBufferedBytes {
            droppedChunkCount += 1
            queueLock.unlock()
            return
        }
        pendingChunks.append(pcm)
        bufferedBytes += pcm.count
        let shouldDispatch = !drainScheduled
        if shouldDispatch { drainScheduled = true }
        queueLock.unlock()

        if shouldDispatch {
            writerQueue.async { [weak self] in
                self?.drainPendingLocked()
            }
        }
    }

    /// Drain and close on the writer queue. Long recordings remux asynchronously in AppModel.
    func stop() -> StopResult {
        queueLock.lock()
        accepting = false
        queueLock.unlock()

        return writerQueue.sync {
            drainPendingLocked()
            currentFile = nil
            guard let partDir = partDirectory, let destURL = destinationURL else { return .none }
            partDirectory = nil
            let stream = partDir.appendingPathComponent("stream.aac")
            guard totalWrittenFrames > 0, FileManager.default.fileExists(atPath: stream.path) else {
                try? FileManager.default.removeItem(at: partDir)
                return .none
            }
            let relativePath = SessionFile.audioRelativePath(sessionID: sessionID, segmentIndex: segmentIndex)
            let estimatedMs = max(1, Int64((Double(totalWrittenFrames) / Self.sampleRate * 1000.0).rounded()))
            if totalWrittenFrames <= chunkMaxFrames {
                do {
                    try SessionAudioMerger.mergeBlocking(urls: [stream], to: destURL, privatePermissions: true)
                    let durationMs = SessionAudioMerger.audioDurationMs(of: destURL)
                    guard durationMs > 0 else { throw SessionAudioMergeError.noPlayableTracks }
                    try? FileManager.default.removeItem(at: partDir)
                    return .ready(relativePath: relativePath, durationMs: durationMs)
                } catch {
                    hasRecoverableAudio = true
                    notifyFailureLocked("本地录音保存失败，实时转写不受影响")
                    return .none
                }
            }
            return .merging(MergeJob(
                sessionID: sessionID,
                segmentIndex: segmentIndex,
                partDirectory: partDir,
                chunkURLs: [stream],
                destinationURL: destURL,
                relativePath: relativePath,
                estimatedDurationMs: estimatedMs
            ))
        }
    }

    /// Simulates a kill while the ADTS file is still open.
    func flushForTesting() {
        queueLock.lock()
        accepting = false
        queueLock.unlock()
        writerQueue.sync {
            drainPendingLocked()
        }
    }

    static func completeMerge(_ job: MergeJob) async -> (relativePath: String, durationMs: Int64)? {
        do {
            try await SessionAudioMerger.merge(
                urls: job.chunkURLs,
                to: job.destinationURL,
                privatePermissions: true
            )
            try? FileManager.default.removeItem(at: job.partDirectory)
            let measured = SessionAudioMerger.audioDurationMs(of: job.destinationURL)
            let durationMs = measured > 0 ? measured : job.estimatedDurationMs
            return durationMs > 0 ? (job.relativePath, durationMs) : nil
        } catch {
            return nil
        }
    }

    private func drainPendingLocked() {
        while true {
            queueLock.lock()
            if pendingChunks.isEmpty {
                drainScheduled = false
                queueLock.unlock()
                return
            }
            let batch = pendingChunks
            pendingChunks.removeAll(keepingCapacity: true)
            bufferedBytes = 0
            let isFailed = failed
            queueLock.unlock()

            if isFailed { continue }
            for data in batch {
                writePCMLocked(data)
                if reportedFailure { break }
            }
        }
    }

    private func writePCMLocked(_ pcm: Data) {
        let totalSamples = pcm.count / 2
        guard totalSamples > 0 else { return }

        do {
            guard let partDir = partDirectory else { return }
            if currentFile == nil {
                let stream = partDir.appendingPathComponent("stream.aac")
                guard !SessionStore.isSymlink(stream) else { throw SessionFile.DecodeError.invalid("stream") }
                currentFile = try AVAudioFile(
                    forWriting: stream, settings: Self.aacSettings, commonFormat: .pcmFormatInt16, interleaved: true
                )
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stream.path)
            }
            guard let file = currentFile,
                  let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(totalSamples)),
                  let channel = buffer.int16ChannelData?[0] else {
                failLocked("本地录音编码器初始化失败，已停止本次录音；实时转写不受影响")
                return
            }
            buffer.frameLength = AVAudioFrameCount(totalSamples)
            pcm.copyBytes(to: UnsafeMutableRawBufferPointer(start: channel, count: totalSamples * 2))
            try file.write(from: buffer)
            totalWrittenFrames += Int64(totalSamples)
            framesSinceSpaceCheck += totalSamples
            if framesSinceSpaceCheck >= chunkMaxFrames {
                framesSinceSpaceCheck = 0
                if let free = freeSpaceProvider(partDir), free < Self.minimumFreeBytes {
                    failLocked("磁盘可用空间不足 100 MB，已停止本地录音；实时转写不受影响")
                }
            }
        } catch {
            failLocked("本地录音写入失败，已停止本次录音；实时转写不受影响")
        }
    }

    private func failLocked(_ message: String) {
        currentFile = nil
        queueLock.lock()
        failed = true
        accepting = false
        pendingChunks.removeAll()
        bufferedBytes = 0
        queueLock.unlock()
        notifyFailureLocked(message)
    }

    private func notifyFailureLocked(_ message: String) {
        guard !reportedFailure else { return }
        reportedFailure = true
        let handler = onFailure
        handler?(message)
    }
}

/// Scans `sessions/audio/` on launch (off the main thread) to recover interrupted `.part` recordings
/// into valid `.m4a` segments, patch or synthesize their `SessionFile`, and remove orphan directories / `.tmp` files.
enum SessionAudioRecovery {
    struct Report: Equatable {
        var awaitingRecovery = Set<String>()
        var recoveredSegments = 0
        var createdSessions = 0
        var cleanedOrphans = 0
        var cleanedTemps = 0
        var changed: Bool { recoveredSegments > 0 || createdSessions > 0 || cleanedOrphans > 0 || cleanedTemps > 0 }
    }

    private static let recoveryQueue = DispatchQueue(label: "recorder.session-audio.recovery", qos: .utility)

    static func recoverAsync(
        store: SessionStore,
        skipSessionIDs: @escaping () -> Set<String> = { [] },
        completion: @escaping (Report) -> Void
    ) {
        recoveryQueue.async {
            let report = scan(store: store, skipSessionIDs: skipSessionIDs)
            DispatchQueue.main.async {
                completion(report)
            }
        }
    }

    @discardableResult
    static func recover(store: SessionStore, skipSessionIDs: Set<String> = []) -> Report {
        scan(store: store, skipSessionIDs: { skipSessionIDs })
    }

    private static func scan(store: SessionStore, skipSessionIDs: () -> Set<String>) -> Report {
        var report = Report()
        let fm = FileManager.default
        let audioRoot = store.audioRoot
        guard store.safeAudioRoot, fm.fileExists(atPath: audioRoot.path),
              let entries = try? fm.contentsOfDirectory(atPath: audioRoot.path) else {
            return report
        }

        // Snapshot capture state after enumerating directories. New sessions cannot be in both
        // this list and the set of sessions safe to repair.
        let skipped = skipSessionIDs()
        for name in entries {
            let itemURL = audioRoot.appendingPathComponent(name)
            if name.hasSuffix(".tmp") || name.hasSuffix(".tmp.m4a") || name.hasSuffix(".tmp.mp4") {
                if (try? fm.removeItem(at: itemURL)) != nil { report.cleanedTemps += 1 }
                continue
            }
            guard SessionFile.isValidID(name), !skipped.contains(name), !SessionStore.isSymlink(itemURL) else { continue }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: itemURL.path, isDirectory: &isDir), isDir.boolValue else { continue }

            recoverSessionDirectory(
                sessionID: name,
                sessionAudioDir: itemURL,
                store: store,
                report: &report
            )
        }
        return report
    }

    private static func recoverSessionDirectory(
        sessionID: String,
        sessionAudioDir: URL,
        store: SessionStore,
        report: inout Report
    ) {
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(atPath: sessionAudioDir.path) else { return }

        for name in children where name.hasPrefix(".share-") || name.hasSuffix(".tmp") ||
            name.hasSuffix(".tmp.m4a") || name.hasSuffix(".tmp.mp4") || name.hasSuffix(".tmp.aac") {
            if (try? fm.removeItem(at: sessionAudioDir.appendingPathComponent(name))) != nil {
                report.cleanedTemps += 1
            }
        }

        let existing = store.load(id: sessionID)
        let json = store.sessionFileURL(for: sessionID)
        // Leave unknown or corrupt session versions and their recordings intact.
        if existing == nil && (fm.fileExists(atPath: json.path) || SessionStore.isSymlink(json)) { return }
        var pendingRetry = false
        for name in children {
            guard let index = parsePartIndex(name, suffix: ".part") ?? parsePartIndex(name, suffix: ".aac.part"),
                  let dest = store.segmentAudioURL(for: sessionID, segment: index) else { continue }
            let part = sessionAudioDir.appendingPathComponent(name)
            guard !SessionStore.isSymlink(part), !SessionStore.isSymlink(dest) else { continue }
            do {
                if SessionAudioMerger.audioDurationMs(of: dest) == 0 {
                    try recoverPart(part, to: dest)
                }
                try fm.removeItem(at: part)
            } catch {
                // A full disk or temporary export failure must not discard recoverable input.
                pendingRetry = true
                report.awaitingRecovery.insert(sessionID)
            }
        }

        // A kill can also occur after atomic publication but before writing the segment's JSON.
        guard let files = try? fm.contentsOfDirectory(atPath: sessionAudioDir.path) else { return }
        let indices = files.compactMap { parsePartIndex($0, suffix: ".m4a") }.sorted()
        var session = existing ?? SessionFile(id: sessionID, title: "", createdAtMs: 0, updatedAtMs: 0)
        var recovered = 0
        for index in indices {
            if let existing, existing.segments.indices.contains(index), existing.segments[index].hasAudio,
               existing.segments[index].endedAtMs != nil { continue }
            guard let file = store.segmentAudioURL(for: sessionID, segment: index) else { continue }
            let duration = SessionAudioMerger.audioDurationMs(of: file)
            guard duration > 0 else { continue }
            let attributes = try? fm.attributesOfItem(atPath: file.path)
            let end = (attributes?[.modificationDate] as? Date).map(SessionFile.nowMs) ?? SessionFile.nowMs()
            let start = max(0, end - duration)
            if existing == nil && recovered == 0 { session.createdAtMs = start }
            // Without a JSON file there is no evidence of any preceding text-only segments.
            let targetIndex = existing == nil ? recovered : index
            guard let target = store.segmentAudioURL(for: sessionID, segment: targetIndex) else { continue }
            do {
                try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
                if index != targetIndex {
                    try SessionAudioMerger.publish(temporary: file, to: target, privatePermissions: true)
                }
            } catch { return }
            while session.segments.count <= targetIndex {
                let lastEnd = session.segments.last?.endedAtMs ?? start
                session.segments.append(.init(startedAtMs: lastEnd, endedAtMs: lastEnd, targetLanguage: nil, mode: "local_asr"))
            }
            var segment = session.segments[targetIndex]
            if targetIndex >= (existing?.segments.count ?? 0) {
                segment.startedAtMs = start
                segment.endedAtMs = end
            } else if segment.endedAtMs == nil {
                let (endMs, overflow) = segment.startedAtMs.addingReportingOverflow(duration)
                guard !overflow else { return }
                segment.endedAtMs = endMs
            }
            segment.audioFile = SessionFile.audioRelativePath(sessionID: sessionID, segmentIndex: targetIndex)
            segment.audioDurationMs = duration
            segment.audioMime = SessionFile.audioMimeType
            session.segments[targetIndex] = segment
            session.updatedAtMs = max(session.updatedAtMs, end)
            recovered += 1
        }

        guard recovered > 0 else {
            if existing == nil, !pendingRetry, (try? fm.removeItem(at: sessionAudioDir)) != nil {
                report.cleanedOrphans += 1
            }
            return
        }
        if !session.titleEdited {
            session.title = SessionExport.defaultTitle(createdAtMs: session.createdAtMs, rows: session.rows, hasAudio: true)
        }
        if (try? store.save(session)) != nil {
            report.recoveredSegments += recovered
            if existing == nil { report.createdSessions += 1 }
        } else {
            report.awaitingRecovery.insert(sessionID)
        }
    }

    private static func recoverPart(_ part: URL, to destination: URL) throws {
        let fm = FileManager.default
        let stream = part.lastPathComponent.hasSuffix(".aac.part") ? part : part.appendingPathComponent("stream.aac")
        if fm.fileExists(atPath: stream.path), !SessionStore.isSymlink(stream) {
            // Trim an incomplete final ADTS frame. Keep the source intact until publication succeeds.
            let data = try Data(contentsOf: stream, options: .mappedIfSafe)
            var length = 0
            while length + 7 <= data.count, data[length] == 0xff, data[length + 1] & 0xf6 == 0xf0 {
                let high = Int(data[length + 3] & 3) << 11
                let frame = high | (Int(data[length + 4]) << 3) | Int(data[length + 5] >> 5)
                guard frame > 7, length + frame <= data.count else { break }
                length += frame
            }
            guard length > 0 else { return }
            let temp = destination.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).tmp.aac")
            defer { try? fm.removeItem(at: temp) }
            if length == data.count {
                try fm.linkItem(at: stream, to: temp)
            } else {
                guard fm.createFile(atPath: temp.path, contents: data.prefix(length), attributes: [.posixPermissions: 0o600])
                else { throw CocoaError(.fileWriteUnknown) }
            }
            try SessionAudioMerger.mergeBlocking(urls: [temp], to: destination, privatePermissions: true)
        } else {
            // Recover complete chunks left by the earlier rolling-M4A recorder as well.
            let files = try fm.contentsOfDirectory(atPath: part.path)
            let chunks = files.filter { $0.hasPrefix("chunk-") && $0.hasSuffix(".m4a") }
                .sorted().map { part.appendingPathComponent($0) }
                .filter { SessionAudioMerger.audioDurationMs(of: $0) > 0 }
            if !chunks.isEmpty {
                try SessionAudioMerger.mergeBlocking(urls: chunks, to: destination, privatePermissions: true)
            }
        }
    }

    private static func parsePartIndex(_ name: String, suffix: String) -> Int? {
        guard name.hasPrefix("seg-"), name.hasSuffix(suffix) else { return nil }
        let start = name.index(name.startIndex, offsetBy: 4)
        let end = name.index(name.endIndex, offsetBy: -suffix.count)
        guard start < end else { return nil }
        let num = String(name[start..<end])
        // Reject aliases (e.g. seg-00) and unbounded sparse allocations from malformed filenames.
        guard let value = Int(num), (0...100_000).contains(value), String(value) == num else { return nil }
        return value
    }
}
