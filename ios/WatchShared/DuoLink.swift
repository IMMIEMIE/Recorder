import Foundation
import WatchConnectivity

enum DuoStage: String, Codable { case inactive, ready, preparing, listening, processing }
enum DuoSide: String, Codable { case watch, phone }

struct DuoLine: Identifiable, Codable, Equatable {
    let id: UUID
    let speaker: DuoSide
    var original: String
    var translation: String
    var final: Bool
    var failed: Bool? = nil
    var turnID: UUID? = nil
}

struct DuoSnapshot: Codable, Equatable {
    var sessionID = UUID()
    var revision = 0
    var watchLanguage = "zh"
    var phoneLanguage = "en"
    var stage: DuoStage = .inactive
    var speaker: DuoSide?
    var turnID: UUID?
    var lines: [DuoLine] = []
    var message = ""
    // An idle phone can also be suspended or newly launched. Only an explicit
    // close of this particular conversation should dismiss its watch transcript.
    var endedSessionID: UUID?
    // Absent on earlier builds, which continue to receive plain hello packets.
    var supportsRevisionPoll: Bool?
    var serviceName: String?
    var providerAudio: Bool?
    // Keep the last phone turn visible while its final audio is still in flight.
    var audioTurnID: UUID?

    // Keep the newest sentences, even when a single turn contains many.
    var wireValue: Self {
        func bounded(_ text: String, limit: Int) -> String {
            var prefix = ""
            var remaining = 5_000
            for character in text.prefix(limit) {
                remaining -= character.utf8.count
                guard remaining >= 0 else { break }
                prefix.append(character)
            }
            return prefix
        }
        var copy = self
        copy.supportsRevisionPoll = true
        copy.lines = Array(lines.suffix(32))
        copy.message = bounded(message, limit: 320)
        copy.serviceName = serviceName.map { bounded($0, limit: 120) }
        for i in copy.lines.indices {
            let source = copy.lines[i].original
            let preview = bounded(source, limit: 900)
            if !copy.lines[i].final && source != preview {
                // A long unpunctuated draft must still show the newest words.
                // This clips only the watch preview, never the translator input.
                var tail = ""
                var available = 5000 - "…".utf8.count
                for character in source.reversed().prefix(899) {
                    available -= character.utf8.count
                    guard available >= 0 else { break }
                    tail.append(character)
                }
                copy.lines[i].original = "…" + String(tail.reversed())
            } else {
                copy.lines[i].original = preview
            }
            copy.lines[i].translation = bounded(copy.lines[i].translation, limit: 900)
        }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        func fits(_ value: Self) -> Bool {
            ((try? encoder.encode(DuoPacket.snapshot(value)).count) ?? Int.max) <= 48_000
        }
        if copy.lines.count > 1, !fits(copy) {
            let recent = copy.lines
            var low = 1, high = recent.count - 1
            while low < high {
                let count = (low + high + 1) / 2
                copy.lines = Array(recent.suffix(count))
                if fits(copy) { low = count } else { high = count - 1 }
            }
            copy.lines = Array(recent.suffix(low))
        }
        return copy
    }
}

/// A foreground watch includes its last received revision in routine polls.
/// The initial handshake, wake and explicit retry always ask for a full page.
struct DuoRevisionPoll: Codable, Equatable {
    let sessionID: UUID
    let revision: Int
    var wantsAudio: Bool?

    init?(_ snapshot: DuoSnapshot) {
        guard snapshot.supportsRevisionPoll == true else { return nil }
        sessionID = snapshot.sessionID
        revision = snapshot.revision
    }

    func matches(_ state: DuoSnapshot) -> Bool {
        state.sessionID == sessionID && state.revision == revision
    }
}

/// Attach the watch's current preference to every handshake and heartbeat.
/// A full sync stays compatible with older phones that expect [.hello].
enum DuoGreeting: Codable {
    case hello(wantsAudio: Bool)

    static func encode(_ revision: DuoRevisionPoll?, wantsAudio: Bool) throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        if var revision {
            revision.wantsAudio = wantsAudio
            return try encoder.encode(revision)
        }
        return try encoder.encode([DuoGreeting.hello(wantsAudio: wantsAudio)])
    }

    static func preference(in data: Data) -> Bool? {
        guard data.count < 512,
              let hello = try? PropertyListDecoder().decode([Self].self, from: data),
              hello.count == 1, case .hello(let wantsAudio) = hello[0] else { return nil }
        return wantsAudio
    }
}

