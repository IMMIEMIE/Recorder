import AVFoundation
import Foundation

enum SessionAudioError: Error, Equatable {
    case noAudio
    case exportSessionUnavailable
    case exportFailed(String)
}

/// Lossless multi-segment `.m4a` merger and duration utility built exclusively on AVFoundation.
enum SessionAudioMerger {
    /// Returns the precise duration in milliseconds of an audio file, or 0 if unreadable.
    static func durationMs(of url: URL) async -> Int64 {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let duration = try? await asset.load(.duration) else { return 0 }
        let seconds = CMTimeGetSeconds(duration)
        guard seconds.isFinite, seconds > 0 else { return 0 }
        return Int64((seconds * 1000.0).rounded())
    }

    /// Returns ordered, path-validated, existing `.m4a` URLs for all valid audio segments in `session`.
    static func segmentURLs(for session: SessionRecord, store: SessionStore) -> [URL] {
        SessionAudioTimeline(session: session, store: store, checkFileExists: true).entries.map(\.url)
    }

    /// Prepares an exportable `.m4a` URL for `session`:
    /// - Single segment: returns the existing segment `.m4a` URL directly (`isTemporary = false`).
    /// - Multiple segments: losslessly concatenates into a temporary `.m4a` file (`isTemporary = true`).
    static func prepareExportURL(
        for session: SessionRecord,
        store: SessionStore,
        temporaryDirectory: URL = FileManager.default.temporaryDirectory
    ) async throws -> (url: URL, isTemporary: Bool) {
        let urls = segmentURLs(for: session, store: store)
        guard !urls.isEmpty else { throw SessionAudioError.noAudio }
        if urls.count == 1 {
            return (urls[0], false)
        }
        let dir = temporaryDirectory.appendingPathComponent("shengjian-export-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let destURL = dir.appendingPathComponent(SessionExport.audioFileName(session), isDirectory: false)
        do {
            try await merge(urls: urls, to: destURL)
            return (destURL, true)
        } catch {
            try? FileManager.default.removeItem(at: dir)
            throw error
        }
    }

    /// Prepares a URL whose filename matches `SessionExport.audioFileName(session)` for sharing
    /// (zero-copy hardlink/copy for single segment, lossless merge for multi-segment).
    static func prepareFriendlyShareURL(
        for session: SessionRecord,
        store: SessionStore,
        temporaryDirectory: URL = FileManager.default.temporaryDirectory
    ) async throws -> URL {
        let urls = segmentURLs(for: session, store: store)
        guard !urls.isEmpty else { throw SessionAudioError.noAudio }
        let dir = temporaryDirectory.appendingPathComponent("shengjian-share-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let destURL = dir.appendingPathComponent(SessionExport.audioFileName(session), isDirectory: false)
        do {
            if urls.count == 1 {
                do {
                    try FileManager.default.linkItem(at: urls[0], to: destURL)
                } catch {
                    try FileManager.default.copyItem(at: urls[0], to: destURL)
                }
                SessionStore.applyAudioFileProtection(to: destURL)
            } else {
                try await merge(urls: urls, to: destURL)
            }
            return destURL
        } catch {
            try? FileManager.default.removeItem(at: dir)
            throw error
        }
    }

    /// Losslessly concatenates one or more `.m4a` segment files into `destinationURL` using
    /// `AVMutableComposition` + `AVAssetExportSession(presetName: AVAssetExportPresetPassthrough)`.
    static func merge(urls: [URL], to destinationURL: URL) async throws {
        guard !urls.isEmpty else { throw SessionAudioError.noAudio }
        let fm = FileManager.default
        let parent = destinationURL.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)

        if urls.count == 1 {
            let tempURL = parent.appendingPathComponent(destinationURL.lastPathComponent + ".tmp")
            try? fm.removeItem(at: tempURL)
            try fm.copyItem(at: urls[0], to: tempURL)
            SessionStore.applyAudioFileProtection(to: tempURL)
            try atomicReplace(tempURL: tempURL, destinationURL: destinationURL)
            return
        }

        let composition = AVMutableComposition()
        guard let compositionTrack = composition.addMutableTrack(
            withMediaType: .audio,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ) else {
            throw SessionAudioError.exportSessionUnavailable
        }

        var cursor = CMTime.zero
        var insertedCount = 0
        for url in urls {
            let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            let tracks = try await asset.loadTracks(withMediaType: .audio)
            guard let sourceTrack = tracks.first else { continue }
            let trackRange = try await sourceTrack.load(.timeRange)
            let range: CMTimeRange
            if CMTimeGetSeconds(trackRange.duration) > 0 {
                range = trackRange
            } else {
                let assetDuration = try await asset.load(.duration)
                guard CMTimeGetSeconds(assetDuration) > 0 else { continue }
                range = CMTimeRange(start: .zero, duration: assetDuration)
            }
            try compositionTrack.insertTimeRange(range, of: sourceTrack, at: cursor)
            cursor = CMTimeAdd(cursor, range.duration)
            insertedCount += 1
        }
        guard insertedCount > 0, CMTimeGetSeconds(cursor) > 0 else {
            throw SessionAudioError.noAudio
        }

        let tempURL = parent.appendingPathComponent(".\(UUID().uuidString).tmp.m4a", isDirectory: false)
        try? fm.removeItem(at: tempURL)
        defer { try? fm.removeItem(at: tempURL) }

        try await exportPassthrough(asset: composition, to: tempURL)
        SessionStore.applyAudioFileProtection(to: tempURL)
        try atomicReplace(tempURL: tempURL, destinationURL: destinationURL)
    }

    /// Exports an `AVAsset` losslessly using `AVAssetExportPresetPassthrough`.
    /// Prefers `.m4a` and falls back to `.mp4` (ISO Base Media audio/mp4 container) when
    /// `AVMutableComposition` passthrough requires `.mp4`.
    static func exportPassthrough(asset: AVAsset, to outputURL: URL) async throws {
        let fm = FileManager.default
        let fileTypes: [AVFileType] = [.m4a, .mp4]
        var lastError: Error?
        for fileType in fileTypes {
            try? fm.removeItem(at: outputURL)
            guard let exporter = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
                throw SessionAudioError.exportSessionUnavailable
            }
            do {
                try await exporter.export(to: outputURL, as: fileType)
                return
            } catch {
                lastError = error
            }
        }
        throw SessionAudioError.exportFailed(lastError?.localizedDescription ?? "passthrough export failed")
    }

    static func atomicReplace(tempURL: URL, destinationURL: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: destinationURL.path) {
            _ = try fm.replaceItemAt(destinationURL, withItemAt: tempURL, backupItemName: nil, options: [])
        } else {
            try fm.moveItem(at: tempURL, to: destinationURL)
        }
        SessionStore.applyAudioFileProtection(to: destinationURL)
    }
}
