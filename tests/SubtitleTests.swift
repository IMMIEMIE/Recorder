import Foundation
import CoreGraphics

enum SubtitleTestError: Error, CustomStringConvertible {
    case failed(String)
    var description: String {
        switch self {
        case .failed(let message): return message
        }
    }
}

func check(_ condition: Bool, _ message: String) throws {
    if !condition { throw SubtitleTestError.failed("FAIL: \(message)") }
}

@main
struct SubtitleTests {
    static func main() {
        do {
            try testPreferencesAndLegacyMigration()
            try testHitTestEdges()
            try testEightWayResizing()
            try testMultiDisplayClamping()
            try testContentBuilder()
            try testLayoutAndTailWrapping()
            print("ALL SUBTITLE CORE TESTS PASSED")
        } catch {
            fputs("\(error)\n", stderr)
            exit(1)
        }
    }

    static func testPreferencesAndLegacyMigration() throws {
        let suite = "recorder.subtitle.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        // 1. Fresh defaults
        let fresh = SubtitlePreferences.load(from: defaults)
        try check(fresh.fontSize == SubtitleStyle.defaultFontSize, "default fontSize")
        try check(abs(fresh.backgroundOpacity - SubtitleStyle.defaultOpacity) < 0.001, "default opacity")
        try check(fresh.backdropStyle == .frosted, "default backdropStyle is frosted")
        try check(fresh.displayMode == .bilingual, "default displayMode is bilingual")
        try check(fresh.autoShowOnSystemAudio == true, "autoShowOnSystemAudio defaults to true")
        try check(fresh.hideInScreenShare == false, "hideInScreenShare defaults to false")
        try check(fresh.frame == nil, "fresh frame is nil")
        try check(fresh.hasVisibleCardBackdrop == true, "frosted with 78% opacity has visible card backdrop")

        // 2. Legacy migration: background="text", showTranslation=false, anchorX/Y
        defaults.set(32.0, forKey: SubtitleStyle.fontSizeKey)
        defaults.set(0.5, forKey: SubtitleStyle.opacityKey)
        defaults.set("text", forKey: SubtitleStyle.backgroundKey)
        defaults.set(false, forKey: SubtitleStyle.translationKey)
        defaults.set(720.0, forKey: SubtitleStyle.anchorXKey)
        defaults.set(100.0, forKey: SubtitleStyle.anchorYKey)

        let migrated = SubtitlePreferences.load(from: defaults)
        try check(migrated.fontSize == 32.0, "migrated fontSize")
        try check(abs(migrated.backgroundOpacity - 0.5) < 0.001, "migrated opacity")
        try check(migrated.backdropStyle == .textOnly, "legacy background=text migrates to .textOnly")
        try check(migrated.displayMode == .sourceOnly, "legacy showTranslation=false migrates to .sourceOnly")
        try check(migrated.hasVisibleCardBackdrop == false, "textOnly has no visible card backdrop")
        try check(migrated.frame != nil && abs((migrated.frame?.midX ?? 0) - 720) < 1 && abs((migrated.frame?.minY ?? 0) - 100) < 1,
                  "legacy anchor migrates to centered frame")

        // 3. Round-trip save & clamping
        let updated = SubtitlePreferences(
            fontSize: 999,
            backgroundOpacity: -0.5,
            backdropStyle: .tinted,
            displayMode: .translationOnly,
            autoShowOnSystemAudio: false,
            hideInScreenShare: true,
            frame: CGRect(x: 120, y: 180, width: 520, height: 210)
        )
        updated.save(to: defaults)
        let reloaded = SubtitlePreferences.load(from: defaults)
        try check(reloaded.fontSize == SubtitleStyle.maxFontSize, "fontSize clamped to max")
        try check(reloaded.backgroundOpacity == 0.0, "opacity clamped to 0")
        try check(reloaded.hasVisibleCardBackdrop == false, "0% opacity suppresses card backdrop")
        try check(reloaded.backdropStyle == .tinted, "backdropStyle persisted")
        try check(reloaded.displayMode == .translationOnly, "displayMode persisted")
        try check(reloaded.autoShowOnSystemAudio == false, "autoShowOnSystemAudio persisted")
        try check(reloaded.hideInScreenShare == true, "hideInScreenShare persisted")
        try check(reloaded.frame == CGRect(x: 120, y: 180, width: 520, height: 210), "frame persisted")
        try check(defaults.object(forKey: SubtitleStyle.translationKey) as? Bool == true,
                  "legacy translationKey synced for translationOnly")
        print("PASS: SubtitlePreferences defaults, legacy migration, clamping and persistence")
    }