/// A direct update and a reply can cross in transit. Never let a late reply
/// restore a closed conversation, even when the watch has just been unlocked.
struct DuoSnapshotCursor {
    private var sessionID: UUID?
    private var revision = -1
    private var retired: [UUID] = []

    mutating func accept(_ value: DuoSnapshot, resuming: Bool) -> Bool {
        if sessionID == value.sessionID {
            guard value.revision > revision || (resuming && value.revision == revision) else { return false }
        } else {
            guard !retired.contains(value.sessionID) else { return false }
            if let sessionID { retired.append(sessionID) }
            if retired.count > 12 { retired.removeFirst() }
            sessionID = value.sessionID
        }
        revision = value.revision
        return true
    }
}

enum DuoPacket: Codable, Equatable {
    case hello
    case start(UUID)
    case audio(UUID, Int, Data)
    case end(UUID, Int)
    case cancel(UUID)
    case snapshot(DuoSnapshot)
    case playback(UUID, UUID, Int, Data)

    // On a bidirectional link the phone already pushes changed captions.
    // Reply-only links, turn changes and recovery still need the full state.
    func needsSnapshot(_ state: DuoSnapshot, canPush: Bool) -> Bool {
        guard case .audio(let id, _, _) = self, canPush else { return true }
        return state.turnID != id || state.speaker != .watch || state.stage != .listening
    }

    var belongsToCapture: Bool {
        switch self {
        case .start, .audio, .end: return true
        default: return false
        }
    }

    // If a round trip takes longer than one mic interval, group only frames
    // already waiting. Never delay the first chunk or reorder end/cancel.
    static func takeNext(from pending: inout [Self]) -> [Self] {
        guard let first = pending.first else { return [] }
        var count = 1
        if case .audio(let turn, let sequence, _) = first {
            while count < min(5, pending.count),
                  case .audio(let nextTurn, let nextSequence, _) = pending[count],
                  nextTurn == turn, nextSequence == sequence + count {
                count += 1
            }
        }
        let messages = Array(pending.prefix(count))
        pending.removeFirst(count)
        return messages
    }
}

/// Provider output can arrive as tiny deltas or a complete 30 s clip. Keep
/// only unsent PCM in memory. Each packet is immutable once handed to WC.
struct DuoPlaybackStream {
    static let packetLimit = 48_000
    static let capacity = 30 * 48_000
    private(set) var sessionID: UUID?
    private(set) var turnID: UUID?
    private var sequence = 0
    private var bytes = Data()
    private var flushing = false
    var isEmpty: Bool { bytes.isEmpty }

    mutating func append(_ pcm: Data, sessionID: UUID, turnID: UUID) -> Bool {
        if self.sessionID != sessionID || self.turnID != turnID {
            self = Self()
            self.sessionID = sessionID
            self.turnID = turnID
        }
        guard pcm.count.isMultiple(of: 2), pcm.count <= Self.capacity - bytes.count else { return false }
        bytes.append(pcm)
        return true
    }

    mutating func flush() { flushing = !bytes.isEmpty }

    mutating func take() -> DuoPacket? {
        // Play the first bytes immediately. Coalesce subsequent small writes
        // for up to 100 ms, or fill a larger batch when the link is busy.
        guard let sessionID, let turnID, !bytes.isEmpty,
              sequence == 0 || flushing || bytes.count >= 4_800 else { return nil }
        let pcm = Data(bytes.prefix(Self.packetLimit))
        if bytes.count == pcm.count {
            discard()
        } else {
            bytes.removeFirst(pcm.count)
            // Data slices can otherwise retain the entire consumed prefix
            // when a long-running stream never quite drains.
            if bytes.startIndex >= Self.capacity { bytes = Data(bytes) }
        }
        defer { sequence += 1 }
        return .playback(sessionID, turnID, sequence, pcm)
    }

    mutating func discard() {
        // A wake or unmute in this turn must not reuse sequence numbers.
        bytes = Data()
        flushing = false
    }
}

