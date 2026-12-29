import AudioToolbox
import AVFoundation
import Foundation
import os

struct RecordedSegmentAudio: Equatable, Sendable {
    let relativePath: String
    let durationMs: Int64
    let mimeType: String
}

enum RawAudioFailureReason: Equatable, Sendable {
    case lowStorage
    case encoderFailed
    case writeFailed
}

/// Validates and parses frame-independent ADTS AAC streams so truncated trailing frames
/// from an abrupt crash or kill can be cleanly stripped before lossless remuxing.
enum ADTSStreamValidator {
    /// Returns the largest byte offset ending on a complete, structurally valid ADTS frame.
    static func validPrefixLength(of data: Data) -> Int {
        let count = data.count
        var offset = 0
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            while offset + 7 <= count {
                // 12-bit syncword 0xFFF, layer bits == 00
                guard base[offset] == 0xFF, (base[offset + 1] & 0xF6) == 0xF0 else { break }
                let headerLen = (base[offset + 1] & 0x01) == 0 ? 9 : 7
                let frameLen = (Int(base[offset + 3] & 0x03) << 11)
                    | (Int(base[offset + 4]) << 3)
                    | (Int(base[offset + 5] & 0xE0) >> 5)
                guard frameLen > headerLen, offset + frameLen <= count else { break }
                offset += frameLen
            }
        }
        return offset
    }
}

/// Encodes 16 kHz Mono PCM16 frames to frame-independent 16 kHz Mono AAC-LC 48 kbps ADTS frames
/// using native CoreAudio `AudioConverter`, periodically flushing to disk for crash safety.
private final class ADTSAudioEncoder {
    static let sampleRate: Double = 16_000
    static let channels: UInt32 = 1
    static let bitRate: UInt32 = 48_000
    static let samplesPerFrame: Int = 1024
    static let bytesPerFrame: Int = samplesPerFrame * 2 // 16-bit mono
    private static let syncEveryFrames: Int = 16        // ~1.024 s
    private static let primingFlushSamples: Int = 2048  // flush AAC-LC priming delay on finish

    private var converter: AudioConverterRef?
    private let fileHandle: FileHandle
    private let outputScratch: UnsafeMutableRawPointer
    private let outputScratchCapacity: Int
    private var pendingPCM = Data()
    private(set) var encodedFrames: Int = 0
    private var framesSinceSync: Int = 0
    private var closed = false

    private static let insufficientDataStatus: OSStatus = 0x6E6F6461 // 'noda'

    private final class SupplyBox {
        let base: UnsafeMutableRawPointer
        let totalBytes: Int
        var offset: Int = 0
        init(base: UnsafeMutableRawPointer, totalBytes: Int) {
            self.base = base
            self.totalBytes = totalBytes
        }
    }

