import XCTest
@testable import Shengjian

final class DuoLinkTests: XCTestCase {
    func testWatchRequestsModelAudioOnHandshakeAndEveryPoll() throws {
        let decoder = PropertyListDecoder()
        for enabled in [false, true] {
            let hello = try DuoGreeting.encode(nil, wantsAudio: enabled)
            XCTAssertEqual(try decoder.decode([DuoPacket].self, from: hello), [.hello])
            XCTAssertEqual(DuoGreeting.preference(in: hello), enabled)
            let page = DuoSnapshot(revision: 12, stage: .ready).wireValue
            let request = try DuoGreeting.encode(DuoRevisionPoll(page), wantsAudio: enabled)
            XCTAssertLessThan(request.count, 512)
            let poll = try decoder.decode(DuoRevisionPoll.self, from: request)
            XCTAssertEqual(poll.wantsAudio, enabled)
            XCTAssertTrue(poll.matches(page))
        }
        let oldHello = try PropertyListEncoder().encode([DuoPacket.hello])
        XCTAssertNil(DuoGreeting.preference(in: oldHello))
    }

    @MainActor
    func testWatchAudioChangesOnlyOnActualPreferenceChange() {
        let link = DuoLink()
        var changes: [Bool] = []
        link.onWatchAudioChanged = { changes.append($0) }
        XCTAssertFalse(link.watchWantsAudio)
        link.updateWatchAudio(true)
        link.updateWatchAudio(true)
        XCTAssertTrue(link.watchWantsAudio)
        link.updateWatchAudio(false)
        link.updateWatchAudio(false)
        XCTAssertFalse(link.watchWantsAudio)
        XCTAssertEqual(changes, [true, false])
    }

    func testProviderAudioBatchesTinyDeltasAndFlushesTheTail() {
        let session = UUID(), turn = UUID()
        var stream = DuoPlaybackStream()
        let pcm = Data([1, 2])
        XCTAssertTrue(stream.append(pcm, sessionID: session, turnID: turn))
        XCTAssertEqual(stream.take(), .playback(session, turn, 0, pcm))
        XCTAssertTrue(stream.append(pcm, sessionID: session, turnID: turn))
        XCTAssertNil(stream.take())
        let rest = Data(repeating: 3, count: 4_798)
        XCTAssertTrue(stream.append(rest, sessionID: session, turnID: turn))
        XCTAssertEqual(stream.take(), .playback(session, turn, 1, pcm + rest))
        XCTAssertTrue(stream.append(pcm, sessionID: session, turnID: turn))
        stream.flush()
        XCTAssertEqual(stream.take(), .playback(session, turn, 2, pcm))
        XCTAssertTrue(stream.isEmpty)
        XCTAssertNil(stream.take())
    }

    func testProviderAudioHasBoundedLosslessPacketsForWholeClips() throws {
        let session = UUID(), turn = UUID()
        var stream = DuoPlaybackStream()
        let pcm = Data((0..<DuoPlaybackStream.capacity).map { UInt8(truncatingIfNeeded: $0) })
        XCTAssertFalse(stream.append(Data([1]), sessionID: session, turnID: turn))
        XCTAssertTrue(stream.append(pcm, sessionID: session, turnID: turn))
        XCTAssertFalse(stream.append(Data([2, 0]), sessionID: session, turnID: turn))
        stream.flush()
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        var result = Data()
        var count = 0
        while let packet = stream.take() {
            let wire = try encoder.encode([packet])
            XCTAssertLessThanOrEqual(wire.count, 52_000)
            let decoded = try PropertyListDecoder().decode([DuoPacket].self, from: wire)
            guard case .playback(let receivedSession, let receivedTurn, let i, let bytes) = decoded.first
            else { return XCTFail("Expected PCM") }
            XCTAssertEqual(session, receivedSession)
            XCTAssertEqual(turn, receivedTurn)
            XCTAssertEqual(i, count)
            result.append(bytes)
            count += 1
        }
        XCTAssertEqual(result, pcm)
    }

