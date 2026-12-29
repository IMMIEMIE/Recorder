import AppKit
import SwiftUI

private enum TranscriptTarget { case end }

private struct TranscriptPosition: Equatable {
    let top: CGFloat
    let bottomGap: CGFloat
}

/// Keep the backing array visible to SwiftUI diffing, including same-ID changes to the row value.
private struct TranscriptRows: RandomAccessCollection {
    struct Element: Identifiable {
        let item: Transcript
        let startsSegment: Bool
        let nextSameSegmentSeconds: Double?
        var id: String { item.id }
    }

    let items: [Transcript]
    var startIndex: Int { items.startIndex }
    var endIndex: Int { items.endIndex }
    subscript(index: Int) -> Element {
        let item = items[index]
        let nextSeconds: Double? = {
            var nextIndex = index + 1
            while nextIndex < items.count {
                let candidate = items[nextIndex]
                if candidate.segment != item.segment { return nil }
                if !candidate.isBreak { return candidate.seconds }
                nextIndex += 1
            }
            return nil
        }()
        return Element(
            item: item,
            startsSegment: index > 0 && item.segment != items[index - 1].segment,
            nextSameSegmentSeconds: nextSeconds
        )
    }
}

struct TranscriptList: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var player: SessionAudioPlayer
    @ObservedObject private var interface = InterfaceLanguageSettings.shared
    let accent: Color
    @State private var followLatest = true
    @State private var newBelow = false
    @State private var hoveredRowID: String?

    init(model: AppModel, accent: Color) {
        self.model = model
        self.accent = accent
        self._player = ObservedObject(wrappedValue: model.sessionAudioPlayer)
    }

    var body: some View {
        ScrollViewReader { proxy in
            GeometryReader { viewport in
                ScrollView {
                    rows.padding(30)
                        .background(GeometryReader { content in
                            let frame = content.frame(in: .named("transcript"))
                            let position = TranscriptPosition(top: frame.minY, bottomGap: frame.maxY - viewport.size.height)
                            Color.clear.onChange(of: position, initial: true) { previous, current in
                                if current.bottomGap <= 48 {
                                    followLatest = true
                                    newBelow = false
                                } else if abs(current.top - previous.top) > 0.5 {
                                    followLatest = false
                                }
                            }
                        })
                }
                .coordinateSpace(name: "transcript")
                .onChange(of: model.partial) { _, _ in keepLatest(proxy) }
                .onChange(of: model.finalText.count) { _, _ in keepLatest(proxy) }
                .onChange(of: model.translationTick) { _, _ in keepLatest(proxy) }
                .onChange(of: model.viewedSession?.id ?? model.activeSessionID, initial: true) { _, _ in
                    jumpToLatest(proxy)
                }
                .overlay(alignment: .bottomTrailing) {
                    if !followLatest {
                        Button { jumpToLatest(proxy) } label: {
                            Label(newBelow ? "有新内容" : "回到底部", systemImage: "arrow.down")
                        }
                        .buttonStyle(.borderedProminent).buttonBorderShape(.capsule).tint(accent)
                        .keyboardShortcut(.downArrow, modifiers: .command)
                        .help("回到最新文字，并恢复自动跟随（⌘↓）")
                        .padding(.trailing, 28).padding(.bottom, 16)
                    }
                }
            }
        }
    }

    private var rows: some View {
        let items = model.displayedTranscripts
        return LazyVStack(alignment: .leading, spacing: 24) {
            if items.isEmpty && (model.partial.isEmpty || model.viewedSession != nil) {
                VStack(spacing: 18) {
                    Image(systemName: "waveform.circle").font(.system(size: 62, weight: .ultraLight)).foregroundStyle(accent.opacity(0.55))
                    Text(emptyMessage).font(.system(size: 15)).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity).padding(.vertical, 80)
            }
            ForEach(TranscriptRows(items: items)) { row in
                let item = row.item
                VStack(alignment: .leading, spacing: 24) {
                    if row.startsSegment {
                        SessionMarker(text: interface.string("继续录制") + (model.segmentStart(item.segment).map { " " + SessionExport.stamp($0, zone: .current) } ?? ""))
                    }
                    if let marker = item.languages.switchMarker { SessionMarker(text: interface.localizeMessage(marker)) }
                    if item.isBreak {
                        SessionMarker(text: interface.string(SessionExport.breakMarker))
                    } else {
                        transcriptLine(item, nextSameSegmentSeconds: row.nextSameSegmentSeconds)
                    }
                }
            }
            if !model.partial.isEmpty && model.viewedSession == nil {
                VStack(alignment: .leading, spacing: 8) {
                    Text("识别中").font(.caption2).foregroundStyle(accent)
                    Text(model.partial).modifier(DesignType(.source)).lineSpacing(7).foregroundStyle(DesignTokens.onSurfaceVariant.opacity(DesignTokens.draftOpacity))
                }.padding(18).frame(maxWidth: .infinity, alignment: .leading).background(accent.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
            }
            Color.clear.frame(height: 1).id(TranscriptTarget.end)
        }
    }

    private var emptyMessage: LocalizedStringKey {
        if player.timeline != nil && !model.sessionLocked {
            return "此会话仅包含录音，没有转写文字"
        }
        if model.viewedSession != nil { return "此会话没有文字" }
        return model.recording ? "正在聆听…" : "点击开始转写"
    }

    private func isRowActivePlaying(_ item: Transcript, nextSameSegmentSeconds: Double?) -> Bool {
        guard !model.sessionLocked, (player.isPlaying || player.currentTimeMs > 0),
              let pos = player.timeline?.segmentPosition(at: player.currentTimeMs),
              pos.segmentIndex == item.segment else { return false }
        let startMs = Int64((item.seconds * 1000.0).rounded())
        let endMs = nextSameSegmentSeconds.map { Int64(($0 * 1000.0).rounded()) } ?? Int64.max
        return pos.offsetMs >= startMs && pos.offsetMs < endMs
    }

    private func copyRow(_ item: Transcript) {
        let text = [item.text, item.translation].filter { !$0.isEmpty }.joined(separator: "\n")
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @ViewBuilder
    private func transcriptLine(_ item: Transcript, nextSameSegmentSeconds: Double?) -> some View {
        let seekable = !model.sessionLocked && !item.isBreak && (player.timeline?.hasAudio(forSegment: item.segment) == true)
        let activePlaying = seekable && isRowActivePlaying(item, nextSameSegmentSeconds: nextSameSegmentSeconds)
        let hovered = hoveredRowID == item.id

        let lineContent = HStack(alignment: .top, spacing: 18) {
            VStack(spacing: 4) {
                Text(String(format: "%02d:%02d", Int(item.seconds) / 60, Int(item.seconds) % 60))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(activePlaying ? accent : Color.secondary.opacity(0.65))
                if seekable && (hovered || activePlaying) {
                    Image(systemName: activePlaying && player.isPlaying ? "waveform" : "play.fill")
                        .font(.system(size: 9))
                        .foregroundStyle(accent)
                }
            }
            .frame(width: 38)
            .padding(.top, 6)

            VStack(alignment: .leading, spacing: 6) {
                if item.incomplete { Text("此段内容可能不完整").font(.caption2).foregroundStyle(DesignTokens.slow) }
                else if !item.sourceDone { Text("识别中…").font(.caption2).foregroundStyle(.secondary) }
                // Refresh the selectable AppKit text when a revision replaces its contents.
                // The surrounding transcript row retains its ID and scroll position.
                let speakerPrefix = item.languages.speaker == "unknown" ? interface.string("未识别：") : item.languages.speakerPrefix
                if !item.text.isEmpty {
                    if seekable {
                        Text(speakerPrefix + item.text)
                            .modifier(DesignType(item.translation.isEmpty ? .translation : .source))
                            .foregroundStyle(item.translation.isEmpty ? DesignTokens.onSurface : DesignTokens.onSurfaceVariant)
                            .lineSpacing(7)
                            .id(item.text)
                    } else {
                        Text(speakerPrefix + item.text)
                            .modifier(DesignType(item.translation.isEmpty ? .translation : .source))
                            .foregroundStyle(item.translation.isEmpty ? DesignTokens.onSurface : DesignTokens.onSurfaceVariant)
                            .lineSpacing(7)
                            .textSelection(.enabled)
                            .id(item.text)
                    }
                }
                let translation = item.translation
                if !translation.isEmpty {
                    if seekable {
                        Text((item.text.isEmpty ? speakerPrefix : "") + translation)
                            .modifier(DesignType(.translation))
                            .lineSpacing(5)
                            .foregroundStyle(DesignTokens.onSurface)
                            .id(translation)
                    } else {
                        Text((item.text.isEmpty ? speakerPrefix : "") + translation)
                            .modifier(DesignType(.translation))
                            .lineSpacing(5)
                            .foregroundStyle(DesignTokens.onSurface)
                            .textSelection(.enabled)
                            .id(translation)
                    }
                } else if item.translating {
                    Text("翻译中…").font(.caption).foregroundStyle(.tertiary)
                }
                if model.canReplay(item) {
                    HStack {
                        Spacer()
                        Button { model.replay(item) } label: {
                            Label(model.replayingTranscriptID == item.id ? "停止" : "播放译音",
                                  systemImage: model.replayingTranscriptID == item.id ? "stop.fill" : "play.fill")
                        }.buttonStyle(.borderless).font(.caption)
                            .help("重播此段译音；停止本次自动译音，字幕继续更新")
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)

            if seekable && hovered {
                Button { copyRow(item) } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .padding(.top, 4)
                .help("复制此段文字")
                .accessibilityLabel("复制此段文字")
            }
        }

        if seekable {
            lineContent
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(activePlaying ? accent.opacity(0.08) : (hovered ? accent.opacity(0.04) : .clear))
                )
                .contentShape(Rectangle())
                .onHover { isHovering in
                    if isHovering { hoveredRowID = item.id }
                    else if hoveredRowID == item.id { hoveredRowID = nil }
                }
                .onTapGesture {
                    model.seekAudio(to: item)
                }
                .contextMenu {
                    Button("播放此处录音") { model.seekAudio(to: item) }
                    Button("复制此段文字") { copyRow(item) }
                }
                .help("点击跳转到此处录音位置播放；右键可复制文字")
        } else {
            lineContent
                .contextMenu {
                    Button("复制此段文字") { copyRow(item) }
                }
        }
    }

    private func keepLatest(_ proxy: ScrollViewProxy) {
        guard model.viewedSession == nil else { return }
        if followLatest {
            proxy.scrollTo(TranscriptTarget.end, anchor: .bottom)
        } else if !model.finalText.isEmpty || !model.partial.isEmpty {
            newBelow = true
        }
    }

    private func jumpToLatest(_ proxy: ScrollViewProxy) {
        followLatest = true
        newBelow = false
        proxy.scrollTo(TranscriptTarget.end, anchor: .bottom)
    }
}
