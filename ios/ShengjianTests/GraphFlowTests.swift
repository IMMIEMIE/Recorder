import XCTest
import UIKit
import SwiftUI
@testable import Shengjian

@MainActor
final class GraphFlowTests: XCTestCase {
    private func editor() async throws -> GraphModel {
        let suite = "Shengjian.GraphTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appending(path: suite)
        let model = GraphModel(defaults: defaults, store: GraphStore(directory: folder))
        addTeardownBlock {
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        for _ in 0..<100 where !model.history.loaded { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(model.history.loaded)
        return model
    }

    func testCancelEditAndNeverAutomaticallyUseCloud() async throws {
        let graph = try await editor()
        graph.type("Good morning")
        graph.request()
        let first = try XCTUnwrap(graph.job)
        graph.type("Good afternoon")
        graph.finish(first.id, .success(.init(translations: ["早安"], source: "en")))
        XCTAssertEqual(graph.translation, "")
        XCTAssertTrue(graph.history.items.isEmpty)
        graph.useAI(true)
        graph.request(automatic: true)
        XCTAssertNil(graph.job)
        graph.request()
        let second = try XCTUnwrap(graph.job)
        XCTAssertTrue(second.ai)
        XCTAssertFalse(second.automatic)
        graph.cancel()
        graph.finish(second.id, .success(.init(translations: ["下午好"], source: "en")))
        XCTAssertEqual(graph.translation, "")
        XCTAssertTrue(graph.history.items.isEmpty)
    }

    func testPhotoCorrectionAndHistoryPrivacy() async throws {
        let graph = try await editor()
        graph.instant = false
        let first = CGRect(x: 0.1, y: 0.1, width: 0.4, height: 0.2)
        let last = CGRect(x: 0.1, y: 0.5, width: 0.4, height: 0.2)
        graph.imported(ScanPage(image: UIImage(), blocks: [
            ImageBlock(text: "Tee", rect: first), ImageBlock(text: "Coffee", rect: last)
        ]))
        graph.correct(["Tea", "Coffee"])
        XCTAssertEqual(graph.page?.blocks.first?.text, "Tea")
        XCTAssertEqual(graph.page?.blocks.last?.rect, last)
        graph.request()
        let task = try XCTUnwrap(graph.job)
        XCTAssertEqual(task.texts, ["Tea", "Coffee"])
        graph.finish(task.id, .success(.init(translations: ["茶", "咖啡"], source: "en")))
        let record = try XCTUnwrap(graph.history.items.first)
        XCTAssertTrue(record.photo)
        XCTAssertTrue(record.matches("Tea"))
        XCTAssertTrue(record.matches("咖啡"))
        XCTAssertEqual(record.translation, "茶\n咖啡")
        graph.clear()
        XCTAssertNil(graph.page)
        graph.open(record)
        XCTAssertNil(graph.page)
        XCTAssertNil(graph.job)
        XCTAssertEqual(graph.original, "Tea\nCoffee")
        XCTAssertEqual(graph.outputs, ["茶", "咖啡"])
        graph.history.remove(record.id)
        XCTAssertTrue(graph.history.items.isEmpty)
    }

    func testRetakingPhotoPreservesPriorResultUntilImportAndRejectsStaleTranslation() async throws {
        let graph = try await editor()
        graph.instant = false
        graph.selectTarget("fr")
        let first = ScanPage(image: UIImage(), blocks: [
            ImageBlock(text: "Tea", rect: CGRect(x: 0.1, y: 0.1, width: 0.4, height: 0.2))
        ])
        let next = ScanPage(image: UIImage(), blocks: [
            ImageBlock(text: "Coffee", rect: CGRect(x: 0.2, y: 0.6, width: 0.5, height: 0.2))
        ])
        graph.imported(first)
        graph.request()
        graph.finish(try XCTUnwrap(graph.job?.id), .success(.init(translations: ["Thé"], source: "en")))
        let saved = try XCTUnwrap(graph.history.items.first)
        graph.mode = .translated

        // A pending retranslation of the old photo may return during the next request.
        graph.request()
        let stale = try XCTUnwrap(graph.job?.id)
        graph.scanning = true
        graph.cancel()
        XCTAssertFalse(graph.canTranslate)
        XCTAssertTrue(graph.page?.image === first.image)
        XCTAssertEqual(graph.mode, .translated)
        XCTAssertEqual(graph.translation, "Thé")
        XCTAssertEqual(graph.resultID, saved.id)

        graph.imported(next)
        XCTAssertFalse(graph.scanning)
        XCTAssertTrue(graph.page?.image === next.image)
        XCTAssertEqual(graph.mode, .image)
        XCTAssertTrue(graph.outputs.isEmpty)
        XCTAssertNil(graph.resultID)
        graph.request()
        let current = try XCTUnwrap(graph.job)
        XCTAssertEqual(current.texts, ["Coffee"])
        XCTAssertEqual(current.target, "fr")
        graph.finish(stale, .success(.init(translations: ["Ancien"], source: "en")))
        XCTAssertTrue(graph.outputs.isEmpty)
        XCTAssertEqual(graph.job?.id, current.id)
        XCTAssertEqual(graph.history.items, [saved])

        graph.finish(current.id, .success(.init(translations: ["Café"], source: "en")))
        XCTAssertEqual(graph.translation, "Café")
        XCTAssertEqual(graph.history.items.count, 2)
        XCTAssertEqual(graph.history.items.last, saved)
        let latest = try XCTUnwrap(graph.history.items.first)
        XCTAssertNotEqual(latest.id, saved.id)
        XCTAssertTrue(latest.photo && saved.photo)
        XCTAssertEqual(latest.original, "Coffee")
        XCTAssertEqual(latest.translation, "Café")
        graph.history.remove(nil)
    }

    func testOptOutAndLanguageSwap() async throws {
        let graph = try await editor()
        graph.saveHistory = false
        graph.type("Hello")
        graph.request()
        let job = try XCTUnwrap(graph.job)
        graph.finish(job.id, .success(.init(translations: ["你好"], source: "en")))
        graph.swap()
        XCTAssertEqual(graph.original, "你好")
        XCTAssertEqual(graph.target, "en")
        XCTAssertEqual(graph.source, "zh-Hans")
        XCTAssertNil(graph.resultID)
        XCTAssertTrue(graph.history.items.isEmpty)
        graph.cancel()
    }

    func testHistoryOptOutSurvivesRelaunch() throws {
        let name = "GraphOptOut." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let store = GraphStore(directory: URL.temporaryDirectory.appending(path: name))
        defaults.set("NO", forKey: "graph.persist")
        let first = GraphModel(defaults: defaults, store: store)
        XCTAssertFalse(first.saveHistory)
        first.saveHistory = true
        XCTAssertTrue(GraphModel(defaults: defaults, store: store).saveHistory)
        first.saveHistory = false
        XCTAssertFalse(GraphModel(defaults: defaults, store: store).saveHistory)
    }

    func testDebouncedLocalTypingAndFavoriteIsolation() async throws {
        let graph = try await editor()
        graph.type("a")
        graph.type("abc")
        try await Task.sleep(for: .milliseconds(770))
        let first = try XCTUnwrap(graph.job)
        XCTAssertTrue(first.automatic)
        XCTAssertFalse(first.ai)
        XCTAssertEqual(first.texts, ["abc"])
        graph.finish(first.id, .success(.init(translations: ["甲"], source: "en")))
        graph.type("abcd")
        graph.request(automatic: true)
        graph.finish(try XCTUnwrap(graph.job?.id), .success(.init(translations: ["乙"], source: "en")))
        XCTAssertEqual(graph.history.items.count, 1)
        let id = try XCTUnwrap(graph.resultID)
        graph.history.favorite(id)
        graph.type("abcde")
        graph.request(automatic: true)
        graph.finish(try XCTUnwrap(graph.job?.id), .success(.init(translations: ["丙"], source: "en")))
        XCTAssertEqual(graph.history.items.count, 2)
        XCTAssertEqual(graph.history.items.first(where: \.favorite)?.translation, "乙")
        graph.history.remove(nil)
    }

    func testProtectedTextStoreRoundTrip() throws {
        let store = GraphStore(directory: URL.temporaryDirectory.appending(path: UUID().uuidString))
        defer { try? store.remove(nil) }
        let item = GraphRecord(id: UUID(), date: Date(), originals: ["Hello"], translations: ["你好"],
                               source: "en", target: "zh-Hans", photo: true, ai: false)
        try store.write(item)
        XCTAssertEqual(try store.read(), [item])
        XCTAssertEqual(try store.directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        try store.remove(item.id)
        XCTAssertTrue(try store.read().isEmpty)
    }

    func testImageAndTextResultLayouts() async throws {
        guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene else { return }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "Graph.Layout.Tests"))
        let model = RecorderModel(defaults: defaults)
        model.navigate(.graph)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: RootTabs(model: model).tint(.jade))
        window.isHidden = false
        let graph = model.graph
        let save = graph.saveHistory
        let instant = graph.instant
        graph.saveHistory = false
        graph.instant = false
        defer { window.isHidden = true; graph.saveHistory = save; graph.instant = instant }

        func capture(_ name: String) async throws {
            try await Task.sleep(for: .milliseconds(520))
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            let shot = XCTAttachment(image: image)
            shot.name = name
            shot.lifetime = .keepAlways
            add(shot)
        }
        // Synthetic translations isolate layout from installed Apple language packs and paid services.
        let source = ["Morning light", "Garden flowers"]
        let target = ["清晨的阳光", "花园里的花"]
        let result = GraphTranslationOutput(translations: target, source: "en")
        let page = ScanPage(image: UIGraphicsImageRenderer(size: CGSize(width: 320, height: 220)).image { ctx in
            UIColor.systemMint.withAlphaComponent(0.12).setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 320, height: 220))
            for i in source.indices {
                (source[i] as NSString).draw(at: CGPoint(x: 30, y: 40 + i * 95), withAttributes: [.font: UIFont.systemFont(ofSize: 27)])
            }
        }, blocks: source.enumerated().map { i, text in
            ImageBlock(text: text, rect: CGRect(x: 0.086, y: 0.17 + 0.43 * CGFloat(i), width: 0.82, height: 0.18))
        })
        graph.imported(page)
        graph.request()
        graph.finish(try XCTUnwrap(graph.job?.id), .success(result))
        try await capture("Photo")
        graph.mode = .paired
        try await capture("Bilingual")
        graph.mode = .translated
        try await capture("PhotoText")
        graph.clear()
        graph.type("Which train goes to the city center?")
        graph.request()
        graph.finish(try XCTUnwrap(graph.job?.id), .success(.init(translations: ["哪趟列车开往市中心？"], source: "en")))
        try await capture("Text")
        XCTAssertTrue(graph.outputs.count == 1 && graph.page == nil)
    }
}
