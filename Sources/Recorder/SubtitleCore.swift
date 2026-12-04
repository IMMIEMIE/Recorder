import Foundation
import CoreGraphics
import CoreText
import AppKit

/// Display modes for the floating subtitle overlay.
enum SubtitleDisplayMode: String, CaseIterable {
    case bilingual = "bilingual"
    case translationOnly = "translationOnly"
    case sourceOnly = "sourceOnly"

    var titleKey: String {
        switch self {
        case .bilingual: return "双语"
        case .translationOnly: return "仅译文"
        case .sourceOnly: return "仅原文"
        }
    }

    func next() -> SubtitleDisplayMode {
        switch self {
        case .bilingual: return .translationOnly
        case .translationOnly: return .sourceOnly
        case .sourceOnly: return .bilingual
        }
    }
}

/// Visual backdrop style of the floating subtitle panel.
enum SubtitleBackdropStyle: String, CaseIterable {
    case frosted = "frosted"
    case tinted = "tinted"
    case textOnly = "textOnly"

    var titleKey: String {
        switch self {
        case .frosted: return "毛玻璃"
        case .tinted: return "深色底板"
        case .textOnly: return "仅文字"
        }
    }
}

/// UserDefaults keys and persisted preferences for the macOS floating subtitle overlay.
/// Maintains backwards compatibility with legacy `subtitle.*` keys.
enum SubtitleStyle {
    static let fontSizeKey = "subtitle.fontSize"
    static let opacityKey = "subtitle.opacity"
    static let translationKey = "subtitle.showTranslation"
    static let backgroundKey = "subtitle.background"
    static let backdropStyleKey = "subtitle.backdropStyle"
    static let displayModeKey = "subtitle.displayMode"
    static let autoShowSystemKey = "subtitle.autoShowOnSystemAudio"
    static let hideInScreenShareKey = "subtitle.hideInScreenShare"
    static let anchorXKey = "subtitle.anchorX"
    static let anchorYKey = "subtitle.anchorY"
    static let frameXKey = "subtitle.frame.x"
    static let frameYKey = "subtitle.frame.y"
    static let frameWidthKey = "subtitle.frame.width"
    static let frameHeightKey = "subtitle.frame.height"

    static let minFontSize: Double = 14
    static let maxFontSize: Double = 48
    static let defaultFontSize: Double = 22
    static let defaultOpacity: Double = 0.78
    static let translationScale: Double = 0.94
    static let previousScale: Double = 0.84
}

struct SubtitlePreferences: Equatable {
    var fontSize: Double = SubtitleStyle.defaultFontSize
    var backgroundOpacity: Double = SubtitleStyle.defaultOpacity
    var backdropStyle: SubtitleBackdropStyle = .frosted
    var displayMode: SubtitleDisplayMode = .bilingual
    var autoShowOnSystemAudio: Bool = true
    var hideInScreenShare: Bool = false
    var frame: CGRect? = nil

    /// Whether the panel currently draws a visible card backdrop (false when text-only or opacity ~ 0%).
    var hasVisibleCardBackdrop: Bool {
        backdropStyle != .textOnly && backgroundOpacity > 0.02
    }

    static func clampFontSize(_ value: Double) -> Double {
        guard value.isFinite else { return SubtitleStyle.defaultFontSize }
        return min(SubtitleStyle.maxFontSize, max(SubtitleStyle.minFontSize, value))
    }

    static func clampOpacity(_ value: Double) -> Double {
        guard value.isFinite else { return SubtitleStyle.defaultOpacity }
        return min(1.0, max(0.0, value))
    }

