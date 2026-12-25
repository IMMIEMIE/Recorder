import XCTest
import Security
import SwiftUI
@testable import Shengjian

@MainActor
final class RecorderFlowTests: XCTestCase {
    private func waitUntil(_ predicate: () -> Bool) async throws {
        let end = ContinuousClock.now.advanced(by: .seconds(3))
        while !predicate() {
            guard .now < end else { throw AIError.message("Timed out starting the recording") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func testPairedTurnReadsTheCurrentServiceAndItsOwnKey() async throws {
        let name = UUID().uuidString.lowercased()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        let seedURL = "wss://\(name).invalid/seed"
        let qwenURL = "wss://\(name).invalid/qwen"
        defer {
            for url in [seedURL, qwenURL] {
                let query = [kSecClass as String: kSecClassGenericPassword,
                             kSecAttrService as String: Bundle.main.bundleIdentifier!,
                             kSecAttrAccount as String: "livetranslate:" + url] as [String: Any]
                SecItemDelete(query as CFDictionary)
            }
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: directory)
        }
        var sessions = [FakeLiveSession]()
        let engine = TranslationEngine(monitorNetwork: false, factory: { profile in
            let session = FakeLiveSession()
            session.checkCredential = { key in
                XCTAssertEqual(key, profile.isVolcAst ? "seed-test" : "qwen-test")
            }
            sessions.append(session)
            return session
        })
        let model = RecorderModel(defaults: defaults, store: SessionStore(directory: directory), engine: engine)
        var config = LiveTranslateConfiguration(endpoint: qwenURL)
        try model.apply(config, key: "qwen-test")
        config.catalog.use(.seedLiveInterpret(endpoint: seedURL, resourceID: "test-resource", sourceLanguage: "de"))
        try model.apply(config, key: "seed-test")
        model.navigate(.dialogue)
        model.selectDialogueMode(.watch)
        let talk = model.watchTalk
        talk.connection(true)
        XCTAssertFalse(talk.offline)
        talk.begin(watch: "zh", phone: "en")
        XCTAssertEqual(talk.state.serviceName, model.config.profile.name)
        XCTAssertTrue(sessions.isEmpty)
        talk.receive(.start(UUID()))
        XCTAssertEqual(sessions.count, 1)
        XCTAssertEqual(sessions.last?.config?.endpoint, seedURL)
        XCTAssertEqual(sessions.last?.config?.profile.sourceLanguage, "zh")
        XCTAssertEqual(sessions.last?.config?.profile.modelID, "test-resource")
        XCTAssertEqual(sessions.last?.config?.language, "en")
        XCTAssertEqual(model.config.profile.sourceLanguage, "de")
        XCTAssertEqual(model.config.language, "zh")
        XCTAssertThrowsError(try model.apply(LiveTranslateConfiguration()))
        talk.close()
        XCTAssertTrue(try XCTUnwrap(sessions.last).cancelled)
        model.change { $0.catalog.select(id: LiveServiceProfile.qwenDefaultID) }
        talk.begin(watch: "en", phone: "zh")
        talk.receive(.start(UUID()))
        XCTAssertEqual(sessions.count, 2)
        XCTAssertEqual(sessions.last?.config?.endpoint, qwenURL)
        XCTAssertEqual(sessions.last?.config?.language, "zh")
        talk.close()
        await model.library.waitForIO()
    }

    func testSetupCaptureTailResumeAndExport() async throws {
        let id = UUID().uuidString.lowercased()
        let suite = try XCTUnwrap(UserDefaults(suiteName: id))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(id)
        let store = SessionStore(directory: folder)
        let endpoint = "wss://\(id).invalid/translation"
        let account = "livetranslate:" + endpoint
        let key = "mock-" + id
        defer {
            let query = [kSecClass as String: kSecClassGenericPassword,
                         kSecAttrService as String: Bundle.main.bundleIdentifier!,
                         kSecAttrAccount as String: account] as [String: Any]
            SecItemDelete(query as CFDictionary)
            suite.removePersistentDomain(forName: id)
            try? FileManager.default.removeItem(at: folder)
        }
        var sessions = [FakeLiveSession]()
        let engine = TranslationEngine(monitorNetwork: false, factory: { _ in
            let socket = FakeLiveSession()
            sessions.append(socket)
            return socket
        })
        let model = RecorderModel(defaults: suite, store: store, engine: engine)
        model.options.liveActivity = false
        model.navigate(.settings)
        model.draft.profile.endpoint = endpoint
        model.draft.key = key
        model.navigate(.translate)
        XCTAssertEqual(try Credentials.read(account), key)
        XCTAssertEqual(LiveTranslateConfiguration.load(defaults: suite).endpoint, endpoint)
        XCTAssertEqual(model.draft.key, "")
        XCTAssertTrue(model.configuredHere)
        model.navigate(.settings)
        model.draft.profile.endpoint = "http://invalid"
        model.navigate(.history)
        XCTAssertEqual(model.tab, .settings)
        XCTAssertEqual(model.discardDestination, .history)
        XCTAssertEqual(model.config.endpoint, endpoint)
        model.draft.reset(to: model.config.profile)
        model.navigate(.translate)

        XCTAssertNil(model.discardDestination)
        let utterances = [
            ("Let’s walk along the river.", "我们沿着河岸走走吧。"),
            ("The library is just past the bridge.", "图书馆就在桥的另一边。"),
            ("Can you hear the water?", "你能听到水声吗？"),
        ]
        let capture: @MainActor (AudioSource, Bool, Bool) async throws -> Void = { source, _, _ in
            XCTAssertEqual(source, .microphone)
        }
        for segment in 0...1 {
            model.start(capture: capture)
            try await waitUntil { !model.preparing }
            let socket = try XCTUnwrap(sessions.last)
            socket.onReady?()
            XCTAssertEqual(model.state, .recording)
            XCTAssertThrowsError(try model.apply(.init(endpoint: "wss://other.invalid/test"), key: "forbidden"))
            if segment == 0 {
                if let id = model.library.recordingID { model.library.rename(id: id, title: "河岸散步") }
                for (index, sentence) in utterances.enumerated() {
                    engine.append(Data(repeating: 0x20, count: 3200))
                    socket.text("\(index)", sentence.0, sentence.1)
                }
                socket.text("last", "Look at", "看看", final: false)
                XCTAssertEqual(model.transcript.last?.sourceDone, false)
                XCTAssertEqual(model.library.selected?.rows.count, utterances.count)
                try await captureUI(model)
            }
            model.stop()
            XCTAssertTrue(socket.finishing)
            socket.text("last", "Look at the boats.", "看看那些船。")
            socket.onEnd?(nil)
            XCTAssertEqual(model.state, .idle)
            await model.library.waitForIO()
        }
        let saved = try XCTUnwrap(store.list().first)
        XCTAssertEqual(saved.rows.count, 5)
        XCTAssertEqual(saved.segments.count, 2)
        XCTAssertEqual(model.transcript.filter { !$0.marker.isEmpty }.count, 1)
        let exported = SessionExport.render(saved, format: .markdown, content: .bilingual)
        XCTAssertTrue(exported.contains("Look at the boats."))
        XCTAssertTrue(exported.contains("看看那些船。"))
        XCTAssertFalse(exported.contains(key))
        XCTAssertFalse(exported.contains(endpoint))
        XCTAssertFalse(String(decoding: try saved.encoded(), as: UTF8.self).contains(key))

        // The two live lanes must remain attached to the original session when browsing history.
        model.library.selectedID = nil
        model.navigate(.dialogue)
        XCTAssertTrue(model.dialogue)
        XCTAssertFalse(model.askDialogue)
        model.selectDialogueMode(.watch)
        model.start(capture: capture)
        XCTAssertFalse(model.askDialogue)
        XCTAssertFalse(model.active)
        XCTAssertEqual(sessions.count, 2)
        model.selectDialogueMode(.face)
        model.start(capture: capture)
        XCTAssertTrue(model.askDialogue)
        XCTAssertFalse(model.active)
        XCTAssertEqual(model.tab, .dialogue)
        model.askDialogue = false
        model.acknowledgeDialogue(capture: capture)
        XCTAssertTrue(suite.bool(forKey: "dialogue.acknowledged"))
        XCTAssertTrue(model.dialogue)
        XCTAssertEqual(model.rootTab, .translate)
        try await waitUntil { !model.preparing }
        let dialogueSessions = sessions.suffix(2)
        dialogueSessions.forEach { $0.onReady?() }
        let liveID = try XCTUnwrap(model.library.recordingID)
        model.selectDialogueMode(.watch)
        XCTAssertFalse(model.usesWatch)
        XCTAssertNotEqual(saved.id, liveID)
        model.rootTab = .graph
        XCTAssertEqual(model.tab, .graph)
        XCTAssertTrue(model.dialogue)
        model.rootTab = .translate
        XCTAssertEqual(model.tab, .dialogue)
        XCTAssertEqual(model.library.recordingID, liveID)
        XCTAssertEqual(sessions.count, 4)
        XCTAssertFalse(dialogueSessions.contains { $0.finishing })
        model.navigate(.history)
        model.library.selectedID = saved.id
        model.selectHistory()
        XCTAssertTrue(model.dialogue)
        XCTAssertTrue(model.readingOther)
        XCTAssertEqual(model.tab, .translate)
        model.navigate(.dialogue)
        XCTAssertEqual(model.library.selectedID, liveID)
        XCTAssertEqual(sessions.count, 4)
        model.stop()
        dialogueSessions.forEach { $0.onEnd?(nil) }
        XCTAssertEqual(model.state, .idle)
        await model.library.waitForIO()
    }

    /// An in-memory session shown in a separate hosting window. No real microphone or service.
    private func captureUI(_ model: RecorderModel) async throws {
        guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene else { return }
        let window = UIWindow(windowScene: scene)
        let controller = UIHostingController(rootView: RootTabs(model: model).tint(.jade))
        window.rootViewController = controller
        window.overrideUserInterfaceStyle = .dark
        window.isHidden = false
        defer { window.isHidden = true }
        try await Task.sleep(for: .milliseconds(500))
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = "Recording"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
