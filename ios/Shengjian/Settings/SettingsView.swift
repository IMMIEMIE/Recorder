import SwiftUI

struct SettingsView: View {
    @Bindable var model: RecorderModel
    @AppStorage(InterfaceLanguage.preference) private var language = "system"

    private func preference<T>(_ path: WritableKeyPath<LiveTranslateConfiguration, T>) -> Binding<T> {
        Binding(get: { model.config[keyPath: path] }, set: { value in model.change { $0[keyPath: path] = value } })
    }

    var body: some View {
        @Bindable var library = model.library
        Form {
            ServiceSection(model: model, draft: model.draft)
                .disabled(model.active)
            GraphSettingsSection(graph: model.graph)
            Group {
                Section {
                    LanguagePicker(title: tr("default_target_language"), selection: preference(\.language))
                    if model.dialogue {
                        LanguagePicker(title: "A", selection: $model.options.a, excluding: model.options.b)
                        LanguagePicker(title: "B", selection: $model.options.b, excluding: model.options.a)
                    }
                    if model.config.profile.supportsSpeechOutput {
                        Toggle(tr("play_translation"), isOn: preference(\.audioOutput))
                        if model.config.audioOutput {
                            if !model.dialogue {
                                Picker(tr("playback_timing"), selection: preference(\.playbackTiming)) {
                                    ForEach(LiveTranslatePlaybackTiming.allCases, id: \.self) { Text($0.title).tag($0) }
                                }
                            }
                            VStack(alignment: .leading) {
                                Text(tr("volume_format", Int((model.config.volume * 100).rounded())))
                                Slider(value: preference(\.volume), in: 0...1, step: 0.01)
                                    .accessibilityLabel(tr("volume"))
                            }
                        }
                    }
                } header: { Text(tr("translation_and_audio")) }
                footer: {
                    if !model.config.profile.supportsSpeechOutput {
                        Text(tr("speech_unsupported_soniox"))
                    } else if model.config.speechOutputActive {
                        Text(tr(model.dialogue ? "dialogue_playback_timing" :
                                model.config.playbackTiming == .streaming ? "streaming_hint" : "final_hint"))
                        Text(tr("headphones_brief"))
                    }
                }
                Section {
                    SourcePicker(model: model)
                    Toggle(tr("bluetooth_microphone"), isOn: $model.options.bluetooth)
                } header: { Text(tr("audio_source")) }
                footer: {
                    Text(tr(model.active ? "bluetooth_next_start" : "bluetooth_hint"))
                    if !model.systemAvailable { Text(tr("err_system_audio_unsupported")) }
                    if model.source.usesSystemAudio { Text(tr("screen_usage")) }
                }
                Section {
                    Toggle(tr("activity"), isOn: $model.options.liveActivity)
                    if model.options.liveActivity {
                        Toggle(tr("lock_translation"), isOn: $model.options.showTranslationOnLockScreen)
                    }
                    Toggle(tr("floating_subtitle"), isOn: $model.options.floating).disabled(!model.captions.supported)
                    if model.options.floating {
                        Toggle(tr("floating_subtitle_bilingual"), isOn: $model.options.bilingual)
                    }
                } footer: { Text(tr("floating_subtitle_settings_hint")) }
                Section {
                    Toggle(isOn: $model.options.reconnect) {
                        VStack(alignment: .leading) {
                            Text(tr("auto_reconnect"))
                            Text(tr("auto_reconnect_short")).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    Toggle(tr("save_history"), isOn: $library.saveSessions)
                        .disabled(model.recordingLocked)
                    Toggle(isOn: $library.saveAudio) {
                        VStack(alignment: .leading) {
                            Text(tr("save_audio"))
                            Text(tr(!library.saveSessions ? "save_audio_requires_history" :
                                    model.recordingLocked ? "save_audio_recording_locked" : "save_audio_short"))
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    .disabled(!library.saveSessions || model.recordingLocked)
                    .accessibilityIdentifier("settings.saveAudio")
                    HStack {
                        Text(tr("audio_storage_usage"))
                        Spacer()
                        Text(ByteCountFormatter.string(fromByteCount: library.audioStorageBytes, countStyle: .file))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    .accessibilityIdentifier("settings.audioStorage")
                    ClearAudioButton(library: library) {
                        model.audioPlayer.stop()
                    }
                } header: { Text(tr("network_and_history")) }
                footer: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(tr("history_brief"))
                        Text(tr("audio_watch_note"))
                    }
                }
            }.disabled(model.finishing || model.testing || model.preparing)
            Section {
                Picker(tr("interface_language"), selection: $language) {
                    Text(tr("follow_system")).tag("system")
                    ForEach(InterfaceLanguage.choices, id: \.0) { choice in Text(choice.1).tag(choice.0) }
                }.disabled(model.testing)
                NavigationLink {
                    ErrorLogView()
                } label: {
                    Label(tr("error_log_title"), systemImage: "stethoscope")
                }
                ClearSessionsButton(library: library) {
                    model.audioPlayer.stop()
                }
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text(tr("version_footer") + " · " + (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""))
                    Text(tr("privacy_brief"))
                }
            }
        }
        .navigationTitle(tr("settings"))
        .scrollDismissesKeyboard(.interactively)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button(tr("ok")) { dismissKeyboard() }
            }
        }
        .onAppear { library.refreshAudioStorage() }
        .onChange(of: language) { _, _ in model.dismiss() }
    }
}