/// Only one batch may advance at a time. A lost ACK can cause a single retry
/// of the same sequence numbers, never of a request to open a microphone.
struct DuoOutbox {
    struct Batch {
        let id = UUID()
        let packets: [DuoPacket]
        let retried: Bool
    }

    private var pending: [DuoPacket] = []
    private(set) var inFlight: Batch?
    var playback = DuoPlaybackStream()
    private var lastCaptionTurn: UUID?
    var isEmpty: Bool { pending.isEmpty && inFlight == nil && playback.isEmpty }

    mutating func enqueue(_ packet: DuoPacket) -> Bool {
        if case .snapshot = packet {
            pending.removeAll { if case .snapshot = $0 { return true }; return false }
        }
        // Up to eight seconds of waiting PCM, plus space for the end marker.
        if pending.count >= 32 {
            guard pending.count == 32, case .end = packet else { return false }
        }
        pending.append(packet)
        return true
    }

    mutating func next() -> Batch? {
        guard inFlight == nil else { return nil }
        // First deliver the snapshot identifying this turn. Under continuous
        // load alternate coalesced captions with PCM to avoid starving either.
        if (pending.isEmpty || lastCaptionTurn == playback.turnID), let packet = playback.take() {
            inFlight = Batch(packets: [packet], retried: false)
            lastCaptionTurn = nil
        } else {
            guard !pending.isEmpty else { return nil }
            let packets = DuoPacket.takeNext(from: &pending)
            inFlight = Batch(packets: packets, retried: false)
            if case .snapshot(let state) = packets.first { lastCaptionTurn = state.audioTurnID }
        }
        return inFlight
    }

    mutating func complete(_ id: UUID) -> Batch? {
        guard let current = inFlight, current.id == id else { return nil }
        inFlight = nil
        return current
    }

    mutating func retry(_ id: UUID) -> Batch? {
        guard let current = inFlight, current.id == id, !current.retried else { return nil }
        switch current.packets[0] {
        case .audio, .end, .playback:
            inFlight = Batch(packets: current.packets, retried: true)
            return inFlight
        default: return nil
        }
    }

    mutating func discardPoll() {
        if case .hello = inFlight?.packets.first { inFlight = nil }
        pending.removeAll { if case .hello = $0 { return true }; return false }
    }

    // The phone can push the grant before the direct response to .start.
    // A lost response must not time out a microphone that's already running.
    mutating func acknowledgeGrant(_ state: DuoSnapshot) -> Bool {
        guard case .start(let turn) = inFlight?.packets.first, state.turnID == turn,
              state.speaker == .watch, state.stage == .preparing || state.stage == .listening
        else { return false }
        inFlight = nil
        return true
    }

    mutating func discardAudio() {
        pending.removeAll { $0.belongsToCapture }
        if inFlight?.packets.first?.belongsToCapture == true { inFlight = nil }
    }

    mutating func discardPlayback() {
        playback.discard()
        pending.removeAll { if case .playback = $0 { return true }; return false }
        if case .playback = inFlight?.packets.first { inFlight = nil }
    }

    mutating func clear() {
        pending.removeAll()
        inFlight = nil
        lastCaptionTurn = nil
        playback.discard()
    }
}

/// A delivered message is stronger evidence of recent contact than a single
/// reachability transition. Re-reading the flag alone never extends the grace.
struct DuoContact {
    let grace: Duration
    private var lastContact: ContinuousClock.Instant?
    private(set) var expires: ContinuousClock.Instant?

    init(grace: Duration) { self.grace = grace }

    mutating func update(direct: Bool, received: Bool, capturing: Bool = false,
                         now: ContinuousClock.Instant = .now) -> Bool {
        if received { lastContact = now }
        expires = nil
        if direct { return true }
        // Allow a wrist-down transition to use the in-memory audio queue.
        // Stay below its 8 s capacity and the phone's 9 s missing-packet guard.
        let interval = capturing ? Duration.seconds(6) : grace
        guard let until = lastContact?.advanced(by: interval), now < until else { return false }
        expires = until
        return true
    }
}

#if os(iOS)
enum WatchStatus: Equatable {
    case checking, unsupported, unpaired, notInstalled, waiting, connected
}