    static func load(from defaults: UserDefaults = .standard) -> SubtitlePreferences {
        var prefs = SubtitlePreferences()
        if let rawSize = defaults.object(forKey: SubtitleStyle.fontSizeKey) as? Double, rawSize.isFinite {
            prefs.fontSize = clampFontSize(rawSize)
        }
        if let rawOpacity = defaults.object(forKey: SubtitleStyle.opacityKey) as? Double, rawOpacity.isFinite {
            prefs.backgroundOpacity = clampOpacity(rawOpacity)
        }
        if let rawBackdrop = defaults.string(forKey: SubtitleStyle.backdropStyleKey),
           let style = SubtitleBackdropStyle(rawValue: rawBackdrop) {
            prefs.backdropStyle = style
        } else if let legacyBg = defaults.string(forKey: SubtitleStyle.backgroundKey) {
            prefs.backdropStyle = legacyBg == "text" ? .textOnly : .frosted
        }
        if let rawMode = defaults.string(forKey: SubtitleStyle.displayModeKey),
           let mode = SubtitleDisplayMode(rawValue: rawMode) {
            prefs.displayMode = mode
        } else if let legacyTranslation = defaults.object(forKey: SubtitleStyle.translationKey) as? Bool {
            prefs.displayMode = legacyTranslation ? .bilingual : .sourceOnly
        }
        if let autoShow = defaults.object(forKey: SubtitleStyle.autoShowSystemKey) as? Bool {
            prefs.autoShowOnSystemAudio = autoShow
        }
        if let hideShare = defaults.object(forKey: SubtitleStyle.hideInScreenShareKey) as? Bool {
            prefs.hideInScreenShare = hideShare
        }
        if let x = defaults.object(forKey: SubtitleStyle.frameXKey) as? Double,
           let y = defaults.object(forKey: SubtitleStyle.frameYKey) as? Double,
           let w = defaults.object(forKey: SubtitleStyle.frameWidthKey) as? Double,
           let h = defaults.object(forKey: SubtitleStyle.frameHeightKey) as? Double,
           x.isFinite, y.isFinite, w.isFinite, h.isFinite,
           w >= Double(SubtitleFrameGeometry.minSize.width),
           h >= Double(SubtitleFrameGeometry.minSize.height) {
            prefs.frame = CGRect(x: x, y: y, width: w, height: h)
        } else if let anchorX = defaults.object(forKey: SubtitleStyle.anchorXKey) as? Double,
                  let anchorY = defaults.object(forKey: SubtitleStyle.anchorYKey) as? Double,
                  anchorX.isFinite, anchorY.isFinite {
            let defaultWidth: CGFloat = 620
            let defaultHeight: CGFloat = SubtitleFrameGeometry.defaultHeight
            prefs.frame = CGRect(
                x: CGFloat(anchorX) - defaultWidth / 2,
                y: CGFloat(anchorY),
                width: defaultWidth,
                height: defaultHeight
            )
        }
        return prefs
    }

    func save(to defaults: UserDefaults = .standard) {
        defaults.set(Self.clampFontSize(fontSize), forKey: SubtitleStyle.fontSizeKey)
        defaults.set(Self.clampOpacity(backgroundOpacity), forKey: SubtitleStyle.opacityKey)
        defaults.set(backdropStyle.rawValue, forKey: SubtitleStyle.backdropStyleKey)
        defaults.set(displayMode.rawValue, forKey: SubtitleStyle.displayModeKey)
        defaults.set(autoShowOnSystemAudio, forKey: SubtitleStyle.autoShowSystemKey)
        defaults.set(hideInScreenShare, forKey: SubtitleStyle.hideInScreenShareKey)
        // Sync legacy keys so older versions remain compatible.
        defaults.set(displayMode != .sourceOnly, forKey: SubtitleStyle.translationKey)
        defaults.set(backdropStyle == .textOnly ? "text" : "box", forKey: SubtitleStyle.backgroundKey)
        if let frame,
           frame.origin.x.isFinite, frame.origin.y.isFinite,
           frame.size.width.isFinite, frame.size.height.isFinite {
            defaults.set(Double(frame.origin.x), forKey: SubtitleStyle.frameXKey)
            defaults.set(Double(frame.origin.y), forKey: SubtitleStyle.frameYKey)
            defaults.set(Double(frame.size.width), forKey: SubtitleStyle.frameWidthKey)
            defaults.set(Double(frame.size.height), forKey: SubtitleStyle.frameHeightKey)
            defaults.set(Double(frame.midX), forKey: SubtitleStyle.anchorXKey)
            defaults.set(Double(frame.minY), forKey: SubtitleStyle.anchorYKey)
        } else {
            defaults.removeObject(forKey: SubtitleStyle.frameXKey)
            defaults.removeObject(forKey: SubtitleStyle.frameYKey)
            defaults.removeObject(forKey: SubtitleStyle.frameWidthKey)
            defaults.removeObject(forKey: SubtitleStyle.frameHeightKey)
        }
    }
}

