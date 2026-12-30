import SwiftUI
import XCTest
@testable import Shengjian

/// Host the production split view. No test-only entry point in the app, network or mic.
final class DialogueAcceptanceTests: XCTestCase {
    @MainActor func testDraftSettlesThenReceivesLateTranslation() async throws {
        let id = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: id))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(id)
        defer {
            defaults.removePersistentDomain(forName: id)
            try? FileManager.default.removeItem(at: folder)
        }
        var now: Int64 = 0
        var lanes: [FakeLiveSession] = []
        let engine = TranslationEngine(monitorNetwork: false, uptime: { now }) { _ in
            let socket = FakeLiveSession()
            lanes.append(socket)
            return socket
        }
        let model = RecorderModel(defaults: defaults, store: SessionStore(directory: folder), engine: engine)
        model.options.facing = false
        model.navigate(.dialogue)
        await model.library.waitForIO()
        model.library.begin(targetLanguage: nil)
        engine.start(configuration: .init(), key: "mock", dialogue: ("zh", "en"))
        XCTAssertEqual(lanes.count, 2)
        lanes.forEach { $0.onReady?() }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: DialogueView(model: model))
        window.isHidden = false
        defer { window.isHidden = true }

        func sentence(_ index: Int, pending: Bool = false) {
            let start = 16_000 * index
            for (lane, socket) in lanes.enumerated() {
                let text = lane == 0 ? "车站见面" : (pending ? "" : "Final translation \(index)")
                socket.onEvent?(.update(.init(segmentID: "\(index)", startSample: start, endSample: start + 8000,
                    source: "车站见面\(index)", translation: text, revision: pending ? 1 : 2, sourceDone: true,
                    translationDone: !pending, committed: !pending)))
            }
        }
        func panel() async throws -> Data {
            try await Task.sleep(for: .milliseconds(450))
            let frame = CGRect(x: 0, y: 0, width: window.bounds.width, height: window.bounds.height * 0.4)
            return try XCTUnwrap(UIGraphicsImageRenderer(bounds: frame).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }.pngData())
        }
        func scrolls(in view: UIView) -> [UIScrollView] {
            let children = view.subviews.flatMap { scrolls(in: $0) }
            if let scroll = view as? UIScrollView, scroll.contentSize.height > scroll.bounds.height {
                return [scroll] + children
            }
            return children
        }

        now = 2000
        engine.append(Data(count: 64000))
        sentence(0, pending: true)
        sentence(1)
        let initial = try XCTUnwrap(model.transcript.first)
        XCTAssertFalse(initial.translationDone)
        let before = try await panel()
        now += 3500
        engine.append(Data(count: 112000))
        engine.tick()
        let settled = try await panel()
        if let flag = Mirror(reflecting: model.transcript[0]).descendant("dialogueSettled") as? Bool {
            XCTAssertTrue(flag)
            XCTAssertNotEqual(before, settled, "The translation placeholder never left the top pane")
        }
        sentence(0)
        let final = try await panel()
        XCTAssertNotEqual(settled, final)
        XCTAssertEqual(model.transcript.count, 2)
        XCTAssertEqual(model.transcript.first?.id, initial.id)
        XCTAssertEqual(model.transcript.first?.translation, "Final translation 0")

        now += 32000
        engine.append(Data(count: 32000 * 32))
        for i in 2...30 { sentence(i) }
        try await Task.sleep(for: .milliseconds(700))
        let panels = scrolls(in: window)
        XCTAssertEqual(panels.count, 2)
        for pane in panels {
            XCTAssertLessThan(pane.contentSize.height - pane.contentOffset.y - pane.bounds.height, 50)
        }
        engine.stop()
        lanes.forEach { $0.onEnd?(nil) }
        await model.library.waitForIO()
    }
}
