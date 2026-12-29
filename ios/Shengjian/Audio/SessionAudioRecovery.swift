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
        guard fm.fileExists(atPath: audioRoot.path),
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
            guard fm.fileExists(atPath: itemURL.path, isDirectory: &isDir), isDir.boolValue else { continue }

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

        // 1. Clean stray temporary files from interrupted finalization.
        for name in entries where name.hasSuffix(".m4a.tmp") || name.hasSuffix(".tmp.m4a") || name.hasSuffix(".recover.aac") || name.hasSuffix(".tmp") {
            let url = dirURL.appendingPathComponent(name)
            if (try? fm.removeItem(at: url)) != nil { report.cleanedOrphans += 1 }
        }

        // 2. Discover recoverable `.aac.part` streams and `.part` chunk directories.
        var recoverable: [(index: Int, url: URL, isDirectory: Bool)] = []
        for name in entries {
            if let idx = parseSegmentIndex(name: name, suffix: ".aac.part") {
                recoverable.append((idx, dirURL.appendingPathComponent(name), false))
            } else if let idx = parseSegmentIndex(name: name, suffix: ".part") {
                let url = dirURL.appendingPathComponent(name)
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                    recoverable.append((idx, url, true))
                }
            }
        }
        recoverable.sort { $0.index < $1.index }

        var recoveredDurations: [Int: Int64] = [:]
        for item in recoverable {
            guard let finalURL = store.segmentAudioURL(for: sessionID, segment: item.index) else {
                try? fm.removeItem(at: item.url)
                continue
            }
            let durationMs: Int64
            if item.isDirectory {
                durationMs = await recoverChunkDirectory(from: item.url, to: finalURL)
            } else {
                durationMs = (try? await RawAudioRecorder.remuxADTS(from: item.url, to: finalURL)) ?? 0
            }
            try? fm.removeItem(at: item.url)
            if durationMs > 0 {
                recoveredDurations[item.index] = durationMs
            } else {
                report.cleanedOrphans += 1
            }
        }

        // 3. Reconcile with `<sessionID>.json` (also catching finalized `seg-<idx>.m4a` left right before JSON write).
        let jsonURL = store.directory.appendingPathComponent(sessionID + ".json")
        let jsonExistsOnDisk = fm.fileExists(atPath: jsonURL.path)
        let loadedRecord = store.load(id: sessionID)

        // Do not touch audio belonging to a newer-version or unreadable JSON on disk.
        if jsonExistsOnDisk && loadedRecord == nil {
            return report
        }

        // Scan existing finalized `seg-<idx>.m4a` files that might be missing from JSON metadata.
        let postEntries = (try? fm.contentsOfDirectory(atPath: dirURL.path)) ?? []
        var finalizedFiles: [(index: Int, url: URL)] = []
        for name in postEntries {
            if let idx = parseSegmentIndex(name: name, suffix: ".m4a") {
                finalizedFiles.append((idx, dirURL.appendingPathComponent(name)))
            }
        }
        finalizedFiles.sort { $0.index < $1.index }

        if var record = loadedRecord {
            var changed = false
            for (idx, url) in finalizedFiles {
                let existingDuration: Int64
                if let d = recoveredDurations[idx] {
                    existingDuration = d
                } else if record.segments.indices.contains(idx), record.segments[idx].hasValidAudio {
                    continue
                } else {
                    existingDuration = await SessionAudioMerger.durationMs(of: url)
                }
                guard existingDuration > 0 else { continue }
                let fallbackStart = record.segments.last?.endedAtMs
                    ?? record.segments.last?.startedAtMs
                    ?? record.updatedAtMs
                while record.segments.count <= idx {
                    record.segments.append(.init(
                        startedAtMs: fallbackStart,
                        endedAtMs: fallbackStart,
                        targetLanguage: record.segments.last?.targetLanguage,
                        mode: "live_translate"
                    ))
                }
                record.segments[idx].audioFile = SessionRecord.relativeAudioPath(sessionID: sessionID, segmentIndex: idx)
                record.segments[idx].audioDurationMs = existingDuration
                record.segments[idx].audioMime = SessionRecord.Segment.audioMimeType
                if record.segments[idx].endedAtMs == nil {
                    record.segments[idx].endedAtMs = record.segments[idx].startedAtMs + existingDuration
                }
                changed = true
            }
            if changed {
                let latestEnd = record.segments.compactMap(\.endedAtMs).max() ?? record.updatedAtMs
                record.updatedAtMs = max(record.updatedAtMs, latestEnd)
                if !record.titleEdited {
                    record.title = SessionExport.defaultTitle(
                        createdAtMs: record.createdAtMs,
                        rows: record.rows,
                        hasAudio: record.hasAudio
                    )
                }
                if (try? store.save(record)) != nil {
                    report.recoveredSessionIDs.insert(sessionID)
                }
            }
        } else {
            // JSON does not exist on disk: recover into a brand-new audio-only v1 session if audio exists.
            var validAudio: [(index: Int, url: URL, durationMs: Int64)] = []
            for (idx, url) in finalizedFiles {
                let dur: Int64
                if let known = recoveredDurations[idx] {
                    dur = known
                } else {
                    dur = await SessionAudioMerger.durationMs(of: url)
                }
                if dur > 0 {
                    validAudio.append((idx, url, dur))
                } else {
                    try? fm.removeItem(at: url)
                    report.cleanedOrphans += 1
                }
            }
            if let first = validAudio.first, let maxIdx = validAudio.map(\.index).max() {
                let modDate = (try? fm.attributesOfItem(atPath: first.url.path)[.modificationDate] as? Date) ?? Date()
                let endedBase = SessionRecord.nowMs(modDate)
                let createdAtMs = max(0, endedBase - first.durationMs)
                var segments: [SessionRecord.Segment] = []
                var cursorStart = createdAtMs
                let byIdx = Dictionary(uniqueKeysWithValues: validAudio.map { ($0.index, $0.durationMs) })
                for idx in 0...maxIdx {
                    if let dur = byIdx[idx] {
                        let end = cursorStart + dur
                        segments.append(.init(
                            startedAtMs: cursorStart,
                            endedAtMs: end,
                            targetLanguage: nil,
                            mode: "live_translate",
                            audioFile: SessionRecord.relativeAudioPath(sessionID: sessionID, segmentIndex: idx),
                            audioDurationMs: dur,
                            audioMime: SessionRecord.Segment.audioMimeType
                        ))
                        cursorStart = end
                    } else {
                        segments.append(.init(
                            startedAtMs: cursorStart,
                            endedAtMs: cursorStart,
                            targetLanguage: nil,
                            mode: "live_translate"
                        ))
                    }
                }
                let updatedAtMs = segments.compactMap(\.endedAtMs).max() ?? createdAtMs
                let title = SessionExport.defaultTitle(createdAtMs: createdAtMs, rows: [], hasAudio: true)
                let record = SessionRecord(
                    id: sessionID,
                    title: title,
                    titleEdited: false,
                    createdAtMs: createdAtMs,
                    updatedAtMs: updatedAtMs,
                    segments: segments,
                    rows: []
                )
                if (try? store.save(record)) != nil {
                    report.recoveredSessionIDs.insert(sessionID)
                }
            } else {
                // Orphan directory with no JSON and no recoverable audio.
                if (try? fm.removeItem(at: dirURL)) != nil {
                    report.cleanedOrphans += 1
                }
                return report
            }
        }

        // Remove empty directory if nothing remains.
        if let remaining = try? fm.contentsOfDirectory(atPath: dirURL.path), remaining.isEmpty {
            try? fm.removeItem(at: dirURL)
        }
        return report
    }

    private static func recoverChunkDirectory(from partDir: URL, to finalURL: URL) async -> Int64 {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: partDir.path) else { return 0 }
        let chunkURLs = names
            .filter { $0.hasSuffix(".m4a") }
            .sorted()
            .map { partDir.appendingPathComponent($0) }
        guard !chunkURLs.isEmpty else { return 0 }
        var validChunks: [URL] = []
        for url in chunkURLs {
            if await SessionAudioMerger.durationMs(of: url) > 0 {
                validChunks.append(url)
            }
        }
        guard !validChunks.isEmpty else { return 0 }
        do {
            try await SessionAudioMerger.merge(urls: validChunks, to: finalURL)
            return await SessionAudioMerger.durationMs(of: finalURL)
        } catch {
            return 0
        }
    }

    private static func parseSegmentIndex(name: String, suffix: String) -> Int? {
        guard name.hasPrefix("seg-"), name.hasSuffix(suffix) else { return nil }
        let body = name.dropFirst(4).dropLast(suffix.count)
        guard !body.isEmpty, body.allSatisfy(\.isASCII), let idx = Int(body), idx >= 0 else { return nil }
        return idx
    }
}