    init(partURL: URL) throws {
        var inDesc = AudioStreamBasicDescription(
            mSampleRate: Self.sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: 2,
            mFramesPerPacket: 1,
            mBytesPerFrame: 2,
            mChannelsPerFrame: Self.channels,
            mBitsPerChannel: 16,
            mReserved: 0
        )
        var outDesc = AudioStreamBasicDescription(
            mSampleRate: Self.sampleRate,
            mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: UInt32(MPEG4ObjectID.AAC_LC.rawValue),
            mBytesPerPacket: 0,
            mFramesPerPacket: UInt32(Self.samplesPerFrame),
            mBytesPerFrame: 0,
            mChannelsPerFrame: Self.channels,
            mBitsPerChannel: 0,
            mReserved: 0
        )

        var created: AudioConverterRef?
        let createStatus = AudioConverterNew(&inDesc, &outDesc, &created)
        guard createStatus == noErr, let converter = created else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(createStatus))
        }

        var rate = Self.bitRate
        let rateStatus = AudioConverterSetProperty(
            converter,
            kAudioConverterEncodeBitRate,
            UInt32(MemoryLayout<UInt32>.size),
            &rate
        )
        if rateStatus != noErr {
            AudioConverterDispose(converter)
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(rateStatus))
        }

        var maxPacketSize: UInt32 = 0
        var propSize = UInt32(MemoryLayout<UInt32>.size)
        let sizeStatus = AudioConverterGetProperty(
            converter,
            kAudioConverterPropertyMaximumOutputPacketSize,
            &propSize,
            &maxPacketSize
        )
        guard sizeStatus == noErr, maxPacketSize > 0 else {
            AudioConverterDispose(converter)
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(sizeStatus))
        }

        let handle: FileHandle
        do {
            // A failed remux can leave the previous segment's only usable copy here.
            try Data().write(to: partURL, options: [.withoutOverwriting, .completeFileProtectionUntilFirstUserAuthentication])
            SessionStore.applyAudioFileProtection(to: partURL)
            handle = try FileHandle(forWritingTo: partURL)
        } catch {
            AudioConverterDispose(converter)
            throw error
        }

        self.converter = converter
        self.fileHandle = handle
        self.outputScratchCapacity = Int(maxPacketSize)
        self.outputScratch = UnsafeMutableRawPointer.allocate(byteCount: Int(maxPacketSize), alignment: 8)
    }

    deinit {
        closeInternal()
        outputScratch.deallocate()
    }

    func encode(_ pcm: Data) throws {
        guard !closed, !pcm.isEmpty else { return }
        let aligned = pcm.count & ~1
        guard aligned > 0 else { return }
        if aligned == pcm.count {
            pendingPCM.append(pcm)
        } else {
            pendingPCM.append(pcm.prefix(aligned))
        }
        // Keep enough lookahead for AAC-LC priming while streaming frames promptly.
        if pendingPCM.count >= Self.bytesPerFrame * 2 {
            try drainPendingPCM(flushing: false)
        }
    }

    func finish() throws -> Int {
        guard !closed else { return encodedFrames }
        defer { closeInternal() }
        if encodedFrames > 0 || !pendingPCM.isEmpty {
            let remainder = pendingPCM.count % Self.bytesPerFrame
            if remainder != 0 {
                pendingPCM.append(Data(count: Self.bytesPerFrame - remainder))
            }
            // Append silent flush frames to push AAC-LC priming delay (2112 samples) out.
            pendingPCM.append(Data(count: Self.primingFlushSamples * 2))
            try drainPendingPCM(flushing: true)
            try fileHandle.synchronize()
        }
        return encodedFrames
    }

    func abort() {
        closeInternal()
    }

    private func closeInternal() {
        guard !closed else { return }
        closed = true
        try? fileHandle.close()
        if let converter {
            AudioConverterDispose(converter)
            self.converter = nil
        }
    }

    private func drainPendingPCM(flushing: Bool) throws {
        guard let converter, !pendingPCM.isEmpty else { return }
        let minRetain = flushing ? 0 : Self.bytesPerFrame
        guard pendingPCM.count > minRetain else { return }

        let byteCount = pendingPCM.count
        let staging = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 8)
        defer { staging.deallocate() }
        pendingPCM.withUnsafeBytes { raw in
            if let src = raw.baseAddress {
                staging.copyMemory(from: src, byteCount: byteCount)
            }
        }

        let box = SupplyBox(base: staging, totalBytes: byteCount)
        while box.totalBytes - box.offset >= Self.bytesPerFrame || (flushing && box.offset < box.totalBytes) {
            var outPackets: UInt32 = 1
            var outBufferList = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: Self.channels,
                    mDataByteSize: UInt32(outputScratchCapacity),
                    mData: outputScratch
                )
            )
            var packetDesc = AudioStreamPacketDescription()
            let status = AudioConverterFillComplexBuffer(
                converter,
                { _, ioNumberDataPackets, ioData, _, userData in
                    guard let userData else {
                        ioNumberDataPackets.pointee = 0
                        return ADTSAudioEncoder.insufficientDataStatus
                    }
                    let supply = Unmanaged<SupplyBox>.fromOpaque(userData).takeUnretainedValue()
                    let availBytes = supply.totalBytes - supply.offset
                    let availFrames = UInt32(availBytes / 2)
                    guard availFrames > 0 else {
                        ioNumberDataPackets.pointee = 0
                        return ADTSAudioEncoder.insufficientDataStatus
                    }
                    let takeFrames = min(ioNumberDataPackets.pointee, availFrames)
                    let takeBytes = Int(takeFrames) * 2
                    ioData.pointee.mNumberBuffers = 1
                    ioData.pointee.mBuffers.mNumberChannels = ADTSAudioEncoder.channels
                    ioData.pointee.mBuffers.mDataByteSize = UInt32(takeBytes)
                    ioData.pointee.mBuffers.mData = supply.base.advanced(by: supply.offset)
                    supply.offset += takeBytes
                    ioNumberDataPackets.pointee = takeFrames
                    return noErr
                },
                Unmanaged.passUnretained(box).toOpaque(),
                &outPackets,
                &outBufferList,
                &packetDesc
            )
            if status != noErr && status != Self.insufficientDataStatus {
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
            }
            if outPackets > 0 {
                let payloadLen = Int(outBufferList.mBuffers.mDataByteSize)
                if payloadLen > 0 {
                    try writeADTSPacket(payloadLength: payloadLen)
                }
            }
            if status == Self.insufficientDataStatus || outPackets == 0 {
                break
            }
        }

        if box.offset > 0 {
            pendingPCM.removeFirst(min(box.offset, pendingPCM.count))
        }
    }

    private func writeADTSPacket(payloadLength: Int) throws {
        let fullLen = payloadLength + 7
        // ADTS 7-byte header: MPEG-4, AAC-LC (profile=1), 16000 Hz (freqIdx=8), 1 channel.
        let header: [UInt8] = [
            0xFF,
            0xF1,
            UInt8(((2 - 1) << 6) | (8 << 2) | (1 >> 2)),
            UInt8(((1 & 3) << 6) | (fullLen >> 11)),
            UInt8((fullLen & 0x7FF) >> 3),
            UInt8(((fullLen & 7) << 5) | 0x1F),
            0xFC,
        ]
        try fileHandle.write(contentsOf: header)
        try fileHandle.write(contentsOf: Data(bytesNoCopy: outputScratch, count: payloadLength, deallocator: .none))
        encodedFrames += 1
        framesSinceSync += 1
        if framesSinceSync >= Self.syncEveryFrames {
            try fileHandle.synchronize()
            framesSinceSync = 0
        }
    }
}