/// OptionSet representing active edges during 8-way borderless window resizing.
struct SubtitleResizeEdge: OptionSet, Hashable {
    let rawValue: Int
    static let left = SubtitleResizeEdge(rawValue: 1 << 0)
    static let right = SubtitleResizeEdge(rawValue: 1 << 1)
    static let bottom = SubtitleResizeEdge(rawValue: 1 << 2)
    static let top = SubtitleResizeEdge(rawValue: 1 << 3)
}

/// Pure geometry helpers for borderless window hit-testing, 8-way resizing, and multi-display clamping.
enum SubtitleFrameGeometry {
    static let minSize = CGSize(width: 300, height: 92)
    static let defaultHeight: CGFloat = 168
    static let screenMargin: CGFloat = 12

    static func defaultFrame(in visibleFrame: CGRect) -> CGRect {
        let width = min(740, max(minSize.width, (visibleFrame.width * 0.54).rounded()))
        let height = min(defaultHeight, max(minSize.height, visibleFrame.height - 40))
        let x = (visibleFrame.midX - width / 2).rounded()
        let y = (visibleFrame.minY + 68).rounded()
        return clamp(CGRect(x: x, y: y, width: width, height: height), to: [visibleFrame], fallback: visibleFrame)
    }

    static func maxSize(in visibleFrame: CGRect) -> CGSize {
        CGSize(
            width: max(minSize.width, visibleFrame.width - screenMargin * 2),
            height: max(minSize.height, visibleFrame.height - screenMargin * 2)
        )
    }

    /// Hit-tests `point` (in view bounds coordinates where origin is bottom-left in AppKit) for resize edges.
    static func hitTestEdge(
        point: CGPoint,
        in bounds: CGRect,
        edgeThickness: CGFloat = 8,
        cornerThickness: CGFloat = 14
    ) -> SubtitleResizeEdge {
        guard bounds.contains(point) else { return [] }
        let distLeft = point.x - bounds.minX
        let distRight = bounds.maxX - point.x
        let distBottom = point.y - bounds.minY
        let distTop = bounds.maxY - point.y

        let nearLeftCorner = distLeft <= cornerThickness
        let nearRightCorner = distRight <= cornerThickness
        let nearBottomCorner = distBottom <= cornerThickness
        let nearTopCorner = distTop <= cornerThickness

        if nearLeftCorner && nearBottomCorner { return [.left, .bottom] }
        if nearRightCorner && nearBottomCorner { return [.right, .bottom] }
        if nearLeftCorner && nearTopCorner { return [.left, .top] }
        if nearRightCorner && nearTopCorner { return [.right, .top] }

        var edge: SubtitleResizeEdge = []
        if distLeft <= edgeThickness { edge.insert(.left) }
        else if distRight <= edgeThickness { edge.insert(.right) }
        if distBottom <= edgeThickness { edge.insert(.bottom) }
        else if distTop <= edgeThickness { edge.insert(.top) }
        return edge
    }

    /// Computes a new frame from a drag delta in screen coordinates (bottom-left origin), keeping opposite edges anchored.
    static func resizedFrame(
        from startFrame: CGRect,
        edge: SubtitleResizeEdge,
        delta: CGVector,
        minSize: CGSize = SubtitleFrameGeometry.minSize,
        maxSize: CGSize? = nil,
        visibleFrame: CGRect? = nil
    ) -> CGRect {
        guard !edge.isEmpty else { return startFrame }
        let limitMax = maxSize ?? visibleFrame.map(Self.maxSize(in:)) ?? CGSize(width: 3000, height: 2000)
        var minX = startFrame.minX
        var maxX = startFrame.maxX
        var minY = startFrame.minY
        var maxY = startFrame.maxY

        if edge.contains(.left) {
            var proposedMinX = startFrame.minX + delta.dx
            if let visibleFrame { proposedMinX = max(visibleFrame.minX, proposedMinX) }
            let width = min(limitMax.width, max(minSize.width, maxX - proposedMinX))
            minX = maxX - width
        } else if edge.contains(.right) {
            var proposedMaxX = startFrame.maxX + delta.dx
            if let visibleFrame { proposedMaxX = min(visibleFrame.maxX, proposedMaxX) }
            let width = min(limitMax.width, max(minSize.width, proposedMaxX - minX))
            maxX = minX + width
        }

        if edge.contains(.bottom) {
            var proposedMinY = startFrame.minY + delta.dy
            if let visibleFrame { proposedMinY = max(visibleFrame.minY, proposedMinY) }
            let height = min(limitMax.height, max(minSize.height, maxY - proposedMinY))
            minY = maxY - height
        } else if edge.contains(.top) {
            var proposedMaxY = startFrame.maxY + delta.dy
            if let visibleFrame { proposedMaxY = min(visibleFrame.maxY, proposedMaxY) }
            let height = min(limitMax.height, max(minSize.height, proposedMaxY - minY))
            maxY = minY + height
        }

        return CGRect(
            x: minX.rounded(),
            y: minY.rounded(),
            width: (maxX - minX).rounded(),
            height: (maxY - minY).rounded()
        )
    }

