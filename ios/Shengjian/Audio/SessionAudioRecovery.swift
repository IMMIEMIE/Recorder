import Foundation

/// Scans `sessions/audio/` on startup to recover crash-interrupted recordings into playable `.m4a`
/// files, reconcile their metadata into `SessionRecord` v1 JSONs, and purge orphan artifacts.
enum SessionAudioRecovery {
    struct Report: Equatable, Sendable {
        var recoveredSessionIDs: Set<String> = []
        var cleanedOrphans: Int = 0
    }

    static func recoverAndClean(
        store: SessionStore,
        activeSessionIDs: Set<String> = []
    ) async -> Report {
        var report = Report()
        let fm = FileManager.default
        let audioRoot = store.audioRoot
        try? store.clearAudioExports()
        guard !SessionStore.isSymlink(audioRoot), fm.fileExists(atPath: audioRoot.path),
              let topItems = try? fm.contentsOfDirectory(atPath: audioRoot.path) else {
            return report
        }

        for name in topItems.sorted() {
            let itemURL = audioRoot.appendingPathComponent(name)
            if name.hasSuffix(".tmp") || name.hasSuffix(".recover.aac") {
                if (try? fm.removeItem(at: itemURL)) != nil { report.cleanedOrphans += 1 }
                continue
            }
            guard SessionRecord.isValidID(name), !activeSessionIDs.contains(name) else { continue }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: itemURL.path, isDirectory: &isDir), isDir.boolValue,
                  (try? store.ensureAudioDirectory(for: name)) != nil else { continue }

            let subReport = await processSessionDirectory(
                sessionID: name,
                dirURL: itemURL,
                store: store
            )
            report.recoveredSessionIDs.formUnion(subReport.recoveredSessionIDs)
            report.cleanedOrphans += subReport.cleanedOrphans
        }
        return report
    }

    private static func processSessionDirectory(
        sessionID: String,
        dirURL: URL,
        store: SessionStore
    ) async -> Report {
        var report = Report()
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: dirURL.path) else { return report }

        let jsonURL = store.directory.appendingPathComponent(sessionID + ".json")
        let loadedRecord = store.load(id: sessionID)
        // Never alter audio if the session JSON is unreadable or requires a newer app.
        if loadedRecord == nil && fm.fileExists(atPath: jsonURL.path) { return report }

        // 1. Clean stray temporary files from interrupted finalization.
        for name in entries where name.hasSuffix(".m4a.tmp") || name.hasSuffix(".tmp.m4a") || name.hasSuffix(".recover.aac") || name.hasSuffix(".tmp") {
            let url = dirURL.appendingPathComponent(name)
            if (try? fm.removeItem(at: url)) != nil { report.cleanedOrphans += 1 }
        }

        // 2. Discover recoverable `.aac.part` streams and `.part` chunk directories.
        var recoverable: [(index: Int, url: URL, isDirectory: Bool)] = []
        for name in entries {
            guard !SessionStore.isSymlink(dirURL.appendingPathComponent(name)) else { continue }
            if let idx = SessionRecord.audioSegmentIndex(name, suffix: ".aac.part") {
                recoverable.append((idx, dirURL.appendingPathComponent(name), false))
            } else if let idx = SessionRecord.audioSegmentIndex(name, suffix: ".part") {
                let url = dirURL.appendingPathComponent(name)
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                    recoverable.append((idx, url, true))
                }
            }
        }
        recoverable.sort { $0.index < $1.index }

        var recoveredDurations: [Int: Int64] = [:]
        var retryRequired = false
        for item in recoverable {
            guard let finalURL = store.segmentAudioURL(for: sessionID, segment: item.index),
                  !SessionStore.isSymlink(finalURL) else { continue }
            do {
                // A kill between rename and unlink may leave both files. Prefer a playable final.
                var duration = fm.fileExists(atPath: finalURL.path) ? await SessionAudioMerger.durationMs(of: finalURL) : 0
                if duration <= 0 {
                    if item.isDirectory {
                        duration = try await recoverChunkDirectory(from: item.url, to: finalURL)
                    } else {
                        duration = try await RawAudioRecorder.remuxADTS(from: item.url, to: finalURL)
                    }
                }
                if duration > 0 {
                    recoveredDurations[item.index] = duration
                } else {
                    report.cleanedOrphans += 1
                }
                try? fm.removeItem(at: item.url)
            } catch {
                // I/O errors and encoder availability can be transient. Retry on the next launch.
                retryRequired = true
            }
        }

        // 3. A crash after atomic publication but before the JSON write only leaves the final file.
        guard let postEntries = try? fm.contentsOfDirectory(atPath: dirURL.path) else { return report }
        var record = loadedRecord
        var changed = false
        let indices = postEntries.compactMap { SessionRecord.audioSegmentIndex($0, suffix: ".m4a") }.sorted()
        for idx in indices {
            let path = SessionRecord.relativeAudioPath(sessionID: sessionID, segmentIndex: idx)
            guard let url = store.resolveAudioURL(for: sessionID, relativePath: path) else { continue }
            if recoveredDurations[idx] == nil, let record, record.segments.indices.contains(idx) {
                let old = record.segments[idx]
                if old.hasValidAudio && old.audioFile == path && old.audioMime == SessionRecord.Segment.audioMimeType
                    && old.endedAtMs != nil { continue }
            }
            let duration: Int64
            if let recovered = recoveredDurations[idx] {
                duration = recovered
            } else {
                duration = await SessionAudioMerger.durationMs(of: url)
            }
            guard duration > 0 else {
                if loadedRecord == nil {
                    // A protected file or unavailable media service may become readable later.
                    if isClearlyInvalidM4A(url) {
                        try? fm.removeItem(at: url)
                        report.cleanedOrphans += 1
                    } else {
                        retryRequired = true
                    }
                }
                continue
            }
            SessionStore.applyAudioFileProtection(to: url)
            if record == nil {
                let modified = (try? fm.attributesOfItem(atPath: url.path)[.modificationDate] as? Date) ?? Date()
                let start = max(0, SessionRecord.nowMs(modified) - duration)
                record = SessionRecord(id: sessionID, title: "", createdAtMs: start, updatedAtMs: start)
            }
            guard var updated = record else { continue }
            let fallback = updated.segments.last?.endedAtMs ?? updated.segments.last?.startedAtMs ?? updated.updatedAtMs
            // Do not let a malformed filename allocate an unbounded array of synthetic segments.
            guard idx <= updated.segments.count + 1024 else {
                retryRequired = true
                continue
            }
            while updated.segments.count <= idx {
                updated.segments.append(.init(
                    startedAtMs: fallback,
                    endedAtMs: updated.segments.count == idx ? nil : fallback,
                    targetLanguage: updated.segments.last?.targetLanguage,
                    mode: "live_translate"
                ))
            }
            var segment = updated.segments[idx]
            segment.audioFile = path
            segment.audioDurationMs = duration
            segment.audioMime = SessionRecord.Segment.audioMimeType
            if segment.endedAtMs == nil {
                let end = segment.startedAtMs.addingReportingOverflow(duration)
                guard !end.overflow else { continue }
                segment.endedAtMs = end.partialValue
            }
            updated.segments[idx] = segment
            updated.updatedAtMs = max(updated.updatedAtMs, segment.endedAtMs ?? updated.updatedAtMs)
            record = updated
            changed = true
        }
        if changed, var record {
            if !record.titleEdited {
                record.title = SessionExport.defaultTitle(
                    createdAtMs: record.createdAtMs, rows: record.rows, hasAudio: record.hasAudio
                )
            }
            if (try? store.save(record)) != nil {
                report.recoveredSessionIDs.insert(sessionID)
            }
        } else if loadedRecord == nil && !retryRequired {
            if (try? fm.removeItem(at: dirURL)) != nil { report.cleanedOrphans += 1 }
            return report
        }

        // Remove empty directory if nothing remains.
        if let remaining = try? fm.contentsOfDirectory(atPath: dirURL.path), remaining.isEmpty {
            try? fm.removeItem(at: dirURL)
        }
        return report
    }

    private static func recoverChunkDirectory(from partDir: URL, to finalURL: URL) async throws -> Int64 {
        let fm = FileManager.default
        let names = try fm.contentsOfDirectory(atPath: partDir.path)
        let chunkURLs = names
            .filter { $0.hasSuffix(".m4a") }
            .sorted()
            .map { partDir.appendingPathComponent($0) }
        guard !chunkURLs.isEmpty else { return 0 }
        var validChunks: [URL] = []
        for url in chunkURLs where !SessionStore.isSymlink(url) {
            if await SessionAudioMerger.durationMs(of: url) > 0 {
                validChunks.append(url)
            } else if !isClearlyInvalidM4A(url) {
                throw SessionAudioError.noAudio
            }
        }
        guard !validChunks.isEmpty else { return 0 }
        try await SessionAudioMerger.merge(urls: validChunks, to: finalURL)
        let duration = await SessionAudioMerger.durationMs(of: finalURL)
        guard duration > 0 else { throw SessionAudioError.noAudio }
        return duration
    }

    private static func isClearlyInvalidM4A(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        do {
            let header = try handle.read(upToCount: 8) ?? Data()
            return header.count < 8 || header.suffix(4) != Data("ftyp".utf8)
        } catch { return false }
    }
}
