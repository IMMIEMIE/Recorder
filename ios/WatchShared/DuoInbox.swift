import Foundation

/// Keep the last readable page in memory independently of the live connection.
/// A fresh handshake is still required to grant a turn after losing the link.
struct DuoInbox {
    private var cursor = DuoSnapshotCursor()
    private(set) var snapshot: DuoSnapshot?
    private(set) var online = false

    mutating func disconnect() {
        online = false
    }

    mutating func dismiss() {
        guard !online else { return }
        snapshot = nil
    }

    mutating func receive(_ value: DuoSnapshot) -> Bool {
        let resuming = !online && (value.stage != .inactive || snapshot == nil)
        guard cursor.accept(value, resuming: resuming) else { return false }
        if value.stage == .inactive, let current = snapshot, !current.lines.isEmpty,
           value.endedSessionID != current.sessionID {
            disconnect()
        } else {
            snapshot = value
            online = true
        }
        return true
    }
}