    /// Clamps `frame` onto the screen containing its center (or largest overlap), falling back safely if disconnected.
    static func clamp(_ frame: CGRect, to screens: [CGRect], fallback: CGRect) -> CGRect {
        let center = CGPoint(x: frame.midX, y: frame.midY)
        let targetScreen: CGRect
        if let containing = screens.first(where: { $0.contains(center) }) {
            targetScreen = containing
        } else {
            var bestScreen: CGRect?
            var bestArea: CGFloat = 0
            for candidate in screens {
                let overlap = candidate.intersection(frame)
                guard !overlap.isNull, overlap.width > 0, overlap.height > 0 else { continue }
                let area = overlap.width * overlap.height
                if area > bestArea {
                    bestArea = area
                    bestScreen = candidate
                }
            }
            targetScreen = bestScreen ?? fallback
        }

        let effectiveMinW = min(minSize.width, max(1, targetScreen.width))
        let effectiveMinH = min(minSize.height, max(1, targetScreen.height))
        let maxW = max(effectiveMinW, targetScreen.width)
        let maxH = max(effectiveMinH, targetScreen.height)
        let width = min(maxW, max(effectiveMinW, frame.width))
        let height = min(maxH, max(effectiveMinH, frame.height))
        let x = max(targetScreen.minX, min(frame.minX, targetScreen.maxX - width))
        let y = max(targetScreen.minY, min(frame.minY, targetScreen.maxY - height))
        return CGRect(x: x.rounded(), y: y.rounded(), width: width.rounded(), height: height.rounded())
    }

    /// Smooth top text padding that increases monotonically from 12 pt at minHeight (92 pt) to 36 pt,
    /// avoiding abrupt jumps when dragging height.
    static func topTextPadding(forPanelHeight height: CGFloat) -> CGFloat {
        let extra = max(0, height - minSize.height)
        return min(36, (12 + extra * 0.45).rounded())
    }
}

/// Lightweight input record decoupling subtitle building from AppModel/SwiftUI.
struct SubtitleRowInput: Equatable {
    let text: String
    let translation: String
    let isBreak: Bool
}

struct SubtitleDisplayEntry: Equatable {
    let source: String
    let translation: String

    var isEmpty: Bool { source.isEmpty && translation.isEmpty }
}

struct SubtitleContentSnapshot: Equatable {
    let previous: SubtitleDisplayEntry?
    let current: SubtitleDisplayEntry?

    var isEmpty: Bool {
        (previous?.isEmpty ?? true) && (current?.isEmpty ?? true)
    }
}

/// Selects the previous + current subtitle entries for the active display mode in O(1) reverse scan.
enum SubtitleContentBuilder {
    static func build(
        rows: [SubtitleRowInput],
        partial: String,
        displayMode: SubtitleDisplayMode
    ) -> SubtitleContentSnapshot {
        build(count: rows.count, rowAt: { rows[$0] }, partial: partial, displayMode: displayMode)
    }

