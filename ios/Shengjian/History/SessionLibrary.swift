import Foundation
import Observation
import UIKit

/// The selection follows the reader. Incoming audio always belongs to recordingID, even while the
/// reader searches history or opens another session. All disk work is ordered on a single queue.
@MainActor @Observable
final class SessionLibrary {
    private static let saveKey = "sessions.persist.enabled"
    private let defaults: UserDefaults
    private let store: SessionStore
    private let io = DispatchQueue(label: "shengjian.sessions", qos: .utility)
    private var records: [String: SessionRecord] = [:]
    private(set) var loaded = false
    var error: String?
    var saveSessions: Bool {
        didSet { defaults.set(saveSessions, forKey: Self.saveKey) }
    }
    var selectedID: String? {
        didSet { historicalRows = nil }
    }
    private(set) var recordingID: String?
    var selected: SessionRecord? { selectedID.flatMap { records[$0] } }

    /// Temporary sessions must never be implicitly written later by renaming or resuming one.
    @ObservationIgnored private var memoryOnly = Set<String>()
    @ObservationIgnored private var pending: Task<Void, Never>?
    @ObservationIgnored private var positions: [String: Int] = [:]
    @ObservationIgnored private var previous: SessionRecord?
    @ObservationIgnored private var historicalRows: (language: String, rows: [LiveRow])?