    static func testHitTestEdges() throws {
        let bounds = CGRect(x: 0, y: 0, width: 500, height: 180)
        try check(SubtitleFrameGeometry.hitTestEdge(point: CGPoint(x: 250, y: 90), in: bounds).isEmpty, "center is body drag")
        try check(SubtitleFrameGeometry.hitTestEdge(point: CGPoint(x: 3, y: 90), in: bounds) == .left, "left edge")
        try check(SubtitleFrameGeometry.hitTestEdge(point: CGPoint(x: 497, y: 90), in: bounds) == .right, "right edge")
        try check(SubtitleFrameGeometry.hitTestEdge(point: CGPoint(x: 250, y: 3), in: bounds) == .bottom, "bottom edge")
        try check(SubtitleFrameGeometry.hitTestEdge(point: CGPoint(x: 250, y: 177), in: bounds) == .top, "top edge")
        try check(SubtitleFrameGeometry.hitTestEdge(point: CGPoint(x: 6, y: 6), in: bounds) == [.left, .bottom], "bottom-left corner")
        try check(SubtitleFrameGeometry.hitTestEdge(point: CGPoint(x: 494, y: 6), in: bounds) == [.right, .bottom], "bottom-right corner")
        try check(SubtitleFrameGeometry.hitTestEdge(point: CGPoint(x: 6, y: 174), in: bounds) == [.left, .top], "top-left corner")
        try check(SubtitleFrameGeometry.hitTestEdge(point: CGPoint(x: 494, y: 174), in: bounds) == [.right, .top], "top-right corner")
        try check(SubtitleFrameGeometry.hitTestEdge(point: CGPoint(x: -5, y: 90), in: bounds).isEmpty, "outside bounds returns empty")
        print("PASS: 8-way resize edge and corner hit-testing")
    }

    static func testEightWayResizing() throws {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let start = CGRect(x: 400, y: 200, width: 500, height: 160)

        // Drag right edge wider
        let wider = SubtitleFrameGeometry.resizedFrame(from: start, edge: .right, delta: CGVector(dx: 80, dy: 0), visibleFrame: screen)
        try check(wider == CGRect(x: 400, y: 200, width: 580, height: 160), "right edge widens while anchoring left")

        // Drag left edge narrower past minSize: maxX must stay strictly anchored!
        let minWidth = SubtitleFrameGeometry.resizedFrame(from: start, edge: .left, delta: CGVector(dx: 400, dy: 0), visibleFrame: screen)
        try check(minWidth.width == SubtitleFrameGeometry.minSize.width, "left drag clamps to minWidth")
        try check(minWidth.maxX == start.maxX, "left drag keeps right edge anchored at minWidth")

        // Drag bottom edge up past minHeight: maxY must stay anchored!
        let minHeight = SubtitleFrameGeometry.resizedFrame(from: start, edge: .bottom, delta: CGVector(dx: 0, dy: 300), visibleFrame: screen)
        try check(minHeight.height == SubtitleFrameGeometry.minSize.height, "bottom drag clamps to minHeight")
        try check(minHeight.maxY == start.maxY, "bottom drag keeps top edge anchored at minHeight")

        // Drag top-right corner
        let corner = SubtitleFrameGeometry.resizedFrame(from: start, edge: [.right, .top], delta: CGVector(dx: 60, dy: 40), visibleFrame: screen)
        try check(corner == CGRect(x: 400, y: 200, width: 560, height: 200), "top-right corner resizes both axes")

        // Drag top edge past screen top: clamped to screen.maxY
        let clampedTop = SubtitleFrameGeometry.resizedFrame(from: start, edge: .top, delta: CGVector(dx: 0, dy: 900), visibleFrame: screen)
        try check(clampedTop.maxY <= screen.maxY, "top drag cannot exceed screen top")
        print("PASS: 8-way resizing anchor preservation and screen bounds clamping")
    }

    static func testMultiDisplayClamping() throws {
        let primary = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let secondary = CGRect(x: 1440, y: 0, width: 1920, height: 1080)

        // Frame on secondary display stays on secondary display
        let onSecond = CGRect(x: 2000, y: 120, width: 600, height: 180)
        try check(SubtitleFrameGeometry.clamp(onSecond, to: [primary, secondary], fallback: primary) == onSecond,
                  "frame on secondary display preserved")

        // Secondary display disconnected -> clamped onto primary fallback
        let recovered = SubtitleFrameGeometry.clamp(onSecond, to: [primary], fallback: primary)
        try check(primary.contains(recovered), "disconnected monitor frame clamped into primary display")
        try check(recovered.width == 600 && recovered.height == 180, "recovered frame keeps size when it fits")

        // Oversized frame on compact display shrinks to fit
        let tiny = CGRect(x: 0, y: 0, width: 500, height: 300)
        let huge = CGRect(x: -50, y: -50, width: 900, height: 500)
        let fitted = SubtitleFrameGeometry.clamp(huge, to: [tiny], fallback: tiny)
        try check(fitted == tiny, "oversized frame shrinks to fit display")
        print("PASS: multi-display clamping and disconnected screen recovery")
    }

