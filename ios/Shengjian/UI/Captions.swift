import SwiftUI

struct FollowScroll<Row: View>: View {
    let rows: [LiveRow]
    let trimmed: Bool
    @ViewBuilder var row: (LiveRow) -> Row
    @State private var following = true
    @State private var userScrolling = false

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    if trimmed { CaptionMarker(text: tr("earlier_captions")) }
                    ForEach(rows) { item in
                        if !item.marker.isEmpty { CaptionMarker(text: item.marker) }
                        else {
                            if let name = item.languageSwitch { CaptionMarker(text: tr("marker_language_switched", name)) }
                            row(item)
                        }
                    }
                    Color.clear.frame(height: 1).id("caption-tail")
                }.padding(.horizontal, 18).padding(.top, 12)
            }
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .defaultScrollAnchor(.top, for: .alignment)
            .onScrollPhaseChange { _, phase, context in
                userScrolling = phase == .tracking || phase == .interacting || phase == .decelerating
                if phase == .idle { following = nearEnd(context.geometry) }
            }
            .onScrollGeometryChange(for: Bool.self, of: nearEnd) { _, atEnd in
                if userScrolling { following = atEnd }
            }
            .onChange(of: rows.last) {
                if following && !userScrolling { proxy.scrollTo("caption-tail", anchor: .bottom) }
            }
            .overlay(alignment: .bottom) {
                if !following {
                    Button(tr("latest"), systemImage: "arrow.down") {
                        following = true
                        withAnimation(.snappy) { proxy.scrollTo("caption-tail", anchor: .bottom) }
                    }.buttonStyle(.glass).padding(.bottom, 8)
                }
            }
        }
    }

    private func nearEnd(_ geometry: ScrollGeometry) -> Bool {
        geometry.contentSize.height - geometry.visibleRect.maxY < 45
    }
}

struct CaptionMarker: View {
    let text: String
    var body: some View {
        HStack {
            Rectangle().frame(height: 0.5)
            Text(text).font(.caption).multilineTextAlignment(.center).layoutPriority(1)
            Rectangle().frame(height: 0.5)
        }.foregroundStyle(.secondary)
    }
}

struct CaptionRow: View {
    let row: LiveRow
    let date: Date
    var onSeek: (() -> Void)? = nil
    let copy: (String) -> Void

    var body: some View {
        let draft = !row.committed && !row.incomplete
        let combined = [row.source, row.translation].filter { !$0.isEmpty }.joined(separator: "\n")
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(date, style: .time).monospacedDigit()
                if onSeek != nil && !draft {
                    Image(systemName: "play.circle")
                        .foregroundStyle(Color.jade)
                        .accessibilityHidden(true)
                }
                if let speaker = row.speaker {
                    Text(speaker == "unknown" ? tr("dialogue_unknown") : tr("dialogue_speaker", speaker))
                }
                if draft { Text(tr("transcribing")).foregroundStyle(Color.jade) }
                if row.incomplete { Image(systemName: "exclamationmark.triangle") }
            }.font(.caption.weight(.medium)).foregroundStyle(.secondary)
            if !row.translation.isEmpty {
                Text(row.translation).font(.title3.weight(.semibold)).lineSpacing(3)
            }
            if !row.source.isEmpty {
                Text(row.source).font(row.translation.isEmpty ? .title3 : .body)
                    .foregroundStyle(row.translation.isEmpty ? .primary : .secondary).lineSpacing(2)
            }
        }
        .opacity(draft ? 0.84 : 1)
        .padding(.horizontal, 10).padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(draft ? Color.sage.opacity(0.4) : .clear, in: .rect(cornerRadius: 12))
        .overlay(alignment: .leading) { if draft { Capsule().fill(Color.jade).frame(width: 3) } }
        .contentShape(Rectangle())
        .onTapGesture {
            guard !draft else { return }
            if let onSeek { onSeek() } else { copy(combined) }
        }
        .contextMenu {
            if let onSeek, !draft {
                Button(tr("audio_play_from_here"), systemImage: "play.fill") { onSeek() }
                Divider()
            }
            Button(tr("copy_text"), systemImage: "doc.on.doc") { copy(combined) }
            if !row.source.isEmpty { Button(tr("source_only")) { copy(row.source) } }
            if !row.translation.isEmpty { Button(tr("translation_only")) { copy(row.translation) } }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAction(named: Text(tr("copy_text"))) { copy(combined) }
    }
}
