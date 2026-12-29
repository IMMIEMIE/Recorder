import AVFoundation
import Foundation

enum SessionAudioMergeError: LocalizedError {
    case emptyInput
    case noPlayableTracks
    case exporterUnavailable
    case exportFailed(String)

    var errorDescription: String? {
        switch self {
        case .emptyInput: return "没有可合并的音频片段"
        case .noPlayableTracks: return "音频文件损坏或不含有效音轨"
        case .exporterUnavailable: return "系统音频封装组件不可用"
        case .exportFailed(let reason): return reason.isEmpty ? "音频无损封装失败" : reason
        }
    }
}

/// Lossless `.m4a` concatenation and remuxing via AVFoundation passthrough (`AVAssetExportPresetPassthrough`).
/// Single inputs are copied/moved directly without re-encoding; multi-chunk inputs are concatenated losslessly.
enum SessionAudioMerger {
    /// Synchronously measures an audio file's playable duration in milliseconds (0 if unreadable or empty).
    static func audioDurationMs(of url: URL) -> Int64 {
        guard !SessionStore.isSymlink(url), let file = try? AVAudioFile(forReading: url),
              file.length > 0, file.fileFormat.sampleRate > 0 else { return 0 }
        let ms = (Double(file.length) / file.fileFormat.sampleRate * 1000.0).rounded()
        return ms.isFinite && ms > 0 && ms < Double(Int64.max) ? Int64(ms) : 0
    }

    /// Concatenates one or more `.m4a` (or ADTS `.aac`) files losslessly into `destinationURL` as `.m4a`.
    /// When `privatePermissions` is true, enforces `0600` before atomic publish.
    static func merge(urls: [URL], to destinationURL: URL, privatePermissions: Bool = false) async throws {
        guard !urls.isEmpty else { throw SessionAudioMergeError.emptyInput }
        guard !urls.contains(where: SessionStore.isSymlink) else { throw SessionAudioMergeError.noPlayableTracks }
        let fm = FileManager.default
        let destDir = destinationURL.deletingLastPathComponent()
        if !fm.fileExists(atPath: destDir.path) {
            try fm.createDirectory(
                at: destDir,
                withIntermediateDirectories: true,
                attributes: privatePermissions ? [.posixPermissions: 0o700] : nil
            )
        }

        // Single `.m4a` file: direct copy without re-muxing.
        if urls.count == 1 && urls[0].pathExtension.lowercased() == "m4a" {
            let temp = tempSiblingM4A(for: destinationURL)
            defer { try? fm.removeItem(at: temp) }
            try fm.copyItem(at: urls[0], to: temp)
            try publish(temporary: temp, to: destinationURL, privatePermissions: privatePermissions)
            return
        }

        let composition = AVMutableComposition()
        guard let compositionTrack = composition.addMutableTrack(
            withMediaType: .audio,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ) else {
            throw SessionAudioMergeError.exporterUnavailable
        }

        var cursor = CMTime.zero
        // Fail the entire export on an unreadable input instead of publishing a silently shortened file.
        for sourceURL in urls {
            let asset = AVURLAsset(url: sourceURL, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
                throw SessionAudioMergeError.noPlayableTracks
            }
            let range = try await track.load(.timeRange)
            guard range.duration.isNumeric, range.duration.seconds > 0 else {
                throw SessionAudioMergeError.noPlayableTracks
            }
            try compositionTrack.insertTimeRange(range, of: track, at: cursor)
            cursor = CMTimeAdd(cursor, range.duration)
        }

        guard let exportSession = AVAssetExportSession(
            asset: composition,
            presetName: AVAssetExportPresetPassthrough
        ) else {
            throw SessionAudioMergeError.exporterUnavailable
        }

        // AVAssetExportPresetPassthrough supports multi-segment lossless AAC concatenation into the
        // ISO MPEG-4 container (`.mp4`, MIME `audio/mp4`); publishing atomically as `.m4a` keeps
        // standard M4A/audio-only extension and full AVFoundation/Finder/cross-platform playability.
        let tempURL = tempSiblingURL(for: destinationURL, fileExtension: "mp4")
        defer { try? fm.removeItem(at: tempURL) }
        exportSession.shouldOptimizeForNetworkUse = false

        if #available(macOS 15.0, *) {
            try await exportSession.export(to: tempURL, as: .mp4)
        } else {
            exportSession.outputURL = tempURL
            exportSession.outputFileType = .mp4
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                nonisolated(unsafe) let session = exportSession
                session.exportAsynchronously {
                    switch session.status {
                    case .completed:
                        continuation.resume()
                    case .cancelled:
                        continuation.resume(throwing: CancellationError())
                    default:
                        let reason = session.error?.localizedDescription ?? "导出状态异常（\(session.status.rawValue)）"
                        continuation.resume(throwing: SessionAudioMergeError.exportFailed(reason))
                    }
                }
            }
        }

        guard audioDurationMs(of: tempURL) > 0 else { throw SessionAudioMergeError.noPlayableTracks }
        try publish(temporary: tempURL, to: destinationURL, privatePermissions: privatePermissions)
    }

    /// Blocking wrapper for background recovery queues.
    static func mergeBlocking(urls: [URL], to destinationURL: URL, privatePermissions: Bool = false) throws {
        let semaphore = DispatchSemaphore(value: 0)
        var capturedError: Error?
        Task.detached(priority: .utility) {
            do {
                try await merge(urls: urls, to: destinationURL, privatePermissions: privatePermissions)
            } catch {
                capturedError = error
            }
            semaphore.signal()
        }
        semaphore.wait()
        if let capturedError { throw capturedError }
    }

    /// Atomically publishes a temporary `.m4a` file into `destinationURL` with optional `0600` mode.
    static func publish(temporary: URL, to destinationURL: URL, privatePermissions: Bool) throws {
        let fm = FileManager.default
        if privatePermissions {
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
        }
        if Darwin.rename(temporary.path, destinationURL.path) == 0 {
            return
        }
        let code = errno
        throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }

    private static func tempSiblingM4A(for destinationURL: URL) -> URL {
        tempSiblingURL(for: destinationURL, fileExtension: "m4a")
    }

    private static func tempSiblingURL(for destinationURL: URL, fileExtension: String) -> URL {
        destinationURL
            .deletingLastPathComponent()
            .appendingPathComponent(".\(UUID().uuidString).tmp.\(fileExtension)")
    }
}