/// Non-blocking, crash-resilient local original-audio recorder.
/// Accepts 16 kHz mono PCM16 frames via a bounded lock-protected ring buffer and encodes
/// on a dedicated serial background queue to 16 kHz mono AAC-LC 48 kbps `.m4a`.
/// Never blocks live transcription/translation; degrades gracefully on low storage or I/O errors.
final class RawAudioRecorder: @unchecked Sendable {
    static let minimumAvailableBytes: Int64 = 100 * 1024 * 1024 // 100 MB
    static let maxBufferedBytes: Int = 192_000                  // ~6 s of 16 kHz mono PCM16
    private static let storageCheckIntervalBytes: Int = 160_000 // ~5 s of PCM16

    typealias SpaceProvider = @Sendable (URL) -> Int64?

    private struct BufferState: Sendable {
        var active = false
        var chunks: [Data] = []
        var bufferedBytes = 0
        var draining = false
        var receivedAnyPCM = false
        var droppedFrames = 0
    }

    private struct ActiveJob {
        let sessionID: String
        let segmentIndex: Int
        let partURL: URL
        let finalURL: URL
        var encoder: ADTSAudioEncoder?
        var bytesSinceSpaceCheck = 0
        var degraded = false
    }

    let store: SessionStore
    private let minimumFreeBytes: Int64
    private let availableSpace: SpaceProvider
    private let queue = DispatchQueue(label: "shengjian.audio.raw-recorder", qos: .utility)
    private let buffer = OSAllocatedUnfairLock(initialState: BufferState())
    private var job: ActiveJob?
    private var degradedHandler: (@MainActor @Sendable (RawAudioFailureReason) -> Void)?

    var onDegraded: (@MainActor @Sendable (RawAudioFailureReason) -> Void)? {
        get { degradedHandler }
        set { degradedHandler = newValue }
    }

    var hasCapturedPCM: Bool {
        buffer.withLock { $0.receivedAnyPCM }
    }

    var isActive: Bool {
        buffer.withLock { $0.active }
    }

    var droppedFrameCount: Int {
        buffer.withLock { $0.droppedFrames }
    }

    init(
        store: SessionStore,
        minimumFreeBytes: Int64 = RawAudioRecorder.minimumAvailableBytes,
        availableSpace: @escaping SpaceProvider = { RawAudioRecorder.defaultAvailableSpace(for: $0) }
    ) {
        self.store = store
        self.minimumFreeBytes = minimumFreeBytes
        self.availableSpace = availableSpace
    }