    func testProviderAudioPrioritizesTurnGrantAndAlternatesWithBusyCaptions() throws {
        var queue = DuoOutbox()
        let session = UUID(), turn = UUID()
        var page = DuoSnapshot(sessionID: session, stage: .listening, speaker: .phone, turnID: turn,
                               serviceName: "Seed", providerAudio: true, audioTurnID: turn)
        let pcm = Data(repeating: 1, count: DuoPlaybackStream.packetLimit)
        func pop() throws -> DuoPacket {
            let batch = try XCTUnwrap(queue.next())
            XCTAssertNotNil(queue.complete(batch.id))
            return try XCTUnwrap(batch.packets.first)
        }
        XCTAssertTrue(queue.playback.append(pcm + pcm, sessionID: session, turnID: turn))
        XCTAssertTrue(queue.enqueue(.snapshot(page.wireValue)))
        XCTAssertEqual(try pop(), .snapshot(page.wireValue))
        page.revision += 1
        XCTAssertTrue(queue.enqueue(.snapshot(page.wireValue)))
        XCTAssertEqual(try pop(), .playback(session, turn, 0, pcm))
        page.revision += 1
        page.stage = .ready
        page.speaker = nil
        page.turnID = nil
        XCTAssertTrue(queue.enqueue(.snapshot(page.wireValue)))
        XCTAssertEqual(try pop(), .snapshot(page.wireValue))
        XCTAssertEqual(try pop(), .playback(session, turn, 1, pcm))
        XCTAssertTrue(queue.isEmpty)
    }

    func testAudioRetryRetainsSequenceAndMuteDoesNotDiscardCaptions() throws {
        var queue = DuoOutbox()
        let session = UUID(), turn = UUID(), nextTurn = UUID()
        let pcm = Data(repeating: 2, count: 4_800)
        let page = DuoSnapshot(sessionID: session, stage: .ready, audioTurnID: turn)
        XCTAssertTrue(queue.playback.append(pcm, sessionID: session, turnID: turn))
        let sent = try XCTUnwrap(queue.next())
        let retry = try XCTUnwrap(queue.retry(sent.id))
        XCTAssertEqual(retry.packets, sent.packets)
        XCTAssertNil(queue.retry(retry.id))
        XCTAssertTrue(queue.playback.append(pcm, sessionID: session, turnID: turn))
        XCTAssertTrue(queue.enqueue(.snapshot(page)))
        queue.discardPlayback()
        XCTAssertNil(queue.complete(retry.id))
        let caption = try XCTUnwrap(queue.next())
        XCTAssertEqual(queue.complete(caption.id)?.packets, [.snapshot(page)])
        XCTAssertTrue(queue.isEmpty)
        XCTAssertTrue(queue.playback.append(pcm, sessionID: session, turnID: turn))
        XCTAssertEqual(queue.next()?.packets, [.playback(session, turn, 1, pcm)])
        XCTAssertTrue(queue.enqueue(.snapshot(page)))
        XCTAssertTrue(queue.playback.append(pcm, sessionID: session, turnID: turn))
        queue.clear()
        XCTAssertTrue(queue.isEmpty)
        XCTAssertTrue(queue.playback.append(pcm, sessionID: session, turnID: turn))
        XCTAssertEqual(queue.next()?.packets, [.playback(session, turn, 2, pcm)])
        queue.discardPlayback()
        XCTAssertTrue(queue.playback.append(pcm, sessionID: session, turnID: nextTurn))
        XCTAssertEqual(queue.next()?.packets, [.playback(session, nextTurn, 0, pcm)])
    }

    func testVeryLongDraftKeepsItsNewestWordsOnWatch() {
        let text = String(repeating: "we are still speaking ", count: 70) + "near the station"
        let draft = DuoLine(id: UUID(), speaker: .phone, original: text, translation: "", final: false)
        let state = DuoSnapshot(stage: .listening, speaker: .phone, lines: [draft])
        let visible = state.wireValue.lines[0].original
        XCTAssertTrue(visible.hasSuffix("near the station"))
        XCTAssertLessThanOrEqual(visible.count, 900)
        XCTAssertEqual(state.lines[0].original, text)
    }