private func dismissKeyboard() {
    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
}

private struct ServiceSection: View {
    let model: RecorderModel
    @Bindable var draft: ServiceDraft
    @State private var copied = false

    var body: some View {
        Section {
            Group {
                Picker(tr("service"), selection: Binding(get: { draft.profile.id }, set: { id in
                    if let choice = model.config.catalog.profile(id: id) { draft.select(choice, model: model) }
                })) {
                    ForEach(model.config.catalog.profiles) { item in
                        if model.configured.contains(item.id) {
                            Label(item.name, systemImage: "key.fill").tag(item.id)
                        } else { Text(item.name).tag(item.id) }
                    }
                }
                .accessibilityLabel(tr("service"))
                .accessibilityValue(draft.profile.name)
                .accessibilityIdentifier("settings.service")
                GuideView(service: draft.profile)
                keyField
                if draft.profile.isVolcAst {
                    Picker(tr("source_language_label", "").trimmingCharacters(in: CharacterSet(charactersIn: " ·▾")), selection: $draft.profile.sourceLanguage) {
                        Text(tr("source_language_auto")).tag("")
                        Text(tr("source_language_zhen")).tag("zhen")
                        ForEach(LiveTranslateConfiguration.languages, id: \.0) { Text($0.1).tag($0.0) }
                    }
                }
                DisclosureGroup(tr("service_advanced")) { advanced }
                    .accessibilityIdentifier("settings.advanced")
            }.disabled(model.testing)
            HStack {
                Button(tr(model.testing ? "cancel" : "test_connection")) {
                    dismissKeyboard()
                    if model.testing { draft.cancelTest() } else { draft.test(model) }
                }.buttonStyle(.glass).accessibilityIdentifier("settings.test")
                if model.testing { ProgressView().controlSize(.small) }
                Spacer()
                Button(tr("save")) {
                    dismissKeyboard()
                    draft.save(into: model, explicit: true)
                }.buttonStyle(.glassProminent).disabled(model.testing).accessibilityIdentifier("settings.save")
            }
            if !draft.message.isEmpty {
                Label(draft.message, systemImage: draft.rejected ? "exclamationmark.triangle" : model.testing ? "network" : "checkmark.circle")
                    .font(.subheadline).foregroundStyle(draft.rejected ? Color.red : .accentColor)
                    .accessibilityIdentifier("settings.result")
            }
        } header: { Text(tr("service_section")) }
        footer: { Text(tr(model.active ? "dialogue_service_locked" : "service_auto_save")) }
    }

