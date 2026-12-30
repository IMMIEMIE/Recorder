import Foundation

// Simulated transport and output adapter around the same iOS engine used in the app.
private final class ReplaySocket: LiveTranslationSession {
    var queuedAudioBytes = 0
    var onReady: (() -> Void)?
    var onEvent: ((LiveTranslationSessionEvent) -> Void)?
    var onEnd: ((String?) -> Void)?
    var closed = false
    var sent = 0
    var ready = false
    var silent = false

    func start(configuration: LiveTranslateConfiguration, key: String, sessionID: String) throws {}
    func updateLanguage(_ configuration: LiveTranslateConfiguration, completion: @escaping (Bool) -> Void) -> Bool { false }
    func append(_ pcm: Data) -> Bool {
        sent += pcm.count
        silent = pcm.allSatisfy { $0 == 0 }
        return true
    }
    func finish() {}
    func cancel() { closed = true }
}

private struct Plan: Decodable {
    struct Turn: Decodable {
        let start: Int
        let end: Int
        let draft: Bool?
        let words: [String]
        let clip: Int
        let receiver: Int
        let missingEnd: Bool?
    }
    struct Event: Decodable {
        let ms: Int64
        let op: String
        let id: Int
        let lane: Int
        init(from decoder: Decoder) throws {
            var fields = try decoder.unkeyedContainer()
            ms = try fields.decode(Int64.self)
            op = try fields.decode(String.self)
            id = try fields.decode(Int.self)
            lane = fields.isAtEnd ? 0 : try fields.decode(Int.self)
        }
    }
    let name: String
    let voice: Bool
    let turns: [Turn]
    let events: [Event]
}

@MainActor
private final class Replay {
    var now: Int64 = 0
    var sockets: [ReplaySocket] = []
    lazy var engine = TranslationEngine(monitorNetwork: false, uptime: { [unowned self] in now }) {
        [unowned self] _ in
        let socket = ReplaySocket()
        sockets.append(socket)
        return socket
    }
    var trace = [[Any]]()
    var nextFrame: Int64 = 100
    var finishes: [(Int64, Int)] = []
    var hang = false
    var peak: Any = NSNull()
    var draftID: String?
    var recoveryBytes: Int?

    func log(_ event: String, _ id: Int = 0) { trace.append([now, event, id]) }

    func advance(to deadline: Int64) {
        while now <= deadline {
            now = min(deadline, nextFrame, finishes.first?.0 ?? deadline)
            if now == nextFrame {
                nextFrame += 100
                engine.append(Data(repeating: 7, count: 3200))
                if let bytes = recoveryBytes, sockets[0].sent > bytes {
                    log("resumed", Int(now))
                    recoveryBytes = nil
                }
            }
            if let (at, id) = finishes.first, at == now {
                finishes.removeFirst()
                log("finish", id)
                #if FRESH_DIALOGUE
                engine.dialoguePlaybackEnded()
                #endif
            }
            engine.tick()
            for socket in sockets where !socket.ready && !socket.closed {
                socket.ready = true
                socket.onReady?()
            }
            if now == deadline { return }
        }
    }

    func run(_ plan: Plan) -> [String: Any] {
        engine.onPCM = { [unowned self] pcm in
            let id = Int(Int8(bitPattern: pcm[0]))
            if hang {
                hang = false
                log("start", id)
                return
            }
            // An older engine can hand the device several clips at once.
            let start = finishes.last?.0 ?? now
            trace.append([start, "start", id])
            finishes.append((start + Int64(pcm.count / 48), id))
        }
        engine.onStopPlayback = { [unowned self] in
            for (_, id) in finishes { log("interrupt", id) }
            finishes.removeAll()
        }
        var config = LiveTranslateConfiguration()
        config.audioOutput = plan.voice
        engine.start(configuration: config, key: "mock", dialogue: ("zh", "en"))
        advance(to: 0)
        for event in plan.events {
            advance(to: event.ms)
            let active = sockets.filter { !$0.closed }
            let n = event.id
            switch event.op {
            case "slow": active.forEach { $0.queuedAudioBytes = 64000 }
            case "recover":
                active.forEach { $0.queuedAudioBytes = 0 }
                recoveryBytes = active[0].sent
            case "checkUplink":
                if recoveryBytes != nil || active.count != 2 || active.contains(where: { $0.sent >= Int(now) * 32 }) {
                    log("uplinkFailed")
                }
            case "disconnect": active.forEach { $0.onEnd?("mock") }
            case "checkReconnect":
                if sockets.count < 4 || active.count != 2 || engine.state != .recording { log("reconnectFailed") }
            case "hang": hang = true
            case "speaker", "headphones":
                if active.contains(where: { $0.silent }) { log("silent", n) }
            case "checkDraft", "checkFinal":
                guard engine.rows.count == 2, let row = engine.rows.first, !row.source.isEmpty else {
                    log("lostRow", n)
                    continue
                }
                if event.op == "checkDraft" {
                    draftID = row.id
                    if row.translationDone || row.sourceDone { log("falseFinal", n) }
                    #if FRESH_DIALOGUE
                    if !row.dialogueSettled { log("waiting", n) }
                    #else
                    log("waiting", n)
                    #endif
                } else if !row.translationDone || row.id != draftID { log("lateFinalFailed", n) }
            case "text", "final", "clip":
                let lane = event.lane
                let socket = active[lane]
                let turn = plan.turns[n - 1]
                let key = "\(lane)-\(n)"
                if event.op == "clip" {
                    let tag = lane == turn.receiver ? n : -n
                    log("audio", tag)
                    let data = Data(repeating: UInt8(truncatingIfNeeded: tag), count: turn.clip * 48)
                    socket.onEvent?(.replayClip(segmentID: key, pcm: data))
                } else {
                    let final = event.op == "final" || turn.draft != true
                    socket.onEvent?(.update(.init(segmentID: key, startSample: turn.start * 16,
                        endSample: (turn.missingEnd == true ? turn.start : turn.end) * 16,
                        source: turn.words[0], translation: turn.words[lane + 1], revision: final ? 2 : 1,
                        sourceDone: final, translationDone: final, committed: final)))
                    if lane == 0 { log(final ? "final" : "draft", n) }
                }
            default: preconditionFailure("invalid fixture operation")
            }
            #if FRESH_DIALOGUE
            peak = max(peak as? Int ?? 0, engine.pendingDialogueSpeechCount)
            #endif
        }
        advance(to: now + 35000)
        let count = engine.rows.filter { $0.marker.isEmpty }.count
        if count != plan.turns.count { log("rowCount", count) }
        engine.stop()
        return ["name": plan.name, "events": trace, "peak": peak]
    }
}

@main struct AcceptanceReplay {
    @MainActor static func main() throws {
        struct Request: Decodable { let cases: [Plan] }
        let input = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
        let plans = try JSONDecoder().decode(Request.self, from: input).cases
        let output = plans.map { Replay().run($0) }
        try JSONSerialization.data(withJSONObject: output).write(to: URL(fileURLWithPath: CommandLine.arguments[2]))
    }
}
