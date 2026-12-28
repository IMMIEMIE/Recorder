import SwiftUI

@main
struct ShengjianApp: App {
    @State private var model = RecorderModel()
    @AppStorage(InterfaceLanguage.preference) private var language = "system"
    @AppStorage("welcome.complete") private var completed = false
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            RootTabs(model: model)
                .task { model.watchTalk.activate() }
                .fullScreenCover(isPresented: Binding(get: { !completed }, set: { completed = !$0 })) {
                    WelcomeView { configure in
                        if configure { model.navigate(.settings) }
                        completed = true
                    }
                    .interactiveDismissDisabled()
                }
                .environment(\.locale, language == "system" ? .autoupdatingCurrent : Locale(identifier: language))
                .tint(.jade)
                .id(language)
                .onChange(of: phase) { _, value in
                    if value == .background {
                        model.watchTalk.suspend()
                        model.library.flush()
                        if model.tab == .settings {
                            model.draft.reveal = false
                            model.draft.save(into: model)
                        }
                    }
                    if value == .active {
                        model.refreshKeys()
                        model.watchTalk.activate()
                        model.watchTalk.resume()
                    }
                }
        }
    }
}

struct RootTabs: View {
    @Bindable var model: RecorderModel
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var showGraphHistory = false

    var body: some View {
        TabView(selection: $model.rootTab) {
            Tab(tr("graph_voice"), systemImage: "waveform", value: Destination.translate) {
                if sizeClass == .regular && (!model.dialogue || model.readingOther) {
                    NavigationSplitView {
                        SessionListView(library: model.library, onSelect: model.selectHistory)
                    } detail: {
                        NavigationStack { voice }
                    }.navigationSplitViewStyle(.balanced)
                } else {
                    voice
                }
            }
            Tab(tr("graph_tab"), systemImage: "character.bubble", value: Destination.graph) {
                NavigationStack { GraphScreen(model: model) }
            }
            Tab(tr("graph_history"), systemImage: "clock.fill", value: Destination.history) {
                NavigationStack { history }
            }
            Tab(tr("settings"), systemImage: "gearshape.fill", value: Destination.settings) {
                NavigationStack { SettingsView(model: model) }
            }
        }
        .recordingAccessory(isEnabled: model.active && model.rootTab != .translate) {
            HStack {
                Button {
                    model.library.selectedID = model.library.recordingID
                    model.navigate(model.dialogue ? .dialogue : .translate)
                } label: {
                    Label(model.displayStatus, systemImage: "waveform").font(.subheadline.bold()).lineLimit(1)
                }
                Spacer()
                Button(tr("stop"), systemImage: "stop.fill", role: .destructive) { model.stop() }
                    .labelStyle(.iconOnly).disabled(model.finishing)
            }.padding(.horizontal, 20)
        }
        .alert(tr("dialogue_mode"), isPresented: $model.askDialogue) {
            Button(tr("dialogue_enter")) { model.acknowledgeDialogue() }
            Button(tr("cancel"), role: .cancel) {}
        } message: { Text(tr("dialogue_cost")) }
        .alert(tr("settings_unsaved"), isPresented: Binding(get: { model.discardDestination != nil },
                                                           set: { if !$0 { model.discardDestination = nil } }),
               presenting: model.discardDestination) { next in
            Button(tr("discard_changes"), role: .destructive) {
                model.draft.reset(to: model.config.profile)
                model.navigate(next)
            }
            Button(tr("cancel"), role: .cancel) {}
        } message: { _ in Text(tr("discard_hint")) }
        .alert(tr("error_occurred"), isPresented: Binding(get: { model.library.error != nil },
                                                         set: { if !$0 { model.library.error = nil } })) {
            Button(tr("ok")) {}
        } message: { Text(model.library.error ?? "") }
        .sheet(isPresented: $model.showingBroadcast) {
            VStack(spacing: 16) {
                Text(tr("audio_mode_system")).font(.title2.bold())
                Text(tr("screen_usage")).multilineTextAlignment(.center)
                BroadcastPicker().frame(width: 60, height: 60)
                Button(tr("cancel"), role: .cancel) { model.stop() }.buttonStyle(.glass)
            }
            .padding(24).presentationDetents([.medium]).interactiveDismissDisabled()
        }
    }

    private var voice: some View {
        VStack(spacing: 0) {
            VoiceHeader(model: model)
            if model.dialogue && !model.readingOther {
                DialogueView(model: model)
            } else {
                TranscriptScreen(model: model)
            }
        }
        .background { PaperBackground() }
    }

    private var history: some View {
        Group {
            if showGraphHistory {
                GraphHistoryView(model: model)
            } else {
                SessionListView(library: model.library, onSelect: model.selectHistory, title: tr("graph_history"))
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            Picker(tr("graph_history"), selection: $showGraphHistory) {
                Text(tr("graph_voice")).tag(false)
                Text(tr("graph_tab")).tag(true)
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("history.kind")
            .frame(maxWidth: 340)
            .padding(3).glassEffect()
            .padding(.horizontal, 20).padding(.vertical, 5)
        }
    }
}

private extension View {
    @ViewBuilder
    func recordingAccessory<Accessory: View>(isEnabled: Bool, @ViewBuilder content: () -> Accessory) -> some View {
        if #available(iOS 26.1, *) {
            tabViewBottomAccessory(isEnabled: isEnabled, content: content)
        } else {
            safeAreaInset(edge: .bottom) {
                if isEnabled { content().padding(10).glassEffect().padding(.horizontal) }
            }
        }
    }
}