    static func defaultAvailableSpace(for url: URL) -> Int64? {
        var probe = url
        let fm = FileManager.default
        while !fm.fileExists(atPath: probe.path) {
            let parent = probe.deletingLastPathComponent()
            if parent.path == probe.path { break }
            probe = parent
        }
        if let values = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let important = values.volumeAvailableCapacityForImportantUsage {
            return important
        }
        if let values = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityKey]),
           let standard = values.volumeAvailableCapacity {
            return Int64(standard)
        }
        return nil
    }

    /// Starts recording a segment non-blockingly. Returns `false` if pre-flight validation or storage fails.
    @discardableResult
    func start(sessionID: String, segmentIndex: Int) -> Bool {
        guard SessionRecord.isValidID(sessionID), segmentIndex >= 0,
              let dir = store.audioDirectory(for: sessionID),
              let finalURL = store.segmentAudioURL(for: sessionID, segment: segmentIndex) else {
            return false
        }
        if let free = availableSpace(store.directory), free < minimumFreeBytes {
            notifyDegraded(.lowStorage)
            return false
        }

        let partURL = dir.appendingPathComponent("seg-\(segmentIndex).aac.part", isDirectory: false)
        buffer.withLock { state in
            state.active = true
            state.draining = false
            state.chunks.removeAll(keepingCapacity: false)
            state.bufferedBytes = 0
            state.receivedAnyPCM = false
            state.droppedFrames = 0
        }

        queue.async { [weak self] in
            guard let self else { return }
            self.job?.encoder?.abort()
            self.job = nil
            do {
                _ = try self.store.ensureAudioDirectory(for: sessionID)
                guard !FileManager.default.fileExists(atPath: finalURL.path),
                      !SessionStore.isSymlink(finalURL) else { throw CocoaError(.fileWriteFileExists) }
                let encoder = try ADTSAudioEncoder(partURL: partURL)
                self.job = ActiveJob(
                    sessionID: sessionID,
                    segmentIndex: segmentIndex,
                    partURL: partURL,
                    finalURL: finalURL,
                    encoder: encoder
                )
            } catch {
                self.degradeOnQueue(.encoderFailed)
            }
        }
        return true
    }

    /// Non-blocking PCM16 16 kHz mono tap. Drops frames only for local recording if bounded queue fills.
    func append(_ pcm: Data) {
        guard !pcm.isEmpty else { return }
        let shouldSchedule = buffer.withLock { state -> Bool in
            guard state.active else { return false }
            if state.bufferedBytes + pcm.count > Self.maxBufferedBytes {
                state.droppedFrames += 1
                return false
            }
            state.chunks.append(pcm)
            state.bufferedBytes += pcm.count
            state.receivedAnyPCM = true
            if state.draining { return false }
            state.draining = true
            return true
        }
        if shouldSchedule {
            queue.async { [weak self] in self?.drainOnQueue() }
        }
    }

    private func drainOnQueue() {
        while true {
            let batch = buffer.withLock { state -> [Data] in
                if state.chunks.isEmpty {
                    state.draining = false
                    return []
                }
                let taken = state.chunks
                state.chunks.removeAll(keepingCapacity: true)
                state.bufferedBytes = 0
                return taken
            }
            if batch.isEmpty { return }
            guard var current = job, !current.degraded, let encoder = current.encoder else { continue }
            for chunk in batch {
                current.bytesSinceSpaceCheck += chunk.count
                if current.bytesSinceSpaceCheck >= Self.storageCheckIntervalBytes {
                    current.bytesSinceSpaceCheck = 0
                    if let free = availableSpace(store.directory), free < minimumFreeBytes {
                        job = current
                        degradeOnQueue(.lowStorage)
                        return
                    }
                }
                do {
                    try encoder.encode(chunk)
                } catch {
                    job = current
                    degradeOnQueue(.writeFailed)
                    return
                }
            }
            job = current
        }
    }

    private func degradeOnQueue(_ reason: RawAudioFailureReason) {
        buffer.withLock { state in
            state.active = false
            state.chunks.removeAll(keepingCapacity: false)
            state.bufferedBytes = 0
        }
        if var current = job {
            current.degraded = true
            _ = try? current.encoder?.finish()
            current.encoder = nil
            job = current
        }
        notifyDegraded(reason)
    }

    private func notifyDegraded(_ reason: RawAudioFailureReason) {
        guard let handler = degradedHandler else { return }
        Task { @MainActor in handler(reason) }
    }

    /// Cancels active recording and discards any temporary `.aac.part` file without producing `.m4a`.
    func cancel() {
        buffer.withLock { state in
            state.active = false
            state.chunks.removeAll(keepingCapacity: false)
            state.bufferedBytes = 0
            state.receivedAnyPCM = false
        }
        queue.async { [weak self] in
            guard let self else { return }
            if let current = self.job {
                current.encoder?.abort()
                try? FileManager.default.removeItem(at: current.partURL)
                self.job = nil
            }
        }
    }

    /// Flushes remaining PCM, closes the ADTS stream, losslessly remuxes to `.m4a.tmp`,
    /// applies protection attributes, atomically renames to `seg-<index>.m4a`, and deletes `.aac.part`.
    func finish() async -> RecordedSegmentAudio? {
        buffer.withLock { state in
            state.active = false
            state.receivedAnyPCM = false
        }

        let completedJob: ActiveJob? = await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: nil)
                    return
                }
                self.drainOnQueue()
                guard var current = self.job else {
                    continuation.resume(returning: nil)
                    return
                }
                self.job = nil
                if let encoder = current.encoder {
                    do { _ = try encoder.finish() }
                    catch {
                        current.degraded = true
                        self.notifyDegraded(.writeFailed)
                    }
                    current.encoder = nil
                }
                continuation.resume(returning: current)
            }
        }

        guard let completedJob else { return nil }

        do {
            let durationMs = try await Self.remuxADTS(from: completedJob.partURL, to: completedJob.finalURL)
            // A zero return means there was no intact frame. Thrown errors can be transient
            // (e.g. disk full), so leave the only copy for startup recovery on those paths.
            try? FileManager.default.removeItem(at: completedJob.partURL)
            guard durationMs > 0 else { return nil }
            let relativePath = SessionRecord.relativeAudioPath(
                sessionID: completedJob.sessionID,
                segmentIndex: completedJob.segmentIndex
            )
            return RecordedSegmentAudio(
                relativePath: relativePath,
                durationMs: durationMs,
                mimeType: SessionRecord.Segment.audioMimeType
            )
        } catch {
            if !completedJob.degraded {
                notifyDegraded(.writeFailed)
            }
            return nil
        }
    }

    /// Validates an ADTS stream (trimming any incomplete trailing frame) and losslessly remuxes
    /// it into an `.m4a` file at `finalM4AURL`, returning the resulting duration in milliseconds.
    static func remuxADTS(from partURL: URL, to finalM4AURL: URL) async throws -> Int64 {
        let fm = FileManager.default
        guard fm.fileExists(atPath: partURL.path) else { return 0 }
        let rawData = try Data(contentsOf: partURL, options: [.mappedIfSafe])
        let validBytes = ADTSStreamValidator.validPrefixLength(of: rawData)
        guard validBytes >= 7 else { return 0 }

        let parent = finalM4AURL.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)

        let stagedAAC = parent.appendingPathComponent(".\(UUID().uuidString).recover.aac", isDirectory: false)
        let tempM4A = parent.appendingPathComponent(".\(UUID().uuidString).tmp.m4a", isDirectory: false)
        defer {
            try? fm.removeItem(at: stagedAAC)
            try? fm.removeItem(at: tempM4A)
        }

        if validBytes == rawData.count {
            do {
                try fm.linkItem(at: partURL, to: stagedAAC)
            } catch {
                try rawData.write(to: stagedAAC, options: [.atomic])
            }
        } else {
            try rawData.prefix(validBytes).write(to: stagedAAC, options: [.atomic])
        }

        SessionStore.applyAudioFileProtection(to: stagedAAC)
        let asset = AVURLAsset(url: stagedAAC, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        try await SessionAudioMerger.exportPassthrough(asset: asset, to: tempM4A)
        SessionStore.applyAudioFileProtection(to: tempM4A)

        let durationMs = await SessionAudioMerger.durationMs(of: tempM4A)
        guard durationMs > 0 else { throw SessionAudioError.noAudio }

        try SessionAudioMerger.atomicReplace(tempURL: tempM4A, destinationURL: finalM4AURL)
        return durationMs
    }
}
