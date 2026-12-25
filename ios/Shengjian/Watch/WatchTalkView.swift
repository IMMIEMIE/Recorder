import SwiftUI

extension WatchStatus {
    var label: String {
        switch self {
        case .checking: tr("duo_checking")
        case .unsupported: tr("duo_unsupported")
        case .unpaired: tr("duo_unpaired")
        case .notInstalled: tr("duo_install")
        case .waiting: tr("duo_waiting")
        case .connected: tr("duo_connected")
        }
    }
}

struct WatchTalkView: View {
    @Bindable var model: RecorderModel
    @Bindable var talk: PhoneDuo
    @State private var previousIdlePolicy = false
    @State private var ownsIdlePolicy = false
    @State private var followLatest = true

    // The handed-over phone should speak to its current holder, without
    // changing the owner's language preference elsewhere in the app.
    private func prompt(_ key: String) -> String {
        guard talk.active else { return tr(key) }
        let language = talk.state.phoneLanguage
        if language == "ru" {
            // Russian is a conversation language, not a full app localization.
            return Self.russian[key] ?? tr(key)
        }
        let bundle = InterfaceLanguage.bundle(language == "zh" ? "zh-Hans" : language)
        return bundle.localizedString(forKey: key, value: nil, table: nil)
    }

    private static let russian = [
        "duo_title": "Разговор", "duo_exit": "Завершить", "duo_listen": "Читать перевод вслух",
        "duo_cancel": "Отменить фразу", "duo_your_turn": "Нажмите кнопку и говорите",
        "duo_watch_speaking": "Говорит собеседник", "w_start": "Нажмите и говорите",
        "w_finish": "Готово", "w_preparing": "Подготовка…", "w_busy": "Перевод…",
        "w_replay": "Повторить", "duo_offline": "Откройте приложение на часах и iPhone.",
        "duo_retry": "Перевести ещё раз", "latest": "К последней фразе",
        "duo_review": "Часы сменились или пара разорвана. Завершите этот разговор, чтобы начать новый.",
        "duo_disconnected": "Часы отключены", "w_reconnect": "Подключить",
        "duo_phone_audio": "Воспроизводить перевод на iPhone",
        "duo_cloud_prompt": "Во время разговора iPhone отправляет вашу речь в %1$@.",
        "tag_subtitles_only": "Только субтитры",
        "duo_switch_face": "Перейти к разговору лицом к лицу"
    ]

    var body: some View {
        setup
            .background { PaperBackground() }
            .onAppear { talk.activate() }
            .fullScreenCover(isPresented: Binding(
                get: { talk.active },
                set: { if !$0 { finish() } }
            )) { handoff }
    }