    /// Reverse-scans rows lazily and stops as soon as the needed recent entries (1 or 2) are found.
    static func build(
        count: Int,
        rowAt: (Int) -> SubtitleRowInput,
        partial: String,
        displayMode: SubtitleDisplayMode
    ) -> SubtitleContentSnapshot {
        let cleanPartial = partial.trimmingCharacters(in: .whitespacesAndNewlines)
        let usesPartial = !cleanPartial.isEmpty && displayMode != .translationOnly
        let neededFromRows = usesPartial ? 1 : 2

        var latestReversed: [SubtitleDisplayEntry] = []
        latestReversed.reserveCapacity(neededFromRows)

        if count > 0 {
            var index = count - 1
            while index >= 0 && latestReversed.count < neededFromRows {
                let row = rowAt(index)
                index -= 1
                guard !row.isBreak else { continue }
                switch displayMode {
                case .bilingual:
                    let src = row.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    let trans = row.translation.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !src.isEmpty || !trans.isEmpty {
                        latestReversed.append(SubtitleDisplayEntry(source: src, translation: trans))
                    }
                case .sourceOnly:
                    let src = row.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !src.isEmpty {
                        latestReversed.append(SubtitleDisplayEntry(source: src, translation: ""))
                    }
                case .translationOnly:
                    let trans = row.translation.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trans.isEmpty {
                        latestReversed.append(SubtitleDisplayEntry(source: "", translation: trans))
                    }
                }
            }
        }

        if usesPartial {
            return SubtitleContentSnapshot(
                previous: latestReversed.first,
                current: SubtitleDisplayEntry(source: cleanPartial, translation: "")
            )
        }
        let current = latestReversed.first
        let previous = latestReversed.count >= 2 ? latestReversed[1] : nil
        return SubtitleContentSnapshot(previous: previous, current: current)
    }
}

/// CoreText line wrapper and vertical height-driven line allocator for live subtitles.
enum SubtitleLayout {
    static let lineGap: CGFloat = 2
    static let entryGap: CGFloat = 6

    struct StyledLine: Equatable {
        enum Role: Equatable {
            case previousSource
            case previousTranslation
            case currentSource
            case currentTranslation
            case placeholder

            var isPrevious: Bool {
                self == .previousSource || self == .previousTranslation
            }
        }

        let text: String
        let role: Role
        let fontSize: Double
        let lineHeight: CGFloat
    }

    private struct CacheKey: Hashable {
        let text: String
        let sizeTenths: Int
        let weightRaw: Int
        let widthInt: Int
        let limit: Int
    }

    private static let cacheLock = NSLock()
    private static var cache: [CacheKey: [String]] = [:]

    static func lineHeight(for fontSize: Double, weight: NSFont.Weight = .medium) -> CGFloat {
        let font = NSFont.systemFont(ofSize: CGFloat(fontSize), weight: weight) as CTFont
        let metricsHeight = ceil(CTFontGetAscent(font) + CTFontGetDescent(font) + CTFontGetLeading(font) + 4)
        return max(ceil(CGFloat(fontSize) * 1.42), metricsHeight)
    }

