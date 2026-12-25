import SwiftUI

struct TranscriptScreen: View {
    @Bindable var model: RecorderModel
    @State private var languageSheet = false
    @State private var copied = false
    @State private var copiedTask: Task<Void, Never>?
    @Environment(\.verticalSizeClass) private var heightClass

    var body: some View {
        let rows = model.transcript
        VStack(spacing: 0) {
            if !model.readingOther { VoiceModePicker(model: model) }
            sessionHeader
            SessionBanner(model: model)
            if model.readingOther {
                Button(tr("return_to_recording"), systemImage: "waveform") {
                    model.library.selectedID = model.library.recordingID
                    if model.dialogue { model.navigate(.dialogue) }
                }.buttonStyle(.glass).padding(.top, 8)
            }
            if model.active && model.options.floating && !model.preparing && !model.readingOther && model.tab == .translate {
                InlineCaptions(captions: model.captions)
                    .aspectRatio(8 / 3, contentMode: .fit).frame(maxHeight: 108)
                    .clipShape(.rect(cornerRadius: 14))
                    .overlay(alignment: .topTrailing) {
                        Button(tr("floating_subtitle"), systemImage: "pip.enter") { model.captions.open() }
                            .labelStyle(.iconOnly).buttonStyle(.glass).padding(6)
                    }
                    .padding(.top, 8)
            }
            if rows.isEmpty {
                welcome
            } else {
                FollowScroll(rows: rows, trimmed: model.active && !model.readingOther && model.engine.trimmed) { row in
                    CaptionRow(row: row, date: model.library.startDate(for: row)) { text in
                        UIPasteboard.general.string = text
                        copiedTask?.cancel()
                        copied = true
                        copiedTask = Task {
                            do { try await Task.sleep(for: .seconds(1.3)) } catch { return }
                            copied = false
                        }
                    }
                }
                .id(model.library.selectedID)
                .overlay(alignment: .top) {
                    if copied {
                        Label(tr("copy_row_copied"), systemImage: "checkmark")
                            .font(.footnote).padding(12).glassEffect().allowsHitTesting(false)
                    }
                }
            }
        }
        .background { PaperBackground() }
        .safeAreaInset(edge: .bottom, spacing: 0) { controls }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) { ServiceMenu(model: model) }
            ToolbarItemGroup(placement: .topBarTrailing) {
                if model.library.selectedID != nil {
                    Button(tr("new_session"), systemImage: "square.and.pencil") {
                        model.library.selectedID = nil
                    }.disabled(model.preparing).accessibilityIdentifier("transcript.new")
                    SessionMenu(library: model.library)
                } else {
                    Menu {
                        SourcePicker(model: model)
                        Toggle(tr("floating_subtitle"), systemImage: "pip", isOn: $model.options.floating)
                            .disabled(!model.captions.supported)
                        Button(tr("settings"), systemImage: "gearshape") { model.navigate(.settings) }
                    } label: { Image(systemName: "slider.horizontal.3") }
                    .accessibilityLabel(tr("more_actions"))
                }
            }
        }
        .sheet(isPresented: $languageSheet) {
            NavigationStack {
                List {
                    ForEach(LiveTranslateConfiguration.languages, id: \.0) { code, name in
                        Button {
                            model.change { $0.language = code }
                            languageSheet = false
                        } label: {
                            HStack {
                                Text(name).foregroundStyle(.primary)
                                Spacer()
                                if code == model.config.language { Image(systemName: "checkmark") }
                            }.contentShape(Rectangle())
                        }
                        .accessibilityIdentifier("target." + code)
                    }
                }.navigationTitle(tr("choose_language")).navigationBarTitleDisplayMode(.inline)
                    .toolbar { Button(tr("cancel"), systemImage: "xmark") { languageSheet = false } }
            }
            .presentationDetents([.height(490), .large])
        }
    }

    private var sessionHeader: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text(model.library.selected?.title ?? tr("new_session_title"))
                    .font(heightClass == .compact ? .headline : .title.bold()).lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                HStack(spacing: 6) {
                    Circle().fill(model.active ? Color.red : Color.jade).frame(width: 7, height: 7)
                    Text(model.displayStatus).font(.subheadline).lineLimit(3)
                }.foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if model.active && !model.preparing {
                Text(model.startedAt, style: .timer).monospacedDigit().font(.headline)
                    .foregroundStyle(Color.jade).multilineTextAlignment(.trailing).frame(width: 84)
            } else {
                Menu {
                    SourcePicker(model: model)
                    if !model.systemAvailable { Text(tr("err_system_audio_unsupported")) }
                } label: {
                    Label(model.source.name, systemImage: model.source.symbol)
                        .font(.subheadline.weight(.medium))
                }.buttonStyle(.glass).disabled(model.active).accessibilityIdentifier("audio.source")
            }
        }.padding(.horizontal, 22).padding(.vertical, heightClass == .compact ? 2 : 12)
    }

    private var welcome: some View {
        VStack(spacing: 16) {
            Spacer(minLength: 0)
            if heightClass != .compact {
                VoiceTrace(level: model.level, live: model.active)
                    .frame(maxWidth: 305, maxHeight: 112)
            }
            if model.active && !model.readingOther {
                Text(tr("floating_waiting_audio"))
            } else if model.library.selectedID != nil || model.readingOther {
                Text(tr(model.readingOther ? "other_recording" : "empty_session"))
            } else if !model.configuredHere {
                Text(tr("setup_hint"))
            } else {
                Text(tr(model.source == .microphone ? "start_hint" :
                        model.source == .mixed ? "start_hint_mixed" : "start_hint_system_audio"))
            }
            Spacer(minLength: 0)
        }
        .foregroundStyle(.secondary).multilineTextAlignment(.center)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, 36)
    }

    private var controls: some View {
        GlassEffectContainer(spacing: 8) {
            let layout = heightClass == .compact ? AnyLayout(HStackLayout(spacing: 12)) : AnyLayout(VStackLayout(spacing: 12))
            layout {
                HStack(spacing: 10) {
                    Button {
                        languageSheet = true
                    } label: {
                        HStack(spacing: 7) {
                            Image(systemName: "translate")
                            Text(tr("target_pill", model.config.languageName)).lineLimit(1).minimumScaleFactor(0.75)
                            Image(systemName: "chevron.down").font(.caption.bold())
                        }
                        .font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 32)
                    }
                    .buttonStyle(.glass)
                    .accessibilityIdentifier("translation.language")
                    .disabled(model.finishing || model.preparing || model.dialogue && model.active)
                    SpeechToggle(model: model)
                    if model.playing { StopSpeech(model: model) }
                }
                RecordButton(model: model)
            }
        }
        .padding(.horizontal, 20).padding(.top, 10).padding(.bottom, 12)
        .frame(maxWidth: 620)
    }
}

