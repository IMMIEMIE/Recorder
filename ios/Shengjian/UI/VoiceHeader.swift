import SwiftUI

struct VoiceHeader: View {
    let model: RecorderModel
    @Environment(\.verticalSizeClass) private var heightClass
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Namespace private var selection

    var body: some View {
        let compact = heightClass == .compact
        let layout = compact ? AnyLayout(HStackLayout(spacing: 16)) : AnyLayout(VStackLayout(spacing: 4))
        layout {
            if !model.readingOther {
                picker.frame(maxWidth: compact ? 300 : .infinity)
            }
            if model.dialogue && !model.readingOther {
                modeOptions
            } else {
                sessionHeader
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 4)
        .frame(maxWidth: compact ? .infinity : 620)
    }

    private var picker: some View {
        HStack(spacing: 0) {
            mode(duo: false)
            mode(duo: true)
        }
        .padding(3)
        .glassEffect()
        .animation(reduced ? nil : .snappy(duration: 0.24), value: model.dialogue)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(tr("graph_voice"))
        .accessibilityIdentifier("voice.mode")
        .disabled(model.finishing || model.preparing || model.testing || model.watchTalk.active)
    }

    private func mode(duo: Bool) -> some View {
        let selected = model.dialogue == duo
        let title = tr(duo ? "graph_dual" : "graph_single")
        return Button {
            model.navigate(duo ? .dialogue : .translate)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: duo ? "person.2.fill" : "person.fill")
                Text(title).lineLimit(1).minimumScaleFactor(0.75)
            }
            .font(.headline)
            .foregroundStyle(selected ? .white : Color.jade)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background {
                if selected {
                    Capsule().fill(Color.deepJade.gradient)
                        .matchedGeometryEffect(id: "mode", in: selection)
                }
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityIdentifier(duo ? "voice.duo" : "voice.solo")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var sessionHeader: some View {
        HStack(spacing: 10) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    title.fixedSize()
                    Spacer(minLength: 0)
                    status.fixedSize()
                }
                VStack(alignment: .leading, spacing: 3) {
                    title
                    status
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if model.library.selectedID != nil {
                HStack(spacing: 0) {
                    Button {
                        model.library.selectedID = nil
                    } label: {
                        Label(tr("new_session"), systemImage: "square.and.pencil")
                            .frame(width: 44, height: 44).contentShape(.rect)
                    }
                    .disabled(model.preparing).accessibilityIdentifier("transcript.new")
                    SessionMenu(library: model.library)
                }
                .labelStyle(.iconOnly).glassEffect()
            }
        }
        .frame(minHeight: 44)
    }

    private var title: some View {
        Text(model.library.selected?.title ?? tr("new_session_title"))
            .font(heightClass == .compact ? .headline : .title3.bold()).lineLimit(1)
            .accessibilityAddTraits(.isHeader)
    }

    private var status: some View {
        HStack(spacing: 6) {
            Circle().fill(model.active ? Color.red : Color.jade).frame(width: 7, height: 7)
            Text(model.displayStatus).lineLimit(3)
            if model.active && !model.preparing {
                Text(model.startedAt, style: .timer).monospacedDigit().fixedSize()
            } else {
                Label(model.source.name, systemImage: model.source.symbol)
                    .padding(.leading, 6)
                    .accessibilityIdentifier("transcript.source")
            }
        }
        .font(.subheadline).foregroundStyle(.secondary)
    }

    @ViewBuilder private var modeOptions: some View {
        if UIDevice.current.userInterfaceIdiom == .phone {
            VStack(spacing: 4) {
                HStack(spacing: 8) {
                    modeButton(.face, title: "duo_face_mode", icon: "iphone")
                    modeButton(.watch, title: "duo_watch_mode", icon: "applewatch")
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel(tr("duo_mode"))
                if model.active && heightClass != .compact {
                    Text(tr("duo_switch_busy")).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func modeButton(_ mode: DialogueMode, title: String, icon: String) -> some View {
        let selected = model.dialogueMode == mode
        let linked = mode == .watch && model.watchTalk.reachable
        return Button { model.selectDialogueMode(mode) } label: {
            HStack(spacing: 6) {
                Image(systemName: icon)
                Text(tr(title)).lineLimit(1).minimumScaleFactor(0.75)
                if linked && !selected {
                    Text(tr("w_linked")).font(.caption2.bold())
                        .padding(.horizontal, 6).padding(.vertical, 3)
                        .background(.primary.opacity(0.1), in: .capsule)
                        .lineLimit(1).minimumScaleFactor(0.75)
                }
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(selected ? Color.jade : Color.secondary)
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(.rect)
            .overlay(alignment: .bottom) {
                if selected { Capsule().fill(Color.jade).frame(width: 34, height: 3) }
            }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(mode == .watch ? "dialogue.watch" : "dialogue.face")
        .accessibilityLabel(tr(title))
        .accessibilityValue(mode == .watch ? model.watchTalk.watchStatus.label : "")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .disabled(!model.canSwitchDialogueMode)
    }
}
