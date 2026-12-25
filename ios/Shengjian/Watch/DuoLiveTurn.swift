import Foundation

/// Captured on the iPhone when the user starts the conversation. The key
/// never enters a Watch snapshot, a subtitle, or a history record.
struct DuoService {
    let configuration: LiveTranslateConfiguration
    let key: String
    let reconnect: Bool

    init(configuration: LiveTranslateConfiguration, key: String, reconnect: Bool) throws {
        let config = try configuration.validated(for: configuration.profile)
        let secret = try Credentials.validated(key)
        guard !secret.isEmpty else {
            throw AIError.message(tr("notice_profile_key_missing", config.profile.name))
        }
        self.configuration = config
        self.key = secret
        self.reconnect = reconnect
    }

    func direction(_ side: DuoSide, in page: DuoSnapshot, readIncoming: Bool) -> LiveTranslateConfiguration {
        let watchSpeaking = side == .watch
        var config = configuration.directed(from: watchSpeaking ? page.watchLanguage : page.phoneLanguage,
                                            to: watchSpeaking ? page.phoneLanguage : page.watchLanguage)
        config.audioOutput = readIncoming
        return config.withProviderCapabilities()
    }
}

/// A Watch turn has a known speaker, so it needs just one live service stream.
/// Provider revisions use stable row IDs. History includes the full recording,
/// independently of the 200-line phone view and the smaller Watch page.
@MainActor
final class DuoLiveTurn {
    let engine: TranslationEngine
    let id: UUID
    let side: DuoSide
    let offset: Int64
    let prefix: [DuoLine]
    var requestedAudio = false
    var playbackFailed = false
    private var ids: [String: UUID] = [:]
    private var previous: [LiveRow] = []
    private var lastNotice = ""

    init(engine: TranslationEngine, id: UUID, side: DuoSide, offset: Int64, prefix: [DuoLine]) {
        self.engine = engine
        self.id = id
        self.side = side
        self.offset = offset
        self.prefix = prefix
    }

    func update(_ page: inout DuoSnapshot, library: SessionLibrary) {
        let done = engine.state == .idle
        let notice = engine.state == .reconnecting ? engine.status : engine.notice
        if !engine.error.isEmpty {
            page.message = engine.error
        } else if notice != lastNotice {
            if page.message == lastNotice || !notice.isEmpty { page.message = notice }
            lastNotice = notice
        }
        let rows = engine.rows
        guard rows != previous || done else { return }
        defer { previous = rows }
        var lines: [DuoLine] = []
        var history: [LiveRow] = []
        var currentIDs: [String: UUID] = [:]
        var changed = false
        for (index, row) in rows.enumerated() {
            if !row.marker.isEmpty {
                if previous.indices.contains(index) == false || previous[index].id != row.id {
                    page.message = row.marker
                }
                continue
            }
            guard !row.source.isEmpty || !row.translation.isEmpty else { continue }
            let uuid = ids[row.id] ?? UUID()
            currentIDs[row.id] = uuid
            let final = row.translationDone && !row.translation.isEmpty
            lines.append(DuoLine(id: uuid, speaker: side, original: row.source, translation: row.translation,
                                 final: final, failed: done && !final ? true : nil, turnID: id))
            guard row.sourceDone || final else { continue }
            var entry = row
            entry.id = uuid.uuidString
            entry.startMs += offset
            entry.speaker = side == .watch ? "A" : "B"
            entry.sourceLanguage = side == .watch ? page.watchLanguage : page.phoneLanguage
            entry.targetLanguage = side == .watch ? page.phoneLanguage : page.watchLanguage
            // Some providers deliver the translated subtitle before its source.
            // Do not persist a provisional source alongside that translation.
            if !entry.sourceDone {
                entry.source = ""
                entry.sourceDone = true
            }
            history.append(entry)
            if !previous.indices.contains(index) || previous[index] != row { changed = true }
        }
        ids = currentIDs
        page.lines = Array(prefix.suffix(max(0, 200 - lines.count))) + lines.suffix(200)
        if changed && !history.isEmpty {
            if library.recordingID == nil {
                library.selectedID = nil
                library.begin(targetLanguage: nil)
            }
            library.update(rows: history)
        }
        if done && page.message.isEmpty {
            if lines.isEmpty { page.message = tr("turn_speech_empty") }
            else if lines.contains(where: { !$0.final }) { page.message = tr("err_translation_incomplete") }
        }
    }
}