struct ServiceMenu: View {
    let model: RecorderModel

    var body: some View {
        Menu {
            ForEach(model.config.catalog.profiles) { service in
                Button {
                    model.change { $0.catalog.use(service) }
                } label: {
                    if model.config.profile.id == service.id {
                        Label(service.name, systemImage: "checkmark")
                    } else if model.configured.contains(service.id) {
                        Label(service.name, systemImage: "key.fill")
                    } else { Text(service.name) }
                }
                .accessibilityLabel(service.name)
                .disabled(model.active && !model.configured.contains(service.id) || model.preparing || model.finishing)
            }
            Divider()
            Button(tr("setup_service"), systemImage: "gearshape") { model.navigate(.settings) }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "waveform")
                Text(model.config.profile.name).lineLimit(1)
                Image(systemName: "chevron.down").font(.caption.bold())
            }.font(.subheadline.weight(.medium))
        }
        .accessibilityLabel(model.config.profile.name)
        .accessibilityIdentifier("translation.service")
    }
}

struct RecordButton: View {
    let model: RecorderModel
    var compact = false
    private var key: String {
        if model.preparing { return "cancel_connection" }
        switch model.state {
        case .idle:
            if !model.configuredHere { return "setup_service" }
            if compact { return "dialogue_start" }
            return model.library.selected == nil ? "start_live" : "resume_recording"
        case .recording: return compact ? "stop" : "stop_translation"
        case .connecting: return "cancel_connection"
        case .reconnecting: return "stop_reconnecting"
        case .finishing: return "finishing"
        }
    }

    var body: some View {
        Button {
            if model.active { model.stop() } else { model.start() }
        } label: {
            HStack(spacing: 9) {
                if model.preparing || model.active && model.state != .recording {
                    ProgressView().tint(.white)
                } else {
                    Image(systemName: model.active ? "stop.fill" : !model.configuredHere ? "key.fill" : model.source.symbol)
                }
                if !compact { Text(tr(key)).lineLimit(2).minimumScaleFactor(0.75) }
            }
            .font(.headline).foregroundStyle(.white)
            .frame(maxWidth: compact ? nil : .infinity, minHeight: compact ? 36 : 43)
            .frame(minWidth: compact ? 32 : nil)
        }
        .buttonStyle(.glassProminent)
        .tint(model.active ? .rose : .deepJade)
        .disabled(model.finishing || model.testing)
        .accessibilityLabel(tr(key))
        .accessibilityIdentifier("record.toggle")
        .sensoryFeedback(.impact(weight: .medium), trigger: model.active)
    }
}

struct SpeechToggle: View {
    let model: RecorderModel
    var compact = false
    var body: some View {
        let on = model.config.speechOutputActive
        Button {
            model.change { $0.audioOutput.toggle() }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: on ? "speaker.wave.2.fill" : "speaker.slash")
                if !compact { Text(tr(on ? "audio_on" : "audio_off")).lineLimit(1).minimumScaleFactor(0.7) }
            }.font(.subheadline.weight(.semibold)).frame(minHeight: 32)
        }
        .buttonStyle(.glass).tint(on ? Color.jade : .secondary)
        .disabled(model.finishing || model.preparing || !model.config.profile.supportsSpeechOutput)
        .accessibilityLabel(tr(on ? "dialogue_speech_off" : "dialogue_speech_on"))
        .accessibilityIdentifier("speech.toggle")
    }
}

struct StopSpeech: View {
    let model: RecorderModel
    var body: some View {
        Button(tr("stop_playback"), systemImage: "stop.fill") { model.stopPlayback() }
            .labelStyle(.iconOnly).buttonStyle(.glass).controlSize(.large).tint(.red)
    }
}

struct SessionBanner: View {
    let model: RecorderModel

    var body: some View {
        let slow = model.slowNetwork ? tr("slow_network") :
            model.slowService ? tr("slow_service", model.config.profile.name) : ""
        let text = !model.fault.isEmpty ? model.fault : !model.message.isEmpty ? model.message : slow
        if !text.isEmpty {
            HStack {
                Image(systemName: model.fault.isEmpty ? "info.circle" : "exclamationmark.triangle")
                Text(text).font(.footnote).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if model.needsPermission, let link = URL(string: UIApplication.openSettingsURLString) {
                    Link(tr("settings"), destination: link)
                }
                if !model.message.isEmpty || !model.fault.isEmpty {
                    Button(tr("hide"), systemImage: "xmark") { model.dismiss() }.labelStyle(.iconOnly)
                }
            }.padding(12)
            .background((model.fault.isEmpty ? Color.sage : .red).opacity(0.18), in: .rect(cornerRadius: 18))
            .padding(.horizontal, 16)
        }
    }
}