/// Reply-only links are possible both on first install and during a handoff.
struct WatchPresence {
    private var contact = DuoContact(grace: .seconds(9))
    var expires: ContinuousClock.Instant? { contact.expires }
    private var wasPaired = false

    mutating func update(activated: Bool, paired: Bool, installed: Bool, reachable: Bool,
                         received: Bool = false, now: ContinuousClock.Instant = .now) -> WatchStatus {
        defer { wasPaired = paired }
        if !activated || (wasPaired && !paired) {
            contact = DuoContact(grace: .seconds(9))
            return activated ? .unpaired : .checking
        }
        // A stale app-install flag must not interrupt a working audio stream.
        if contact.update(direct: reachable, received: received, now: now) { return .connected }
        if !paired { return .unpaired }
        return installed ? .waiting : .notInstalled
    }
}
#endif

/// Live messages only. Never queue a conversation on disk or replay audio after reconnection.
@MainActor
final class DuoLink: NSObject, WCSessionDelegate {
    #if os(iOS)
    var onWatchStatus: (WatchStatus) -> Void = { _ in }
    var onWatchAudioChanged: (Bool) -> Void = { _ in }
    var onPlaybackFailure: () -> Void = {}
    private(set) var watchWantsAudio = false
    private var playbackFlush: Task<Void, Never>?
    private var presence = WatchPresence()
    #else
    var onReachable: (Bool) -> Void = { _ in }
    var onPlayback: (UUID, UUID, Int, Data) -> Void = { _, _, _, _ in }
    private var wantsAudio = false
    var isCapturing: () -> Bool = { false }
    private var contact = DuoContact(grace: .milliseconds(1500))
    #endif
    private var expiry: Task<Void, Never>?
    private var lastRevision: DuoRevisionPoll?
    var onSnapshot: (DuoSnapshot) -> Void = { _ in }
    var onPacket: (DuoPacket) -> Void = { _ in }
    var onFailure: () -> Void = {}
    var replyState: (() -> DuoSnapshot?)?
    private(set) var isReachable = false
    private var session: WCSession?
    private var outbox = DuoOutbox()
    private var timeout: Task<Void, Never>?
    private var deferredRetry: UUID?
    private var missedPoll = false
    private var pushFailed = false

    func activate() {
        guard WCSession.isSupported() else {
            #if os(iOS)
            onWatchStatus(.unsupported)
            #else
            onReachable(false)
            #endif
            return
        }
        let wc = WCSession.default
        session = wc
        wc.delegate = self
        refresh()
        if wc.activationState == .notActivated { wc.activate() }
    }

    private func refresh(received: Bool = false) {
        let active = session?.activationState == .activated
        let direct = active && session?.isReachable == true
        #if os(iOS)
        let previousExpiry = presence.expires
        let status = presence.update(activated: active, paired: active && session?.isPaired == true,
                                     installed: active && session?.isWatchAppInstalled == true,
                                     reachable: direct, received: received)
        let until = presence.expires
        let ready = status == .connected
        #else
        let previousExpiry = contact.expires
        if !active { contact = DuoContact(grace: .milliseconds(1500)) }
        let ready = contact.update(direct: direct, received: active && received, capturing: isCapturing())
        let until = contact.expires
        #endif
        if until != previousExpiry {
            expiry?.cancel()
            if let until {
                expiry = Task { [weak self] in
                    do { try await Task.sleep(until: until, clock: .continuous) } catch { return }
                    self?.refresh()
                }
            }
        }
        #if os(watchOS)
        let changed = isReachable != ready
        #endif
        isReachable = ready
        if !ready { clearOutbox() }
        #if os(iOS)
        onWatchStatus(status)
        #else
        if changed { onReachable(ready) }
        #endif
        if direct && ready && !received { pump() }
    }

    func discardAudio() {
        outbox.discardAudio()
        if outbox.inFlight == nil { timeout?.cancel(); pump() }
    }

    #if os(iOS)
    func updateWatchAudio(_ enabled: Bool) {
        guard enabled != watchWantsAudio else { return }
        watchWantsAudio = enabled
        if !enabled { discardPlayback() }
        onWatchAudioChanged(enabled)
    }