    static func testContentBuilder() throws {
        let rows = [
            SubtitleRowInput(text: "First sentence.", translation: "第一句。", isBreak: false),
            SubtitleRowInput(text: "", translation: "", isBreak: true),
            SubtitleRowInput(text: "Second sentence.", translation: "第二句。", isBreak: false)
        ]

        // Bilingual without partial: prev + curr
        let bi = SubtitleContentBuilder.build(rows: rows, partial: "", displayMode: .bilingual)
        try check(bi.previous == SubtitleDisplayEntry(source: "First sentence.", translation: "第一句。"), "bilingual previous skips break")
        try check(bi.current == SubtitleDisplayEntry(source: "Second sentence.", translation: "第二句。"), "bilingual current is latest row")

        // Bilingual with live partial: last finalized row moves to previous, partial is current
        let biPartial = SubtitleContentBuilder.build(rows: rows, partial: "Speaking now", displayMode: .bilingual)
        try check(biPartial.previous == SubtitleDisplayEntry(source: "Second sentence.", translation: "第二句。"), "partial keeps last translated sentence visible above")
        try check(biPartial.current == SubtitleDisplayEntry(source: "Speaking now", translation: ""), "partial becomes current")

        // Translation-only: hides source, keeps last 2 non-empty translations even while partial is streaming
        let transOnly = SubtitleContentBuilder.build(rows: rows, partial: "Untranslated partial", displayMode: .translationOnly)
        try check(transOnly.previous == SubtitleDisplayEntry(source: "", translation: "第一句。"), "translationOnly previous")
        try check(transOnly.current == SubtitleDisplayEntry(source: "", translation: "第二句。"), "translationOnly current ignores untranslated partial")

        // Source-only: strips translations
        let srcOnly = SubtitleContentBuilder.build(rows: rows, partial: "", displayMode: .sourceOnly)
        try check(srcOnly.previous == SubtitleDisplayEntry(source: "First sentence.", translation: ""), "sourceOnly previous strips translation")
        try check(srcOnly.current == SubtitleDisplayEntry(source: "Second sentence.", translation: ""), "sourceOnly current strips translation")

        // Translation-only when no translations exist yet -> empty
        let noTrans = SubtitleContentBuilder.build(
            rows: [SubtitleRowInput(text: "Hello", translation: "", isBreak: false)],
            partial: "",
            displayMode: .translationOnly
        )
        try check(noTrans.isEmpty, "translationOnly with no translations reports isEmpty")
        print("PASS: SubtitleContentBuilder tri-state modes and previous/current pairing")
    }

    static func testLayoutAndTailWrapping() throws {
        // CJK vs Latin join
        try check(SubtitleLayout.join("Hello", "world") == "Hello world", "Latin join inserts space")
        try check(SubtitleLayout.join("你好", "世界") == "你好世界", "CJK join omits space")

        // Tail wrapping keeps newest words when text exceeds line budget
        let longText = "One two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen nineteen twenty finalword."
        let tail2 = SubtitleLayout.tail(of: longText, fontSize: 22, width: 240, lines: 2)
        try check(tail2.count == 2, "tail respects max line limit")
        try check(tail2.last?.contains("finalword.") == true, "tail keeps newest ending words")

        // Dynamic height allocation: tall panel shows both previous + current; short panel prioritizes current
        let snap = SubtitleContentSnapshot(
            previous: SubtitleDisplayEntry(source: "Previous line", translation: "上一句译文"),
            current: SubtitleDisplayEntry(source: "Current line", translation: "当前句译文")
        )
        let tallLines = SubtitleLayout.layoutLines(
            snapshot: snap,
            placeholder: "占位",
            fontSize: 20,
            width: 500,
            availableHeight: 220
        )
        try check(tallLines.contains(where: { $0.role == .previousTranslation }), "tall box includes previous sentence")
        try check(tallLines.contains(where: { $0.role == .currentTranslation }), "tall box includes current sentence")

        let tightLines = SubtitleLayout.layoutLines(
            snapshot: snap,
            placeholder: "占位",
            fontSize: 20,
            width: 500,
            availableHeight: 60
        )
        try check(!tightLines.contains(where: { $0.role == .previousSource || $0.role == .previousTranslation }),
                  "tight box omits previous sentence to protect current")
        try check(tightLines.contains(where: { $0.role == .currentTranslation }), "tight box preserves current translation")

        // Empty snapshot renders placeholder
        let emptyLines = SubtitleLayout.layoutLines(
            snapshot: SubtitleContentSnapshot(previous: nil, current: nil),
            placeholder: "正在等待译文…",
            fontSize: 20,
            width: 400,
            availableHeight: 120
        )
        try check(emptyLines.count == 1 && emptyLines[0].role == .placeholder && emptyLines[0].text == "正在等待译文…",
                  "empty snapshot renders placeholder")
        print("PASS: SubtitleLayout CoreText tail wrapping and dynamic height allocation")
    }
}