    func testPushedGrantReleasesOnlyTheMatchingStartAndNeverDiscardsAudio() throws {
        let turn = UUID()
        var queue = DuoOutbox()
        XCTAssertTrue(queue.enqueue(.start(turn)))
        let start = try XCTUnwrap(queue.next())
        let frame = DuoPacket.audio(turn, 0, Data([1, 0]))
        XCTAssertTrue(queue.enqueue(frame))
        var grant = DuoSnapshot(stage: .listening, speaker: .watch, turnID: UUID())
        XCTAssertFalse(queue.acknowledgeGrant(grant))
        grant.turnID = turn
        grant.speaker = .phone
        XCTAssertFalse(queue.acknowledgeGrant(grant))
        grant.speaker = .watch
        XCTAssertTrue(queue.acknowledgeGrant(grant))
        XCTAssertNil(queue.complete(start.id))
        let audio = try XCTUnwrap(queue.next())
        XCTAssertFalse(queue.acknowledgeGrant(grant))
        XCTAssertEqual(queue.complete(audio.id)?.packets, [frame])
    }

    func testOneOrderedBatchRetriesOnceBeforeEndAndIgnoresLateReplies() throws {
        let turn = UUID()
        var queue = DuoOutbox()
        let audio = (0..<7).map { DuoPacket.audio(turn, $0, Data([UInt8($0), 0])) }
        for packet in audio + [.end(turn, audio.count)] { XCTAssertTrue(queue.enqueue(packet)) }
        let first = try XCTUnwrap(queue.next())
        XCTAssertEqual(first.packets, Array(audio.prefix(5)))
        XCTAssertNil(queue.next())
        let retry = try XCTUnwrap(queue.retry(first.id))
        XCTAssertEqual(retry.packets, first.packets)
        XCTAssertNotEqual(retry.id, first.id)
        XCTAssertNil(queue.complete(first.id))
        XCTAssertNil(queue.retry(retry.id))
        XCTAssertNil(queue.next())
        XCTAssertNotNil(queue.complete(retry.id))
        let rest = try XCTUnwrap(queue.next())
        XCTAssertEqual(rest.packets, Array(audio.suffix(2)))
        XCTAssertNil(queue.next())
        XCTAssertNotNil(queue.complete(rest.id))
        let end = try XCTUnwrap(queue.next())
        XCTAssertEqual(end.packets, [.end(turn, audio.count)])
        XCTAssertNotNil(queue.complete(end.id))
        XCTAssertTrue(queue.isEmpty)
    }

    func testCancellationInvalidatesPendingRetryAndCannotRestartCapture() throws {
        let turn = UUID(), next = UUID()
        var queue = DuoOutbox()
        XCTAssertTrue(queue.enqueue(.start(turn)))
        let start = try XCTUnwrap(queue.next())
        XCTAssertNil(queue.retry(start.id))
        XCTAssertNotNil(queue.complete(start.id))
        XCTAssertTrue(queue.enqueue(.audio(turn, 0, Data([0, 0]))))
        let first = try XCTUnwrap(queue.next())
        let retry = try XCTUnwrap(queue.retry(first.id))
        XCTAssertTrue(queue.enqueue(.audio(turn, 1, Data([0, 0]))))
        XCTAssertTrue(queue.enqueue(.end(turn, 2)))
        queue.discardAudio()
        XCTAssertTrue(queue.isEmpty)
        XCTAssertTrue(queue.enqueue(.cancel(turn)))
        XCTAssertTrue(queue.enqueue(.start(next)))
        let cancellation = try XCTUnwrap(queue.next())
        XCTAssertEqual(cancellation.packets, [.cancel(turn)])
        XCTAssertNil(queue.complete(retry.id))
        XCTAssertNil(queue.retry(first.id))
        XCTAssertNotNil(queue.complete(cancellation.id))
        XCTAssertEqual(queue.next()?.packets, [.start(next)])
    }

    func testBacklogIsBoundedAndReservesEndMarker() {
        var queue = DuoOutbox()
        let turn = UUID()
        for i in 0..<32 { XCTAssertTrue(queue.enqueue(.audio(turn, i, Data([0, 0])))) }
        XCTAssertFalse(queue.enqueue(.audio(turn, 32, Data([0, 0]))))
        XCTAssertTrue(queue.enqueue(.end(turn, 32)))
        XCTAssertFalse(queue.enqueue(.end(turn, 32)))
    }