    private var handoff: some View {
        NavigationStack {
            conversation
            .background { PaperBackground() }
            .navigationTitle(prompt("duo_title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    ViewThatFits(in: .horizontal) {
                        languagePair(compact: false)
                        languagePair(compact: true)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(.isHeader)
                }
                ToolbarItem(placement: .topBarLeading) {
                    Button(action: finish) {
                        Label(prompt("duo_exit"), systemImage: "xmark").foregroundStyle(.red)
                    }.accessibilityIdentifier("duo.close")
                }
                if talk.active && talk.state.providerAudio != false {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            talk.readIncoming.toggle()
                        } label: {
                            Label(prompt("duo_phone_audio"), systemImage: talk.readIncoming ? "speaker.wave.2.fill" : "speaker.slash.fill")
                        }
                        .accessibilityAddTraits(talk.readIncoming ? .isSelected : [])
                        .accessibilityIdentifier("duo.reader")
                    }
                }
            }
        }
        .tint(.jade)
        .interactiveDismissDisabled()
        .onAppear {
            guard !ownsIdlePolicy else { return }
            previousIdlePolicy = UIApplication.shared.isIdleTimerDisabled
            UIApplication.shared.isIdleTimerDisabled = true
            ownsIdlePolicy = true
        }
        .onDisappear { restoreIdlePolicy() }
    }

    private func languagePair(compact: Bool) -> some View {
        let watch = talk.state.watchLanguage
        let phone = talk.state.phoneLanguage
        return HStack(spacing: 6) {
            Image(systemName: "applewatch")
            Text(compact ? watch.uppercased() : languageName(watch))
            Image(systemName: "arrow.left.arrow.right").foregroundStyle(.secondary)
            Image(systemName: "iphone")
            Text(compact ? phone.uppercased() : languageName(phone))
        }
        .foregroundStyle(Color.jade)
        .font(.subheadline.bold())
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
    }

    private func finish() {
        talk.close()
        restoreIdlePolicy()
    }

    private func restoreIdlePolicy() {
        if ownsIdlePolicy {
            UIApplication.shared.isIdleTimerDisabled = previousIdlePolicy
            ownsIdlePolicy = false
        }
    }

    private var setup: some View {
        ScrollView {
            VStack(spacing: 12) {
                HStack(spacing: 8) {
                    if talk.watchStatus == .checking {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: talk.reachable ? "checkmark.circle.fill" : "applewatch")
                    }
                    Text(talk.watchStatus.label)
                    if talk.watchStatus == .waiting || talk.watchStatus == .notInstalled {
                        Button(tr("w_reconnect"), systemImage: "arrow.clockwise") { talk.retryConnection() }
                            .buttonStyle(.glass).labelStyle(.iconOnly)
                            .accessibilityIdentifier("duo.setupReconnect")
                    }
                }
                .font(.subheadline.weight(.medium)).multilineTextAlignment(.center)
                .foregroundStyle(talk.reachable ? Color.jade : .secondary)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("duo.connection")
                serviceSettings
                VStack(spacing: 6) {
                    language(watch: true)
                    HStack {
                        DividerLine()
                        Button(tr("dialogue_swap"), systemImage: "arrow.up.arrow.down") { model.swap() }
                            .labelStyle(.iconOnly).buttonStyle(.glass)
                            .accessibilityIdentifier("duo.swap")
                        DividerLine()
                    }
                    language(watch: false)
                }
                .padding(.horizontal, 16).padding(.vertical, 10)
                .background(.background.opacity(0.78), in: .rect(cornerRadius: 24))
                Text(tr("duo_open")).font(.subheadline).frame(maxWidth: .infinity, alignment: .leading)
            }.padding(.horizontal, 22).padding(.vertical, 16)
        }
        .safeAreaInset(edge: .bottom) {
            Button {
                guard model.usesWatch, model.canSwitchDialogueMode else { return }
                talk.begin(watch: model.options.a, phone: model.options.b)
            } label: {
                Label(tr("duo_join"), systemImage: "person.2.fill")
                    .font(.headline).frame(maxWidth: .infinity, minHeight: 40)
            }
            .buttonStyle(.glassProminent).tint(.deepJade)
            .disabled(!talk.reachable || model.active || model.testing || model.options.a == model.options.b
                      || (!talk.offline && !model.configuredHere))
            .accessibilityIdentifier("duo.begin")
            .padding(.horizontal, 20).padding(.vertical, 12)
        }
    }

    private var serviceSettings: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(tr("service")).foregroundStyle(.secondary)
                Spacer()
                if talk.offline {
                    Label(tr("graph_apple"), systemImage: "iphone")
                        .accessibilityIdentifier("duo.localService")
                } else {
                    ServiceMenu(model: model)
                }
            }
            .font(.subheadline.weight(.medium))
            if !talk.offline && !model.configuredHere {
                Button { model.navigate(.settings) } label: {
                    Label(tr("notice_profile_key_missing", model.config.profile.name), systemImage: "key.fill")
                        .font(.footnote.weight(.medium)).multilineTextAlignment(.leading)
                }
                .accessibilityIdentifier("duo.configure")
            }
            if !talk.startError.isEmpty {
                Label(talk.startError, systemImage: "exclamationmark.circle").font(.footnote)
            }
            Text(talk.offline ? tr("duo_local") : tr("duo_cloud", model.config.profile.name))
                .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier(talk.offline ? "duo.localNotice" : "duo.cloudNotice")
            DividerLine()
            Toggle(isOn: $talk.offline) {
                Label(tr("duo_local_only"), systemImage: "lock.shield")
            }
            .accessibilityIdentifier("duo.localOnly")
            if talk.offline || model.config.profile.supportsSpeechOutput {
                Toggle(isOn: $talk.readIncoming) {
                    Label(tr("duo_phone_audio"), systemImage: "speaker.wave.2")
                }
                .accessibilityIdentifier("duo.phoneAudio")
                Text(tr("duo_watch_audio_hint")).font(.footnote).foregroundStyle(.secondary)
            } else {
                Label(tr("tag_subtitles_only"), systemImage: "captions.bubble")
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("duo.captionsOnly")
            }
        }
        .font(.subheadline)
        .padding(.horizontal, 16).padding(.vertical, 14)
        .background(.background.opacity(0.78), in: .rect(cornerRadius: 24))
    }

    private func language(watch: Bool) -> some View {
        let code = watch ? model.options.a : model.options.b
        let other = watch ? model.options.b : model.options.a
        let title = tr(watch ? "duo_you" : "duo_you_phone")
        return HStack {
            Label(title, systemImage: watch ? "applewatch" : "iphone")
                .font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
            Spacer()
            Menu {
                LanguagePicker(title: title, selection: watch ? $model.options.a : $model.options.b,
                               excluding: other).pickerStyle(.inline)
            } label: {
                HStack(spacing: 4) {
                    Text(languageName(code)).font(.headline)
                    Image(systemName: "chevron.down").font(.caption.bold())
                }.frame(minHeight: 36)
            }.accessibilityIdentifier(watch ? "duo.watch.language" : "duo.phone.language")
        }
    }

    private var conversation: some View {
        VStack(spacing: 4) {
            if !talk.reachable {
                HStack(spacing: 8) {
                    Label(prompt(talk.reviewing ? "duo_review" : "duo_disconnected"), systemImage: "applewatch.slash")
                        .font(.footnote.weight(.medium)).foregroundStyle(.secondary)
                        .accessibilityIdentifier("duo.offline")
                    if !talk.reviewing {
                        Button(prompt("w_reconnect"), systemImage: "arrow.clockwise") { talk.retryConnection() }
                            .font(.footnote.weight(.semibold)).buttonStyle(.glass).controlSize(.small)
                            .accessibilityHint(prompt("duo_offline"))
                            .accessibilityIdentifier("duo.reconnect")
                    }
                }
                .padding(.horizontal, 12)
            }
            if !talk.state.message.isEmpty {
                Label(talk.state.message, systemImage: "exclamationmark.circle")
                    .font(.footnote).foregroundStyle(.secondary).padding(.horizontal)
            }
            if talk.state.lines.isEmpty {
                Spacer()
                if talk.phoneCanSpeak || talk.state.stage != .ready {
                    VoiceTrace(level: talk.level, live: talk.listening && talk.state.speaker == .phone)
                        .frame(height: 100).padding(.horizontal)
                    Text(prompt(talk.state.stage == .ready ? "duo_your_turn" : status))
                        .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    if let service = talk.state.serviceName {
                        Text(String(format: prompt("duo_cloud_prompt"), service))
                            .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                            .padding(.horizontal, 24)
                        if talk.state.providerAudio == false {
                            Label(prompt("tag_subtitles_only"), systemImage: "captions.bubble")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                } else {
                    Image(systemName: "applewatch.slash").font(.largeTitle).foregroundStyle(Color.jade)
                    Text(prompt("duo_offline")).font(.callout).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center).padding(.horizontal, 28)
                }
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(talk.state.lines) { line in bubble(line).padding(.vertical, 5) }
                        Color.clear.frame(height: 1).id(DuoScrollAnchor.bottom)
                    }.padding(.horizontal, 12)
                }
                .followDuoTranscript(sessionID: talk.state.sessionID, followLatest: $followLatest)
                .privacySensitive()
                .overlay(alignment: .bottom) {
                    if !followLatest {
                        Button(prompt("latest"), systemImage: "arrow.down") {
                            followLatest = true
                        }
                        .buttonStyle(.glass).padding(.bottom, 8)
                        .accessibilityIdentifier("duo.latest")
                    }
                }
            }
            controls
        }
    }

    private var controls: some View {
        HStack(spacing: 10) {
            if talk.state.stage != .ready {
                Button(prompt("duo_cancel"), systemImage: "xmark.circle") { talk.abort() }
                    .buttonStyle(.glass).labelStyle(.iconOnly)
                    .accessibilityIdentifier("duo.cancel")
            } else {
                Button(prompt("duo_switch_face"), systemImage: "person.2.fill") {
                    finish()
                    model.selectDialogueMode(.face)
                }
                .buttonStyle(.glass).labelStyle(.iconOnly)
                .accessibilityIdentifier("duo.toFace")
            }
            if !talk.reviewing {
                let recording = talk.listening && talk.state.speaker == .phone
                Button { talk.tapPhone() } label: {
                    Label(prompt(status), systemImage: recording ? "stop.fill" : talk.phoneCanSpeak ? "mic.fill" : "waveform")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent).tint(recording ? .rose : .deepJade)
                .disabled(!recording && !talk.phoneCanSpeak)
                .accessibilityIdentifier("duo.speak")
            }
        }
        .font(.subheadline.weight(.semibold))
        .controlSize(.large)
        .padding(.horizontal, 16).padding(.vertical, 6)
    }

    private var status: String {
        switch talk.state.stage {
        case .inactive, .preparing: return "w_preparing"
        case .listening: return talk.state.speaker == .phone ? "w_finish" : "duo_watch_speaking"
        case .ready: return "w_start"
        case .processing: return "w_busy"
        }
    }

    private func bubble(_ line: DuoLine) -> some View {
        let incoming = line.speaker == .watch
        let translated = !line.translation.isEmpty
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Label(languageName(incoming ? talk.state.watchLanguage : talk.state.phoneLanguage),
                      systemImage: incoming ? "applewatch" : "iphone")
                    .font(.caption.bold()).foregroundStyle(Color.jade)
                Spacer()
                if line.failed != true && !line.final {
                    Image(systemName: "ellipsis").foregroundStyle(.secondary)
                        .accessibilityLabel(prompt("w_busy"))
                } else if line.failed == true && talk.state.serviceName != nil {
                    Image(systemName: "exclamationmark.circle").foregroundStyle(.secondary)
                        .accessibilityLabel(prompt("err_translation_incomplete"))
                } else if incoming && line.final && translated && talk.state.serviceName == nil {
                    Button(prompt("w_replay"), systemImage: "speaker.wave.2") { talk.replay(line.translation) }
                        .labelStyle(.iconOnly).buttonStyle(.glass).disabled(talk.state.stage != .ready)
                }
            }
            Text(line.original)
                .font(incoming && translated ? .body : .title3)
                .foregroundStyle(incoming && translated ? .secondary : .primary)
            if translated {
                Text(line.translation).font(incoming ? .title2.weight(.medium) : .body)
                    .foregroundStyle(incoming ? .primary : .secondary)
            }
            if line.failed == true && !talk.reviewing && talk.state.serviceName == nil {
                Button(prompt("duo_retry"), systemImage: "arrow.clockwise") {
                    talk.retryTranslation(line.id)
                }
                .buttonStyle(.glass).controlSize(.small)
                .disabled(talk.state.stage != .ready)
                .accessibilityIdentifier("duo.retry")
            }
        }
        .textSelection(.enabled)
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(incoming ? Color.sage.opacity(0.55) : Color(uiColor: .secondarySystemGroupedBackground),
                    in: .rect(cornerRadius: 22))
        .padding(incoming ? .trailing : .leading, 12)
    }
}

private struct DividerLine: View {
    var body: some View { Rectangle().fill(Color.secondary.opacity(0.2)).frame(height: 1) }
}