    private var keyField: some View {
        HStack {
            VStack(alignment: .leading, spacing: 6) {
                Text(tr("api_key")).font(.footnote).foregroundStyle(.secondary)
                let hint = tr(draft.hasSavedKey(model) ? "use_saved_key" : "enter_service_key")
                Group {
                    if draft.reveal { TextField(hint, text: $draft.key) }
                    else { SecureField(hint, text: $draft.key) }
                }
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .textContentType(.password).privacySensitive()
                .accessibilityIdentifier("settings.key")
            }
            Button(tr(draft.reveal ? "hide" : "show"), systemImage: draft.reveal ? "eye.slash" : "eye") {
                draft.reveal.toggle()
            }.buttonStyle(.borderless).labelStyle(.iconOnly)
        }
    }

    @ViewBuilder private var advanced: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(tr("endpoint")).font(.footnote).foregroundStyle(.secondary)
            TextField("wss://…", text: $draft.profile.endpoint, axis: .vertical)
                .textInputAutocapitalization(.never).keyboardType(.URL).autocorrectionDisabled()
                .accessibilityIdentifier("settings.endpoint")
            Text(tr("endpoint_custom_hint")).font(.caption).foregroundStyle(.secondary)
        }
        VStack(alignment: .leading) {
            Text(tr(draft.profile.isVolcAst ? "resource_id" : "model_id")).font(.footnote).foregroundStyle(.secondary)
            TextField(tr("model_id"), text: $draft.profile.modelID, axis: .vertical)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
        }
        if draft.profile.protocolID == LiveServiceProfile.qwenProtocolID {
            Picker(tr("detection_mode", "").trimmingCharacters(in: CharacterSet(charactersIn: " ·")), selection: $draft.profile.turnDetection) {
                Text(tr("quiet_detection")).tag("server_vad")
                Text(tr("speaker_detection")).tag("speaker_detection")
            }
            if draft.profile.turnDetection == "server_vad" {
                VStack(alignment: .leading) {
                    Text(tr("quiet_threshold", draft.profile.threshold))
                    Slider(value: $draft.profile.threshold, in: 0...1, step: 0.01)
                    Text(tr("quiet_duration", draft.profile.silenceMS))
                    Slider(value: Binding(get: { Double(draft.profile.silenceMS) }, set: { draft.profile.silenceMS = Int($0) }), in: 100...3000, step: 100)
                }
            }
        }
        Text(tr("pcm_input")).font(.footnote).foregroundStyle(.secondary)
        Button(tr("reset_to_default")) { draft.restore(model) }
        Button(copied ? tr("copied") : tr("copy_probe_profile"), systemImage: "doc.on.doc") {
            if let json = try? JSONEncoder().encode(model.config) {
                UIPasteboard.general.string = String(decoding: json, as: UTF8.self)
                copied = true
                Task { try? await Task.sleep(for: .seconds(2)); copied = false }
            }
        }
    }
}

private struct GuideView: View {
    let service: LiveServiceProfile
    @State private var copied = false
    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(service.guideTags.joined(separator: "  ·  ")).font(.caption.weight(.semibold)).foregroundStyle(.tint)
            Text(tr("service_summary_\(service.guideID)")).font(.subheadline).foregroundStyle(.secondary)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 16) { guideActions }
                VStack(alignment: .leading) { guideActions }
            }.font(.footnote.weight(.medium)).buttonStyle(.borderless)
        }.padding(.vertical, 3)
    }

    @ViewBuilder private var guideActions: some View {
        Link(destination: service.guideURL) {
            Label(tr("service_guide_link"), systemImage: "arrow.up.right")
        }
        Button(copied ? tr("copied") : tr("service_copy_ai_prompt"), systemImage: "doc.on.doc") {
            UIPasteboard.general.string = service.guidePrompt
            copied = true
            Task { try? await Task.sleep(for: .seconds(2)); copied = false }
        }
    }
}