    func sendPlayback(_ data: Data, sessionID: UUID, turnID: UUID) {
        guard !data.isEmpty, watchWantsAudio, isReachable else { return }
        if outbox.playback.turnID != turnID || outbox.playback.sessionID != sessionID {
            discardPlayback()
        }
        guard outbox.playback.append(data, sessionID: sessionID, turnID: turnID) else {
            discardPlayback()
            onPlaybackFailure()
            return
        }
        pump()
        guard !outbox.playback.isEmpty, playbackFlush == nil else { return }
        playbackFlush = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            self?.finishPlayback()
        }
    }

    func finishPlayback() {
        playbackFlush?.cancel()
        playbackFlush = nil
        outbox.playback.flush()
        pump()
    }

    func discardPlayback() {
        playbackFlush?.cancel()
        playbackFlush = nil
        outbox.discardPlayback()
        if outbox.inFlight == nil {
            timeout?.cancel()
            deferredRetry = nil
            pump()
        }
    }
    #else
    func setWantsAudio(_ enabled: Bool) {
        guard enabled != wantsAudio else { return }
        wantsAudio = enabled
        if isReachable { requestUpdate(force: true) }
    }
    #endif

    func send(_ packet: DuoPacket) {
        guard let session else { return }
        if !isReachable || !session.isReachable { refresh() }
        guard isReachable else { return }
        // The iPhone can still answer the next incoming request. Do not queue
        // old snapshots for a watch that's no longer directly reachable.
        if case .snapshot = packet, !session.isReachable { return }
        if case .start = packet {
            outbox.discardPoll()
            if outbox.inFlight == nil { timeout?.cancel() }
        }
        guard outbox.enqueue(packet) else { failed(); return }
        pump()
    }

    func requestUpdate(force: Bool = false) {
        if force {
            lastRevision = nil
            outbox.discardPoll()
            if outbox.inFlight == nil { timeout?.cancel() }
        }
        if session == nil || session?.activationState == .notActivated { activate() }
        else { refresh() }
        guard isReachable, session?.isReachable == true else { return }
        #if os(iOS)
        if let state = replyState?() { send(.snapshot(state.wireValue)) }
        #else
        guard outbox.isEmpty else { return }
        send(.hello)
        #endif
    }

    private func clearOutbox() {
        timeout?.cancel()
        timeout = nil
        deferredRetry = nil
        #if os(iOS)
        playbackFlush?.cancel()
        playbackFlush = nil
        watchWantsAudio = false
        #endif
        outbox.clear()
        lastRevision = nil
        missedPoll = false
        pushFailed = false
    }

    private func failed() {
        clearOutbox()
        refresh()
        onFailure()
    }

    private func pump() {
        guard isReachable, session?.isReachable == true else { return }
        if let id = deferredRetry {
            deferredRetry = nil
            if outbox.inFlight?.id == id { transmit(id); return }
        }
        guard let batch = outbox.next() else { return }
        transmit(batch.id)
    }

    private func transmit(_ id: UUID) {
        guard let batch = outbox.inFlight, batch.id == id else { return }
        guard let session, isReachable, session.isReachable else { deliveryFailed(id); return }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let encoded: Data?
        if case .hello = batch.packets.first {
            #if os(watchOS)
            encoded = try? DuoGreeting.encode(lastRevision, wantsAudio: wantsAudio)
            #else
            encoded = try? encoder.encode(batch.packets)
            #endif
        } else {
            encoded = try? encoder.encode(batch.packets)
        }
        guard let data = encoded, data.count <= 52_000 else {
            deliveryFailed(id, retry: false)
            return
        }
        // The OS reply timeout can exceed a whole speaking turn.
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            self?.deliveryFailed(id)
        }
        session.sendMessageData(data, replyHandler: { [weak self] response in
            Task { @MainActor in
                guard let self, self.outbox.inFlight?.id == id else { return }
                var snapshot: DuoSnapshot?
                if response != Data([1]) {
                    snapshot = try? PropertyListDecoder().decode(DuoSnapshot.self, from: response)
                    guard snapshot != nil else { self.deliveryFailed(id, retry: false); return }
                }
                guard let completed = self.outbox.complete(id) else { return }
                self.timeout?.cancel()
                self.missedPoll = false
                if case .snapshot = completed.packets.first { self.pushFailed = false }
                self.refresh(received: true)
                if self.isReachable, let snapshot {
                    self.lastRevision = DuoRevisionPoll(snapshot)
                    self.onSnapshot(snapshot)
                }
                self.pump()
            }
        }, errorHandler: { [weak self] _ in
            Task { @MainActor in self?.deliveryFailed(id) }
        })
    }

    private func deliveryFailed(_ id: UUID, retry: Bool = true) {
        guard outbox.inFlight?.id == id else { return }
        timeout?.cancel()
        refresh()
        guard isReachable else { return } // refresh already discarded this turn
        if retry, let nextID = outbox.retry(id)?.id {
            // During the short grace, keep the same in-flight audio batch and
            // order. Expiry and cancellation invalidate it before reconnect.
            timeout = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
                guard let self, self.outbox.inFlight?.id == nextID else { return }
                self.deferredRetry = nextID
                self.refresh()
            }
            return
        }
        guard let first = outbox.complete(id)?.packets.first else { return }
        switch first {
        case .snapshot:
            // A lost caption push must not abort speech flowing the other way.
            // Piggyback the latest state on replies until a push succeeds.
            pushFailed = true
        case .playback:
            #if os(iOS)
            // Never let a lost audio ACK cancel the microphone or captions.
            discardPlayback()
            onPlaybackFailure()
            #endif
        case .hello:
            // If the peer was downgraded or restarted, fall back to a full hello.
            lastRevision = nil
            if missedPoll && outbox.isEmpty { failed(); return }
            missedPoll = true
        default:
            failed()
            return
        }
        pump()
    }

    nonisolated func session(_ session: WCSession, didReceiveMessageData data: Data,
                             replyHandler: @escaping (Data) -> Void) {
        guard data.count <= 52_000 else { replyHandler(Data([0])); return }
        let decoder = PropertyListDecoder()
        let poll = data.count < 512 ? try? decoder.decode(DuoRevisionPoll.self, from: data) : nil
        #if os(iOS)
        let preference = poll?.wantsAudio ?? DuoGreeting.preference(in: data)
        #endif
        guard let packets = poll == nil ? try? decoder.decode([DuoPacket].self, from: data) : [.hello],
              (1...5).contains(packets.count)
        else { replyHandler(Data([0])); return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { replyHandler(Data([0])); return }
            self.refresh(received: true)
            guard self.isReachable else { replyHandler(Data([0])); return }
            self.missedPoll = false
            defer { self.pump() }
            #if os(iOS)
            if case .hello = packets.first { self.updateWatchAudio(preference ?? false) }
            #endif
            for packet in packets {
                if case .snapshot(let state) = packet {
                    if self.outbox.acknowledgeGrant(state) { self.timeout?.cancel() }
                    self.lastRevision = DuoRevisionPoll(state)
                    self.onSnapshot(state)
                } else if case .playback(let sessionID, let turnID, let sequence, let pcm) = packet {
                    #if os(watchOS)
                    // Pass muted packets through the same sequence cursor so
                    // a lost ACK cannot make one audible after unmuting.
                    if sequence >= 0, !pcm.isEmpty, pcm.count.isMultiple(of: 2),
                       pcm.count <= DuoPlaybackStream.packetLimit {
                        self.onPlayback(sessionID, turnID, sequence, pcm)
                    }
                    #endif
                } else { self.onPacket(packet) }
            }
            if let state = self.replyState?(), poll?.matches(state) != true,
               packets[0].needsSnapshot(state, canPush: self.session?.isReachable == true && !self.pushFailed),
               let data = try? PropertyListEncoder().encode(state.wireValue), data.count < 52_000 {
                replyHandler(data)
            } else {
                replyHandler(Data([1]))
            }
        }
    }

    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState,
                             error: Error?) {
        Task { @MainActor [weak self] in self?.refresh() }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        Task { @MainActor [weak self] in self?.refresh() }
    }

    #if os(iOS)
    private func detachWatch() {
        expiry?.cancel()
        presence = WatchPresence()
        isReachable = false
        clearOutbox()
        onWatchStatus(.checking)
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {
        DispatchQueue.main.async { [weak self] in self?.detachWatch() }
    }
    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        DispatchQueue.main.async { [weak self] in self?.detachWatch(); self?.activate() }
    }
    nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
        Task { @MainActor [weak self] in self?.refresh() }
    }
    #endif
}
