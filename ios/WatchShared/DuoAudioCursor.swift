import Foundation

extension DuoSnapshot {
    // Older phones only send text and have neither provider field.
    var usesSystemSpeech: Bool { serviceName == nil && providerAudio == nil }
    var captionsOnly: Bool { !usesSystemSpeech && providerAudio != true }
}

/// Playback packets are independent of caption revisions. A late retry must
/// never play twice, including after muting or a same-session reconnect.
struct DuoAudioCursor {
    private var session: UUID?
    private var turn: UUID?
    private var lastSequence = -1

    mutating func accept(sessionID: UUID, turnID: UUID, sequence: Int,
                         page: DuoSnapshot?, enabled: Bool) -> Bool {
        guard sequence >= 0, let page, page.sessionID == sessionID, page.providerAudio == true,
              page.audioTurnID == turnID, page.stage != .inactive, page.speaker != .watch,
              page.stage == .ready || (page.speaker == .phone && page.turnID == turnID) else { return false }
        if session != sessionID || turn != turnID {
            session = sessionID
            turn = turnID
            lastSequence = -1
        }
        // A muted or disconnected receiver may legitimately miss some packets.
        guard sequence > lastSequence else { return false }
        lastSequence = sequence
        return enabled
    }
}