    func testOnlyLiveAudioWithWorkingDirectPushUsesShortACK() {
        let turn = UUID()
        let frame = DuoPacket.audio(turn, 0, Data([0, 0]))
        var value = DuoSnapshot(stage: .listening, speaker: .watch, turnID: turn)
        XCTAssertFalse(frame.needsSnapshot(value, canPush: true))
        XCTAssertTrue(frame.needsSnapshot(value, canPush: false))
        XCTAssertTrue(DuoPacket.hello.needsSnapshot(value, canPush: true))
        XCTAssertTrue(DuoPacket.end(turn, 1).needsSnapshot(value, canPush: true))
        value.turnID = UUID()
        XCTAssertTrue(frame.needsSnapshot(value, canPush: true))
        value.turnID = turn
        value.stage = .processing
        XCTAssertTrue(frame.needsSnapshot(value, canPush: true))
    }

    func testCancelledDraftDoesNotReadOldHistoryAloud() {
        let old = DuoLine(id: UUID(), speaker: .phone, original: "Hello", translation: "你好", final: true)
        let draft = DuoLine(id: UUID(), speaker: .phone, original: "So", translation: "", final: false)
        var prior = DuoSnapshot(stage: .listening, speaker: .phone, turnID: UUID())
        prior.lines = [old, draft]
        let ready = DuoSnapshot(sessionID: prior.sessionID, stage: .ready, lines: [old])
        XCTAssertTrue(ready.incomingTranslations(after: prior).isEmpty)
    }

    func testCoalescedSnapshotsCarryRecentSentencesAndFailuresAcrossTurns() throws {
        var queue = DuoOutbox()
        var value = DuoSnapshot(stage: .ready)
        let turn = UUID()
        for index in 1...40 {
            value.revision += 1
            value.lines.append(DuoLine(id: UUID(), speaker: .phone, original: "Sentence \(index)",
                                       translation: index == 39 ? "" : "第\(index)句", final: true,
                                       failed: index == 39 ? true : nil, turnID: index < 35 ? nil : turn))
            XCTAssertTrue(queue.enqueue(.snapshot(value.wireValue)))
        }
        let latest = try XCTUnwrap(queue.next())
        let bytes = try PropertyListEncoder().encode(latest.packets)
        let packet = try PropertyListDecoder().decode([DuoPacket].self, from: bytes)
        guard case .snapshot(let sent) = packet.first else { return XCTFail("Expected a snapshot") }
        XCTAssertEqual(sent.revision, 40)
        XCTAssertEqual(sent.lines, Array(value.lines.suffix(32)))
        XCTAssertNotNil(queue.complete(latest.id))
        XCTAssertTrue(queue.isEmpty)
    }

    func testHeartbeatSurvivesTransientDirectDropButNotExpiryOrCompanionChange() {
        let t = ContinuousClock.now
        var presence = WatchPresence()
        XCTAssertEqual(presence.update(activated: true, paired: true, installed: true, reachable: true,
                                       received: true, now: t), .connected)
        XCTAssertNil(presence.expires)
        XCTAssertEqual(presence.update(activated: true, paired: true, installed: true, reachable: false,
                                       now: t.advanced(by: .seconds(2))), .connected)
        XCTAssertEqual(presence.expires, t.advanced(by: .seconds(9)))
        XCTAssertEqual(presence.update(activated: true, paired: true, installed: true, reachable: false,
                                       received: true, now: t.advanced(by: .seconds(6))), .connected)
        XCTAssertEqual(presence.expires, t.advanced(by: .seconds(15)))
        XCTAssertEqual(presence.update(activated: true, paired: true, installed: true, reachable: false,
                                       now: t.advanced(by: .seconds(15))), .waiting)
        XCTAssertEqual(presence.update(activated: true, paired: true, installed: true, reachable: false,
                                       received: true, now: t.advanced(by: .seconds(16))), .connected)
        XCTAssertEqual(presence.update(activated: false, paired: true, installed: true, reachable: false,
                                       now: t.advanced(by: .seconds(17))), .checking)
        XCTAssertEqual(presence.update(activated: true, paired: true, installed: true, reachable: false,
                                       now: t.advanced(by: .seconds(18))), .waiting)
    }