    init(store: SessionStore = SessionStore(), defaults: UserDefaults = .standard) {
        self.store = store
        self.defaults = defaults
        self.saveSessions = defaults.object(forKey: Self.saveKey) as? Bool ?? true
        io.async { [weak self] in
            let list = store.list()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                for file in list where self.records[file.id] == nil { self.records[file.id] = file }
                self.loaded = true
            }
        }
    }

    var sessions: [SessionRecord] {
        records.values.sorted { $0.updatedAtMs == $1.updatedAtMs ? $0.id < $1.id : $0.updatedAtMs > $1.updatedAtMs }
    }

    func begin(targetLanguage: String?) {
        guard recordingID == nil else { return }
        let now = SessionRecord.nowMs()
        previous = selected
        var record = previous ?? SessionRecord(id: SessionRecord.newID(),
            title: SessionExport.defaultTitle(createdAtMs: now, rows: []), createdAtMs: now, updatedAtMs: now)
        record.segments.append(.init(startedAtMs: now, targetLanguage: targetLanguage, mode: "live_translate"))
        record.updatedAtMs = now
        records[record.id] = record
        recordingID = record.id
        selectedID = record.id
    }

    /// Keep finalized rows in display order, even when an earlier sentence finishes later. Rows no
    /// longer present in the engine's bounded display window remain in history and in exports.
    func update(rows: [LiveRow]) {
        guard let id = recordingID, var record = records[id] else { return }
        let segment = record.segments.count - 1
        let target = record.segments[segment].targetLanguage
        var next = rows.lazy.compactMap { self.positions[$0.id] }.first ?? record.rows.count
        var changed = false
        for row in rows {
            let position = positions[row.id]
            let old = position.map { record.rows[$0] }
            if let position { next = position + 1 }
            guard let final = row.finalized(segment: segment, target: target, old: old), old != final else { continue }
            if let position {
                record.rows[position] = final
            } else {
                if next < record.rows.count {
                    for (key, index) in positions where index >= next { positions[key] = index + 1 }
                }
                positions[row.id] = next
                record.rows.insert(final, at: next)
                next += 1
            }
            changed = true
        }
        guard changed else { return }
        if !record.titleEdited {
            record.title = SessionExport.defaultTitle(createdAtMs: record.createdAtMs, rows: record.rows)
        }
        record.updatedAtMs = SessionRecord.nowMs()
        records[id] = record
        if !saveSessions { memoryOnly.insert(id) }
        if pending == nil {
            pending = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                self?.flush()
            }
        }
    }

    func flush() {
        guard let pending else { return }
        pending.cancel()
        self.pending = nil
        if let id = recordingID, let record = records[id] { save(record) }
    }

    func finish() {
        guard let id = recordingID, var record = records[id] else { return }
        pending?.cancel()
        pending = nil
        if positions.isEmpty {
            // A canceled connection should not create a blank session or alter an earlier segment.
            if var original = previous {
                original.title = record.title
                original.titleEdited = record.titleEdited
                records[id] = original
                if original != previous { save(original) }
            } else {
                records[id] = nil
                if selectedID == id { selectedID = nil }
            }
        } else {
            record.updatedAtMs = SessionRecord.nowMs()
            record.segments[record.segments.count - 1].endedAtMs = record.updatedAtMs
            records[id] = record
            save(record)
        }
        positions.removeAll()
        previous = nil
        recordingID = nil
        historicalRows = nil
    }

    func rename(id: String, title: String) {
        guard var record = records[id] else { return }
        let clean = SessionExport.clean(title)
        record.titleEdited = !clean.isEmpty
        record.title = clean.isEmpty ? SessionExport.defaultTitle(createdAtMs: record.createdAtMs, rows: record.rows) : clean
        records[id] = record
        if id == recordingID && positions.isEmpty {
            if var original = previous {
                original.title = record.title
                original.titleEdited = record.titleEdited
                previous = original
                save(original)
            }
        } else {
            save(record)
        }
    }

    func delete(id: String) {
        guard id != recordingID, let file = records.removeValue(forKey: id) else { return }
        if selectedID == id { selectedID = nil }
        perform({ try $0.delete(id: id) }, onFailure: { $0.records[id] = file })
    }

    func deleteAll() {
        guard loaded, recordingID == nil else { return }
        records.removeAll()
        selectedID = nil
        memoryOnly.removeAll()
        perform({ try $0.deleteAll() }, onFailure: { $0.reloadAfterDeletionFailure() })
    }

    private func reloadAfterDeletionFailure() {
        io.async { [store, weak self] in
            let remaining = store.list()
            DispatchQueue.main.async { [weak self] in
                for file in remaining { self?.records[file.id] = file }
            }
        }
    }

    private func save(_ record: SessionRecord) {
        guard saveSessions, !memoryOnly.contains(record.id), record.hasContent else { return }
        perform { try $0.save(record) }
    }

    private func perform(_ action: @escaping (SessionStore) throws -> Void,
                         onFailure: @escaping (SessionLibrary) -> Void = { _ in }) {
        let task = UIApplication.shared.beginBackgroundTask(withName: "Session history")
        io.async { [store, weak self] in
            let result = Result { try action(store) }
            DispatchQueue.main.async { [weak self] in
                if task != .invalid { UIApplication.shared.endBackgroundTask(task) }
                if let self, case .failure(let failure) = result {
                    onFailure(self)
                    self.error = tr("err_session_save_failed", failure.localizedDescription)
                }
            }
        }
    }

    // For tests and callers that need to observe the file immediately after flushing.
    func waitForIO() async {
        await withCheckedContinuation { continuation in
            io.async { DispatchQueue.main.async { continuation.resume() } }
        }
    }

    func transcript(live: [LiveRow]) -> [LiveRow] {
        guard let selected else { return [] }
        let active = selected.id == recordingID
        if active && previous == nil { return live }
        // Previously recorded segments are immutable. Avoid rebuilding them for each audio meter
        // update and interim caption while recording continues at the end of a long session.
        let language = InterfaceLanguage.selected
        if let cached = historicalRows, cached.language == language {
            return active ? cached.rows + live : cached.rows
        }
        let earlier = active ? previous?.rows ?? [] : selected.rows
        var result: [LiveRow] = []
        var lastSegment: Int?
        let prefix = "history-\(selected.id)-"
        func continued(_ segment: Int) {
            let ms = selected.segments[segment].startedAtMs
            let label = tr("marker_continued", SessionExport.stamp(ms, zone: .current))
            result.append(LiveRow(id: prefix + "segment-\(segment)", startMs: ms, marker: label))
        }
        for (index, row) in earlier.enumerated() {
            if lastSegment != nil && row.segment != lastSegment { continued(row.segment) }
            lastSegment = row.segment
            let start = selected.segments[row.segment].startedAtMs.addingReportingOverflow(row.offsetMs)
            let ms = start.overflow ? selected.createdAtMs : start.partialValue
            var item = LiveRow(id: prefix + "\(index)", startMs: ms)
            item.source = row.source
            item.translation = row.translation
            item.sourceDone = true
            item.translationDone = true
            item.committed = true
            if row.kind == .break { item.marker = tr("marker_connection_break") }
            item.speaker = row.languages.speaker
            item.sourceLanguage = row.languages.source
            item.targetLanguage = row.languages.target ?? selected.segments[row.segment].targetLanguage
            item.languageSwitch = row.languages.languageSwitch
            result.append(item)
        }
        if active && !earlier.isEmpty { continued(selected.segments.count - 1) }
        historicalRows = (language, result)
        return active ? result + live : result
    }

    func startDate(for row: LiveRow) -> Date {
        let origin = row.id.hasPrefix("history-") ? 0 : recordingID.flatMap { records[$0]?.segments.last?.startedAtMs } ?? 0
        return Date(timeIntervalSince1970: (Double(origin) + Double(row.startMs)) / 1000)
    }
}

private extension LiveRow {
    /// Never serialize partial captions. A late translation updates an existing source in place.
    func finalized(segment: Int, target: String?, old: SessionRecord.Row?) -> SessionRecord.Row? {
        guard !serviceChange else { return nil }
        let offset = old?.offsetMs ?? max(0, startMs)
        if !marker.isEmpty {
            return .init(segment: segment, kind: .break, offsetMs: offset, source: "", translation: "")
        }
        guard sourceDone else { return nil }
        let language = targetLanguage ?? (speaker == nil ? target : nil)
        let sameTurn = old?.languages.speaker == speaker && old?.languages.target == language
        let text = translationDone ? translation : (sameTurn ? old?.translation ?? "" : "")
        guard !source.isEmpty || !text.isEmpty else { return nil }
        return .init(segment: segment, offsetMs: offset, source: source, translation: text,
                     languages: .init(target: language, source: sourceLanguage, speaker: speaker,
                                      languageSwitch: languageSwitch))
    }
}
