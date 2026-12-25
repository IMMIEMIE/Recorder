import SwiftUI

struct DialogueView: View {
    @Bindable var model: RecorderModel
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.verticalSizeClass) private var heightClass

    var body: some View {
        VStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                if heightClass == .compact {
                    HStack(spacing: 16) {
                        VoiceModePicker(model: model).frame(width: 180)
                        modeOptions.frame(width: 345)
                    }
                }
                VStack(spacing: 2) {
                    VoiceModePicker(model: model)
                    modeOptions
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.bottom, heightClass == .compact ? 2 : 8)
            .background(Color.sage.opacity(0.37).ignoresSafeArea(edges: .top))
            if model.usesWatch {
                WatchTalkView(model: model, talk: model.watchTalk)
            } else {
                faceToFace
            }
        }
        .background(Color.paper.ignoresSafeArea())
    }

    @ViewBuilder private var modeOptions: some View {
        if UIDevice.current.userInterfaceIdiom == .phone {
            VStack(spacing: 4) {
                HStack(spacing: 8) {
                    modeButton(.face, title: "duo_face_mode", icon: "person.2.fill")
                    modeButton(.watch, title: "duo_watch_mode", icon: "applewatch")
                }
                .frame(maxWidth: 390)
                .padding(.horizontal, 16)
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
            .foregroundStyle(selected ? Color.white : Color.jade)
            .frame(maxWidth: .infinity, minHeight: 40)
            .contentShape(.capsule)
            .glassEffect(.regular.tint(selected ? Color.deepJade : nil).interactive())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(mode == .watch ? "dialogue.watch" : "dialogue.face")
        .accessibilityLabel(tr(title))
        .accessibilityValue(mode == .watch ? model.watchTalk.watchStatus.label : "")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .disabled(!model.canSwitchDialogueMode)
    }

    private var faceToFace: some View {
        let rows = model.transcript.filter { $0.speaker != nil || !$0.marker.isEmpty }
        return VStack(spacing: 0) {
            DialoguePane(rows: rows, seat: "B", language: $model.options.b, other: model.options.a, model: model)
                .rotationEffect(.degrees(model.options.facing ? 180 : 0))
                .animation(reduced ? nil : .spring(duration: 0.42), value: model.options.facing)
                .background(Color.sage.opacity(0.37))
            GlassEffectContainer(spacing: 6) {
                HStack(spacing: 8) {
                    Button(tr("dialogue_swap"), systemImage: "arrow.up.arrow.down") { model.swap() }
                        .disabled(model.finishing || model.preparing).accessibilityIdentifier("dialogue.swap")
                    Button(tr(model.options.facing ? "dialogue_side_by_side" : "dialogue_face"), systemImage: "rotate.right") {
                        model.options.facing.toggle()
                    }.accessibilityIdentifier("dialogue.rotate")
                    RecordButton(model: model, compact: true)
                    SpeechToggle(model: model, compact: true)
                    Menu {
                        if model.playing {
                            Button(tr("stop_playback"), systemImage: "stop.fill") { model.stopPlayback() }
                        }
                        Button(tr("setup_service"), systemImage: "gearshape") { model.navigate(.settings) }
                        Button(tr("dialogue_exit"), systemImage: "rectangle.portrait.and.arrow.right") {
                            model.navigate(.translate)
                        }
                    } label: { Label(tr("more"), systemImage: "ellipsis") }
                }
                .buttonStyle(.glass).labelStyle(.iconOnly).controlSize(.large)
            }.padding(.vertical, 8)
            HStack(spacing: 10) {
                if !model.active { ServiceMenu(model: model) }
                Text(model.active ? model.displayStatus : tr(model.configuredHere ? "dialogue_start_full" : "setup_service"))
                    .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }.padding(.horizontal, 12)
            if model.tab == .dialogue && model.active && model.options.floating && !model.preparing {
                InlineCaptions(captions: model.captions)
                    .aspectRatio(8 / 3, contentMode: .fit).frame(maxHeight: 68)
                    .clipShape(.rect(cornerRadius: 12))
                    .overlay(alignment: .trailing) {
                        Button(tr("floating_subtitle"), systemImage: "pip.enter") { model.captions.open() }
                            .labelStyle(.iconOnly).buttonStyle(.glass)
                    }
            }
            SessionBanner(model: model)
            DialoguePane(rows: rows, seat: "A", language: $model.options.a, other: model.options.b, model: model)
        }
    }
}

private struct DialoguePane: View {
    let rows: [LiveRow]
    let seat: String
    @Binding var language: String
    let other: String
    let model: RecorderModel

    var body: some View {
        VStack(spacing: 6) {
            HStack {
                Menu {
                    LanguagePicker(title: tr("choose_language"), selection: $language, excluding: other)
                        .pickerStyle(.inline)
                } label: {
                    HStack(spacing: 7) {
                        Text(seat).font(.caption.bold()).frame(width: 24, height: 24)
                            .foregroundStyle(.white).background(Color.deepJade, in: .circle)
                        Text(languageName(language)).font(.headline)
                        Image(systemName: "chevron.down").font(.caption)
                    }
                }
                .disabled(model.finishing || model.preparing)
                .accessibilityIdentifier("dialogue." + seat)
                Spacer()
                if seat == "B" {
                    Label(tr(model.options.facing ? "dialogue_facing_tag" : "dialogue_same_dir_tag"), systemImage: "person.2")
                        .font(.caption).foregroundStyle(.secondary)
                } else { Text(tr("dialogue_mine")).font(.caption).foregroundStyle(.secondary) }
            }.padding(.horizontal, 20).padding(.top, 12)
            if rows.isEmpty {
                VStack(spacing: 6) {
                    VoiceTrace(level: model.level, live: model.active)
                        .frame(maxWidth: 156, maxHeight: 45)
                    Text(tr("dialogue_waiting", languageName(language)))
                        .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }.padding(.horizontal, 22).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                FollowScroll(rows: rows, trimmed: model.engine.trimmed && model.active) { row in
                    if row.speaker == seat {
                        Text(row.source).padding(10).background(Color.sage.opacity(0.7), in: .rect(cornerRadius: 16))
                            .frame(maxWidth: .infinity, alignment: .trailing).textSelection(.enabled)
                    } else if row.speaker == "unknown" {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(tr("dialogue_unknown")).font(.caption).foregroundStyle(.secondary)
                            Text(row.source).textSelection(.enabled)
                        }
                    } else {
                        Text(row.translation.isEmpty ? tr("dialogue_translating_partner") : row.translation)
                            .font(.title2.weight(.semibold)).textSelection(.enabled)
                    }
                }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