    func testLiveTrafficBridgesStaleInstallFlagButNeverAnUnpair() {
        var watch = WatchPresence()
        XCTAssertEqual(watch.update(activated: true, paired: true, installed: true, reachable: true,
                                    received: true), .connected)
        XCTAssertEqual(watch.update(activated: true, paired: true, installed: false, reachable: false), .connected)
        XCTAssertEqual(watch.update(activated: true, paired: true, installed: false, reachable: false,
                                    received: true), .connected)
        XCTAssertEqual(watch.update(activated: true, paired: false, installed: false, reachable: false,
                                    received: true), .unpaired)
    }

    func testWatchGraceRequiresActualTrafficAndExpiresWithoutContact() {
        let start = ContinuousClock.now
        var contact = DuoContact(grace: .milliseconds(1500))
        XCTAssertTrue(contact.update(direct: true, received: false, now: start))
        XCTAssertFalse(contact.update(direct: false, received: false, now: start))
        XCTAssertTrue(contact.update(direct: false, received: true, now: start))
        XCTAssertTrue(contact.update(direct: false, received: false, now: start.advanced(by: .seconds(1))))
        XCTAssertFalse(contact.update(direct: false, received: false, now: start.advanced(by: .milliseconds(1500))))
        XCTAssertNil(contact.expires)
        XCTAssertTrue(contact.update(direct: true, received: false, now: start.advanced(by: .seconds(2))))
    }

    func testWristDownGraceOnlyExtendsAnExistingCaptureAndCannotRenewItself() {
        let start = ContinuousClock.now
        var contact = DuoContact(grace: .milliseconds(1500))
        XCTAssertFalse(contact.update(direct: false, received: false, capturing: true, now: start))
        XCTAssertTrue(contact.update(direct: true, received: true, now: start))
        XCTAssertTrue(contact.update(direct: false, received: false, capturing: true,
                                     now: start.advanced(by: .seconds(3))))
        XCTAssertEqual(contact.expires, start.advanced(by: .seconds(6)))
        XCTAssertFalse(contact.update(direct: false, received: false, capturing: true,
                                      now: start.advanced(by: .seconds(6))))
        XCTAssertNil(contact.expires)
    }

    func testSmallPollOnlySuppressesUnchangedSnapshotsFromSameSession() throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        var state = DuoSnapshot(revision: 9, stage: .listening)
        state.lines = (0..<32).map { i in
            DuoLine(id: UUID(), speaker: .phone, original: "The next sentence is number \(i)",
                    translation: "第\(i)句", final: true)
        }
        XCTAssertNil(DuoRevisionPoll(state), "The prior build has no support flag")
        let poll = try XCTUnwrap(DuoRevisionPoll(state.wireValue))
        let payload = try encoder.encode(poll)
        XCTAssertLessThan(payload.count, 512)
        XCTAssertLessThan(payload.count * 10, try encoder.encode(state.wireValue).count)
        let request = try PropertyListDecoder().decode(DuoRevisionPoll.self, from: payload)
        XCTAssertTrue(request.matches(state))
        state.revision += 1
        XCTAssertFalse(request.matches(state))
        XCTAssertFalse(request.matches(DuoSnapshot(revision: 9, stage: .ready)))
        XCTAssertThrowsError(try PropertyListDecoder().decode(DuoRevisionPoll.self, from: encoder.encode([DuoPacket.hello])))
    }

    func testForcedSyncDiscardsOnlyStalePollAndRespectsActiveCapture() throws {
        var outbox = DuoOutbox()
        let turn = UUID()
        XCTAssertTrue(outbox.enqueue(.hello))
        let stale = try XCTUnwrap(outbox.next())
        XCTAssertTrue(outbox.enqueue(.start(turn)))
        outbox.discardPoll()
        XCTAssertNil(outbox.complete(stale.id))
        let start = try XCTUnwrap(outbox.next())
        XCTAssertTrue(outbox.enqueue(.hello))
        outbox.discardPoll()
        XCTAssertEqual(outbox.complete(start.id)?.packets, [.start(turn)])
        XCTAssertTrue(outbox.isEmpty)
    }
}
