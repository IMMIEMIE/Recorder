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
            try testNonFinitePreferencesIgnored()
            try testHitTestEdges()
            try testEightWayResizing()
            try testMultiDisplayClamping()
            try testSmoothTopPaddingMonotonic()
            try testContentBuilderAndLazyReverseScan()
            try testLayoutFlowbackAndHeightInvariant()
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

    static func testNonFinitePreferencesIgnored() throws {
        let suite = "recorder.subtitle.nan.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.set(Double.infinity, forKey: SubtitleStyle.fontSizeKey)
        defaults.set(Double.nan, forKey: SubtitleStyle.opacityKey)
        defaults.set(Double.infinity, forKey: SubtitleStyle.frameXKey)
        defaults.set(100.0, forKey: SubtitleStyle.frameYKey)
        defaults.set(Double.infinity, forKey: SubtitleStyle.frameWidthKey)
        defaults.set(200.0, forKey: SubtitleStyle.frameHeightKey)

        let loaded = SubtitlePreferences.load(from: defaults)
        try check(loaded.fontSize == SubtitleStyle.defaultFontSize, "infinite fontSize falls back to default")
        try check(abs(loaded.backgroundOpacity - SubtitleStyle.defaultOpacity) < 0.001, "NaN opacity falls back to default")
        try check(loaded.frame == nil, "non-finite saved frame is rejected")
        try check(SubtitlePreferences.clampFontSize(.nan) == SubtitleStyle.defaultFontSize, "clampFontSize guards NaN")
        try check(abs(SubtitlePreferences.clampOpacity(.infinity) - SubtitleStyle.defaultOpacity) < 0.001, "clampOpacity guards infinity")
        print("PASS: non-finite plist values safely rejected")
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

        let wider = SubtitleFrameGeometry.resizedFrame(from: start, edge: .right, delta: CGVector(dx: 80, dy: 0), visibleFrame: screen)
        try check(wider == CGRect(x: 400, y: 200, width: 580, height: 160), "right edge widens while anchoring left")

        let minWidth = SubtitleFrameGeometry.resizedFrame(from: start, edge: .left, delta: CGVector(dx: 400, dy: 0), visibleFrame: screen)
        try check(minWidth.width == SubtitleFrameGeometry.minSize.width, "left drag clamps to minWidth")
        try check(minWidth.maxX == start.maxX, "left drag keeps right edge anchored at minWidth")

        let minHeight = SubtitleFrameGeometry.resizedFrame(from: start, edge: .bottom, delta: CGVector(dx: 0, dy: 300), visibleFrame: screen)
        try check(minHeight.height == SubtitleFrameGeometry.minSize.height, "bottom drag clamps to minHeight")
        try check(minHeight.maxY == start.maxY, "bottom drag keeps top edge anchored at minHeight")

        // All 4 corners
        let topRight = SubtitleFrameGeometry.resizedFrame(from: start, edge: [.right, .top], delta: CGVector(dx: 60, dy: 40), visibleFrame: screen)
        try check(topRight == CGRect(x: 400, y: 200, width: 560, height: 200), "top-right corner")

        let topLeft = SubtitleFrameGeometry.resizedFrame(from: start, edge: [.left, .top], delta: CGVector(dx: -50, dy: 30), visibleFrame: screen)
        try check(topLeft == CGRect(x: 350, y: 200, width: 550, height: 190) && topLeft.maxX == start.maxX && topLeft.minY == start.minY, "top-left corner anchors bottom-right")

        let bottomLeft = SubtitleFrameGeometry.resizedFrame(from: start, edge: [.left, .bottom], delta: CGVector(dx: -40, dy: -20), visibleFrame: screen)
        try check(bottomLeft == CGRect(x: 360, y: 180, width: 540, height: 180) && bottomLeft.maxX == start.maxX && bottomLeft.maxY == start.maxY, "bottom-left corner anchors top-right")

        let bottomRight = SubtitleFrameGeometry.resizedFrame(from: start, edge: [.right, .bottom], delta: CGVector(dx: 40, dy: -30), visibleFrame: screen)
        try check(bottomRight == CGRect(x: 400, y: 170, width: 540, height: 190) && bottomRight.minX == start.minX && bottomRight.maxY == start.maxY, "bottom-right corner anchors top-left")

        // MaxSize enforcement
        let capped = SubtitleFrameGeometry.resizedFrame(
            from: start,
            edge: [.right, .top],
            delta: CGVector(dx: 900, dy: 900),
            maxSize: CGSize(width: 650, height: 260),
            visibleFrame: screen
        )
        try check(capped.width == 650 && capped.height == 260, "maxSize strictly enforced on both axes")

        let clampedTop = SubtitleFrameGeometry.resizedFrame(from: start, edge: .top, delta: CGVector(dx: 0, dy: 900), visibleFrame: screen)
        try check(clampedTop.maxY <= screen.maxY, "top drag cannot exceed screen top")
        print("PASS: 8-way resizing (all edges & corners), anchor preservation, min/max and screen bounds")
    }

    static func testMultiDisplayClamping() throws {
        let primary = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let secondary = CGRect(x: 1440, y: 0, width: 1920, height: 1080)

        let onSecond = CGRect(x: 2000, y: 120, width: 600, height: 180)
        try check(SubtitleFrameGeometry.clamp(onSecond, to: [primary, secondary], fallback: primary) == onSecond,
                  "frame on secondary display preserved")

        // Center outside all screens, but partial overlap with secondary chooses secondary
        let partialSecond = CGRect(x: 1600, y: -120, width: 400, height: 180)
        let snappedSecond = SubtitleFrameGeometry.clamp(partialSecond, to: [primary, secondary], fallback: primary)
        try check(secondary.contains(snappedSecond), "partial overlap picks screen with largest intersection")

        // Disconnected monitor falls back to primary
        let recovered = SubtitleFrameGeometry.clamp(onSecond, to: [primary], fallback: primary)
        try check(primary.contains(recovered) && recovered.width == 600 && recovered.height == 180,
                  "disconnected monitor frame clamped into primary display")

        // Empty screens array uses fallback safely
        let emptyRecovered = SubtitleFrameGeometry.clamp(onSecond, to: [], fallback: primary)
        try check(primary.contains(emptyRecovered), "empty screens array uses fallback")

        // Ultra-small display smaller than minSize still clamps cleanly without overflow
        let micro = CGRect(x: 0, y: 0, width: 200, height: 80)
        let fittedMicro = SubtitleFrameGeometry.clamp(CGRect(x: -10, y: -10, width: 400, height: 200), to: [micro], fallback: micro)
        try check(fittedMicro == micro, "micro display smaller than minSize clamps cleanly")
        print("PASS: multi-display clamping, overlap selection, empty screens and micro display recovery")
    }

    static func testSmoothTopPaddingMonotonic() throws {
        var prevTextHeight: CGFloat = 0
        for h in stride(from: CGFloat(92), through: CGFloat(240), by: 1) {
            let topPad = SubtitleFrameGeometry.topTextPadding(forPanelHeight: h)
            let textHeight = h - topPad - 12
            try check(textHeight >= prevTextHeight, "text height must never shrink as panel grows (at height \(h))")
            prevTextHeight = textHeight
        }
        print("PASS: monotonic text height across panel resize range (zero 120 pt jump)")
    }

    static func testContentBuilderAndLazyReverseScan() throws {
        let rows = [
            SubtitleRowInput(text: "First sentence.", translation: "第一句。", isBreak: false),
            SubtitleRowInput(text: "", translation: "", isBreak: true),
            SubtitleRowInput(text: "Second sentence.", translation: "第二句。", isBreak: false)
        ]

        let bi = SubtitleContentBuilder.build(rows: rows, partial: "", displayMode: .bilingual)
        try check(bi.previous == SubtitleDisplayEntry(source: "First sentence.", translation: "第一句。"), "bilingual previous skips break")
        try check(bi.current == SubtitleDisplayEntry(source: "Second sentence.", translation: "第二句。"), "bilingual current is latest row")

        let biPartial = SubtitleContentBuilder.build(rows: rows, partial: "Speaking now", displayMode: .bilingual)
        try check(biPartial.previous == SubtitleDisplayEntry(source: "Second sentence.", translation: "第二句。"), "partial keeps last translated sentence visible above")
        try check(biPartial.current == SubtitleDisplayEntry(source: "Speaking now", translation: ""), "partial becomes current")

        let transOnly = SubtitleContentBuilder.build(rows: rows, partial: "Untranslated partial", displayMode: .translationOnly)
        try check(transOnly.previous == SubtitleDisplayEntry(source: "", translation: "第一句。"), "translationOnly previous")
        try check(transOnly.current == SubtitleDisplayEntry(source: "", translation: "第二句。"), "translationOnly current ignores untranslated partial")

        let srcOnly = SubtitleContentBuilder.build(rows: rows, partial: "", displayMode: .sourceOnly)
        try check(srcOnly.previous == SubtitleDisplayEntry(source: "First sentence.", translation: ""), "sourceOnly previous strips translation")
        try check(srcOnly.current == SubtitleDisplayEntry(source: "Second sentence.", translation: ""), "sourceOnly current strips translation")

        let noTrans = SubtitleContentBuilder.build(
            rows: [SubtitleRowInput(text: "Hello", translation: "", isBreak: false)],
            partial: "",
            displayMode: .translationOnly
        )
        try check(noTrans.isEmpty, "translationOnly with no translations reports isEmpty")

        // O(1) lazy reverse scan verification on a 10,000-row transcript
        var evaluations = 0
        let bigSnap = SubtitleContentBuilder.build(
            count: 10_000,
            rowAt: { idx in
                evaluations += 1
                return SubtitleRowInput(text: "Row \(idx)", translation: "译文 \(idx)", isBreak: idx == 9_998)
            },
            partial: "",
            displayMode: .bilingual
        )
        try check(evaluations == 3, "lazy reverse scan reads only last 3 rows (skipping 1 break), got \(evaluations)")
        try check(bigSnap.current?.source == "Row 9999" && bigSnap.previous?.source == "Row 9997",
                  "lazy reverse scan returns exact last two non-break rows")
        print("PASS: SubtitleContentBuilder tri-state modes and O(1) lazy reverse scan")
    }

    static func testLayoutFlowbackAndHeightInvariant() throws {
        try check(SubtitleLayout.join("Hello", "world") == "Hello world", "Latin join inserts space")
        try check(SubtitleLayout.join("你好", "世界") == "你好世界", "CJK join omits space")

        let longText = "One two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen nineteen twenty finalword."
        let tail2 = SubtitleLayout.tail(of: longText, fontSize: 22, width: 240, lines: 2)
        try check(tail2.count == 2 && tail2.last?.contains("finalword.") == true, "tail respects limit and keeps newest ending")

        // Bilingual unused-budget flowback: 1 short source line + long 4-line translation should grant >55% height to translation!
        let flowSnap = SubtitleContentSnapshot(
            previous: nil,
            current: SubtitleDisplayEntry(
                source: "Hi.",
                translation: "这是一段非常非常长的中文翻译内容用来验证当原文只有短短一行时剩余的垂直空间能够自动回流给多行译文展示直到结尾。"
            )
        )
        let flowLines = SubtitleLayout.layoutLines(
            snapshot: flowSnap,
            placeholder: "占位",
            fontSize: 20,
            width: 260,
            availableHeight: 150
        )
        let transCount = flowLines.filter { $0.role == .currentTranslation }.count
        try check(transCount >= 3, "short source flows unused height to multi-line translation (got \(transCount) lines)")

        // Tall scripts (Tamil + Emoji + CJK) & height non-overflow invariant across 14–48 pt
        let multiScriptSnap = SubtitleContentSnapshot(
            previous: SubtitleDisplayEntry(source: "வணக்கம் உலகம் 🌍 你好世界", translation: "Hello world 🌍 你好"),
            current: SubtitleDisplayEntry(source: "கணினி ஒலி பதிவின் போது மிதக்கும் துணைத்தலைப்பு 🚀", translation: "Floating subtitles during system audio recording 🚀")
        )
        for fontSize in [14.0, 22.0, 32.0, 48.0] {
            for availH in [CGFloat(80), CGFloat(140), CGFloat(240)] {
                let lines = SubtitleLayout.layoutLines(
                    snapshot: multiScriptSnap,
                    placeholder: "占位",
                    fontSize: fontSize,
                    width: 340,
                    availableHeight: availH
                )
                let used = SubtitleLayout.blockHeight(of: lines)
                let minSingleLine = SubtitleLayout.lineHeight(for: max(13, fontSize * SubtitleStyle.translationScale), weight: .semibold)
                try check(used <= max(availH, minSingleLine) + 1,
                          "layoutLines never overflows availableHeight (font=\(fontSize), avail=\(availH), used=\(used))")
            }
        }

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
        print("PASS: SubtitleLayout flowback, multi-script wrapping and 14–48 pt height invariant")
    }
}