    /// Wraps `raw` with CoreText and keeps the newest `lines` lines (tail window) so newly streamed words never clip out.
    static func tail(
        of raw: String,
        fontSize: Double,
        weight: NSFont.Weight = .medium,
        width: CGFloat,
        lines limit: Int
    ) -> [String] {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let safeWidth = max(80, width)
        guard !text.isEmpty, limit > 0 else { return [] }
        let weightKey = weight == .semibold ? 2 : weight == .medium ? 1 : 0
        let key = CacheKey(
            text: text,
            sizeTenths: Int((fontSize * 10).rounded()),
            weightRaw: weightKey,
            widthInt: Int(safeWidth.rounded()),
            limit: limit
        )

        cacheLock.lock()
        if let cached = cache[key] {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        let font = NSFont.systemFont(ofSize: CGFloat(fontSize), weight: weight)
        let attributed = NSAttributedString(string: text, attributes: [.font: font])
        let setter = CTFramesetterCreateWithAttributedString(attributed as CFAttributedString)
        let path = CGPath(rect: CGRect(x: 0, y: 0, width: safeWidth, height: 1_000_000), transform: nil)
        let frame = CTFramesetterCreateFrame(setter, CFRange(location: 0, length: 0), path, nil)
        let source = text as NSString
        let wrapped = (CTFrameGetLines(frame) as? [CTLine] ?? []).map { line -> String in
            let range = CTLineGetStringRange(line)
            return source.substring(with: NSRange(location: range.location, length: range.length))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { !$0.isEmpty }
        let result = wrapped.isEmpty ? [text] : Array(wrapped.suffix(limit))

        cacheLock.lock()
        if cache.count > 64 { cache.removeAll() }
        cache[key] = result
        cacheLock.unlock()
        return result
    }

    /// Latin text needs a space between the finished sentence and the one being recognised; CJK does not.
    static func join(_ finished: String, _ partial: String) -> String {
        guard let last = finished.unicodeScalars.last, let first = partial.unicodeScalars.first else {
            return finished + partial
        }
        func latin(_ scalar: Unicode.Scalar) -> Bool {
            scalar.isASCII && !CharacterSet.whitespacesAndNewlines.contains(scalar)
        }
        return latin(last) && latin(first) ? finished + " " + partial : finished + partial
    }

    /// Allocates lines dynamically to fill `availableHeight`, giving priority to the current sentence
    /// and showing the previous sentence above it whenever vertical room allows.
    static func layoutLines(
        snapshot: SubtitleContentSnapshot,
        placeholder: String,
        fontSize: Double,
        width: CGFloat,
        availableHeight: CGFloat
    ) -> [StyledLine] {
        let currentSourceSize = fontSize
        let currentTranslationSize = max(13, fontSize * SubtitleStyle.translationScale)
        let previousSourceSize = max(12, fontSize * SubtitleStyle.previousScale)
        let previousTranslationSize = max(12, currentTranslationSize * SubtitleStyle.previousScale)

        let curSrcLH = lineHeight(for: currentSourceSize, weight: .medium)
        let curTransLH = lineHeight(for: currentTranslationSize, weight: .semibold)
        let prevSrcLH = lineHeight(for: previousSourceSize, weight: .regular)
        let prevTransLH = lineHeight(for: previousTranslationSize, weight: .medium)

        let safeHeight = max(min(curSrcLH, curTransLH), availableHeight)

        if snapshot.isEmpty {
            let phSize = max(13, fontSize * 0.78)
            let phLineHeight = lineHeight(for: phSize, weight: .regular)
            let maxLines = max(1, Int(floor((safeHeight + lineGap) / (phLineHeight + lineGap))))
            return tail(of: placeholder, fontSize: phSize, weight: .regular, width: width, lines: maxLines)
                .map { StyledLine(text: $0, role: .placeholder, fontSize: phSize, lineHeight: phLineHeight) }
        }

        var currentLines: [StyledLine] = []

        if let cur = snapshot.current {
            let hasSrc = !cur.source.isEmpty
            let hasTrans = !cur.translation.isEmpty

            if hasSrc && hasTrans {
                let allSrc = tail(of: cur.source, fontSize: currentSourceSize, weight: .medium, width: width, lines: 12)
                let allTrans = tail(of: cur.translation, fontSize: currentTranslationSize, weight: .semibold, width: width, lines: 12)

                let maxTotalBudget = safeHeight
                if curSrcLH + curTransLH + lineGap <= maxTotalBudget {
                    let desiredSrcH = CGFloat(allSrc.count) * curSrcLH + CGFloat(max(0, allSrc.count - 1)) * lineGap
                    let desiredTransH = CGFloat(allTrans.count) * curTransLH + CGFloat(max(0, allTrans.count - 1)) * lineGap

                    let srcBudget: CGFloat
                    let transBudget: CGFloat
                    if desiredSrcH + desiredTransH + lineGap <= maxTotalBudget {
                        srcBudget = desiredSrcH
                        transBudget = desiredTransH
                    } else {
                        // Start with 55% translation / 45% source, then flow any unused height to the longer lane.
                        let available = maxTotalBudget - lineGap
                        let baseTrans = max(curTransLH, available * 0.55)
                        let baseSrc = max(curSrcLH, available - baseTrans)

                        if desiredSrcH < baseSrc {
                            srcBudget = max(curSrcLH, desiredSrcH)
                            transBudget = min(desiredTransH, max(curTransLH, available - srcBudget))
                        } else if desiredTransH < baseTrans {
                            transBudget = max(curTransLH, desiredTransH)
                            srcBudget = min(desiredSrcH, max(curSrcLH, available - transBudget))
                        } else {
                            transBudget = baseTrans
                            srcBudget = baseSrc
                        }
                    }

                    let srcCount = max(1, Int(floor((srcBudget + lineGap) / (curSrcLH + lineGap))))
                    let transCount = max(1, Int(floor((transBudget + lineGap) / (curTransLH + lineGap))))
                    let keptSrc = Array(allSrc.suffix(srcCount))
                    let keptTrans = Array(allTrans.suffix(transCount))
                    currentLines.append(contentsOf: keptSrc.map {
                        StyledLine(text: $0, role: .currentSource, fontSize: currentSourceSize, lineHeight: curSrcLH)
                    })
                    currentLines.append(contentsOf: keptTrans.map {
                        StyledLine(text: $0, role: .currentTranslation, fontSize: currentTranslationSize, lineHeight: curTransLH)
                    })
                } else {
                    if let lastTrans = allTrans.last {
                        currentLines.append(StyledLine(text: lastTrans, role: .currentTranslation, fontSize: currentTranslationSize, lineHeight: curTransLH))
                    } else if let lastSrc = allSrc.last {
                        currentLines.append(StyledLine(text: lastSrc, role: .currentSource, fontSize: currentSourceSize, lineHeight: curSrcLH))
                    }
                }
            } else if hasTrans {
                let maxLines = max(1, Int(floor((safeHeight + lineGap) / (curTransLH + lineGap))))
                let kept = tail(of: cur.translation, fontSize: currentTranslationSize, weight: .semibold, width: width, lines: maxLines)
                currentLines.append(contentsOf: kept.map {
                    StyledLine(text: $0, role: .currentTranslation, fontSize: currentTranslationSize, lineHeight: curTransLH)
                })
            } else if hasSrc {
                let maxLines = max(1, Int(floor((safeHeight + lineGap) / (curSrcLH + lineGap))))
                let kept = tail(of: cur.source, fontSize: currentSourceSize, weight: .medium, width: width, lines: maxLines)
                currentLines.append(contentsOf: kept.map {
                    StyledLine(text: $0, role: .currentSource, fontSize: currentSourceSize, lineHeight: curSrcLH)
                })
            }
        }

        let usedHeight = blockHeight(of: currentLines)

        // Fill remaining vertical room above current entry with the previous entry (dimmed) so transitions feel smooth.
        var previousLines: [StyledLine] = []
        if let prev = snapshot.previous, !prev.isEmpty {
            let remaining = safeHeight - usedHeight - (currentLines.isEmpty ? 0 : entryGap)
            if remaining >= min(prevSrcLH, prevTransLH) {
                var budget = remaining
                var prevTransLines: [StyledLine] = []
                var prevSrcLines: [StyledLine] = []

                if !prev.translation.isEmpty && budget >= prevTransLH {
                    let cap = min(2, max(1, Int(floor((budget + lineGap) / (prevTransLH + lineGap)))))
                    let wrapped = tail(of: prev.translation, fontSize: previousTranslationSize, weight: .medium, width: width, lines: cap)
                    prevTransLines = wrapped.map {
                        StyledLine(text: $0, role: .previousTranslation, fontSize: previousTranslationSize, lineHeight: prevTransLH)
                    }
                    let used = blockHeight(of: prevTransLines)
                    budget -= used + (prevTransLines.isEmpty ? 0 : lineGap)
                }

                if !prev.source.isEmpty && budget >= prevSrcLH {
                    let cap = min(2, max(1, Int(floor((budget + lineGap) / (prevSrcLH + lineGap)))))
                    let wrapped = tail(of: prev.source, fontSize: previousSourceSize, weight: .regular, width: width, lines: cap)
                    prevSrcLines = wrapped.map {
                        StyledLine(text: $0, role: .previousSource, fontSize: previousSourceSize, lineHeight: prevSrcLH)
                    }
                }

                previousLines.append(contentsOf: prevSrcLines)
                previousLines.append(contentsOf: prevTransLines)
            }
        }

        return previousLines + currentLines
    }

    static func blockHeight(of lines: [StyledLine]) -> CGFloat {
        guard !lines.isEmpty else { return 0 }
        var total: CGFloat = 0
        for (idx, line) in lines.enumerated() {
            total += line.lineHeight
            if idx + 1 < lines.count {
                let next = lines[idx + 1]
                let transitionsEntry = line.role.isPrevious && !next.role.isPrevious
                total += transitionsEntry ? entryGap : lineGap
            }
        }
        return total
    }
}
