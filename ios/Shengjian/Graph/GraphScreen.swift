import AVFoundation
import SwiftUI

struct GraphSettingsSection: View {
    @Bindable var graph: GraphModel
    var body: some View {
        Section {
            NavigationLink {
                GraphAISettings()
            } label: {
                Label(tr("gt_title"), systemImage: "sparkles")
            }.accessibilityIdentifier("graph.ai.settings")
            Toggle(tr("graph_auto"), isOn: $graph.instant)
            Toggle(tr("graph_save"), isOn: $graph.saveHistory)
        } header: { Text(tr("graph_title")) }
          footer: { Text(tr("graph_save_hint")) }
    }
}

struct GraphScreen: View {
    let model: RecorderModel
    private var graph: GraphModel { model.graph }
    @State private var showSettings = false
    @State private var editing = false
    @State private var copied = false
    @State private var reader = TextReader()
    @State private var position = ScrollPosition(edge: .top)
    @State private var cameraRequest = 0
    @FocusState private var focused: Bool

    var body: some View {
        @Bindable var history = graph.history
        ScrollView {
            VStack(spacing: 16) {
                languages
                if graph.page == nil { editor }
                if let error = graph.error {
                    Label(error, systemImage: "exclamationmark.circle")
                        .font(.callout).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("graph.error")
                }
                if graph.ai {
                    Label(tr("graph_ai_hint"), systemImage: "cloud")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if graph.canTranslate || graph.job != nil {
                    translateButton
                }
                if let page = graph.page {
                    scanned(page).disabled(graph.scanning)
                } else if !graph.outputs.isEmpty {
                    result
                } else if graph.page == nil && !graph.canTranslate && !graph.ai {
                    Label(tr("graph_local_hint"), systemImage: "lock.shield")
                        .font(.footnote).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 8)
                }
            }
            .padding(.horizontal, 18).padding(.vertical, 14)
            .frame(maxWidth: 720).frame(maxWidth: .infinity)
        }
        .scrollPosition($position)
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if graph.page != nil {
                imageActions
                    .font(.headline)
                    .controlSize(.large)
                    .frame(maxWidth: 500)
                    .padding(.horizontal, 18).padding(.vertical, 8)
            }
        }
        .background { PaperBackground() }
        .navigationBarTitleDisplayMode(.inline)
        .navigationTitle(tr("graph_title"))
        .toolbar { tools }
        .graphTranslation(job: graph.job, completion: graph.finish)
        .onChange(of: graph.originals) { _, _ in reader.stop() }
        .onChange(of: graph.outputs) { _, _ in reader.stop() }
        .onChange(of: model.active) { _, active in if active { reader.stop() } }
        .onChange(of: model.tab) { _, next in
            if next != .graph { focused = false; reader.stop(); graph.cancel() }
        }
        .onDisappear { reader.stop() }
        .sheet(isPresented: $showSettings) {
            NavigationStack {
                GraphAISettings().toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(tr("ok"), systemImage: "xmark") { showSettings = false }
                    }
                }
            }
        }
        .sheet(isPresented: $editing) {
            SourceEditor(lines: graph.originals, onSave: graph.correct)
        }
        .alert(tr("save_failed"), isPresented: $history.failed) { Button(tr("ok")) {} }
    }

    @ToolbarContentBuilder private var tools: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Menu {
                Picker(tr("service"), selection: Binding(get: { graph.ai }, set: { next in
                    graph.useAI(next)
                    if next && !GraphAISettings.isConfigured { showSettings = true }
                })) {
                    Label(tr("graph_apple"), systemImage: "iphone").tag(false)
                    Label(tr("graph_ai"), systemImage: "sparkles").tag(true)
                }
                Button(tr("gt_title"), systemImage: "gearshape") { showSettings = true }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: graph.ai ? "sparkles" : "iphone")
                    Text(graph.ai ? "AI" : "Apple").font(.subheadline.weight(.medium))
                    Image(systemName: "chevron.down").font(.caption2)
                }.foregroundStyle(Color.jade)
            }.accessibilityIdentifier("graph.service")
        }
        ToolbarItem(placement: .topBarTrailing) {
            Button(tr("clear_all_action"), systemImage: "square.and.pencil") {
                reader.stop()
                graph.clear()
                focused = false
            }.disabled(graph.scanning || graph.original.isEmpty)
             .accessibilityIdentifier("graph.clear")
        }
        if focused {
            ToolbarItem(placement: .topBarTrailing) {
                Button(tr("ok"), systemImage: "keyboard.chevron.compact.down") { focused = false }
            }
        }
    }

    private var languages: some View {
        HStack(spacing: 5) {
            language(source: true)
            Button(tr("graph_swap"), systemImage: "arrow.left.arrow.right") { graph.swap() }
                .labelStyle(.iconOnly).buttonStyle(.glass)
                .disabled(graph.page != nil || graph.actualSource.isEmpty && graph.original.isEmpty)
                .accessibilityIdentifier("graph.swap")
            language(source: false)
        }
        .padding(6).glassEffect()
        .disabled(graph.scanning)
    }

    private func language(source: Bool) -> some View {
        let displayed = source ? graph.actualSource : graph.target
        return Menu {
            Picker(tr(source ? "graph_original" : "choose_language"), selection: Binding(
                get: { source ? graph.source : graph.target },
                set: { code in if source { graph.selectSource(code) } else { graph.selectTarget(code) } })) {
                if source { Text(tr("source_language_auto")).tag("") }
                ForEach(GraphLanguages.choices, id: \.self) { code in Text(GraphLanguages.name(code)).tag(code) }
            }
        } label: {
            HStack(spacing: 5) {
                if source && graph.source.isEmpty && !displayed.isEmpty {
                    Image(systemName: "wand.and.stars").font(.caption)
                }
                Text(GraphLanguages.name(displayed)).lineLimit(1).minimumScaleFactor(0.7)
                Image(systemName: "chevron.down").font(.caption2)
            }
            .font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 40)
            .contentShape(.rect)
        }
        .accessibilityIdentifier(source ? "graph.source" : "graph.target")
    }

    private var imageActions: some View {
        ImageActions(busy: graph.scanning, replacing: graph.page != nil, cameraRequest: cameraRequest,
                     onPage: { scan in
            guard model.tab == .graph else { return }
            focused = false
            copied = false
            graph.imported(scan)
            position.scrollTo(edge: .top)
        }, onError: { message in
            graph.error = message
            position.scrollTo(edge: .top)
        }, onBusy: { busy in
            graph.scanning = busy
            if busy {
                graph.cancel()
                reader.stop()
                focused = false
            }
        })
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 12) {
            ZStack(alignment: .topLeading) {
                if graph.original.isEmpty {
                    Text(tr("graph_placeholder")).foregroundStyle(.secondary)
                        .padding(.horizontal, 5).padding(.top, 8).allowsHitTesting(false)
                }
                TextEditor(text: Binding(get: { graph.original }, set: graph.type))
                    .scrollContentBackground(.hidden).focused($focused)
                    .disabled(graph.scanning)
                    .frame(height: 162)
                    .accessibilityIdentifier("graph.editor")
            }
            .font(.title3)
            Divider()
            HStack(spacing: 8) {
                imageActions
                Spacer(minLength: 0)
                if graph.canTranslate {
                    readButton(original: true)
                } else if !graph.scanning {
                    PasteButton(payloadType: String.self) { text in
                        if let first = text.first { graph.type(first) }
                    }.tint(.jade).labelStyle(.iconOnly).accessibilityLabel(tr("graph_paste"))
                }
            }
            .controlSize(.regular)
            .font(.subheadline.weight(.medium))
        }
        .padding(16)
        .background(.background.opacity(0.82), in: .rect(cornerRadius: 25))
        .overlay { RoundedRectangle(cornerRadius: 25).strokeBorder(Color.jade.opacity(0.09)) }
    }

    private var translateButton: some View {
        Button {
            focused = false
            if graph.job != nil { graph.cancel() }
            else if graph.ai && !GraphAISettings.isConfigured { showSettings = true }
            else { graph.request() }
        } label: {
            HStack {
                if graph.job != nil {
                    ProgressView().tint(.white)
                    Text(tr("graph_busy"))
                    Spacer()
                    Text(tr("cancel"))
                } else {
                    Label(tr("translation"), systemImage: graph.ai ? "sparkles" : "translate")
                }
            }.font(.headline).frame(maxWidth: .infinity, minHeight: 37)
        }
        .buttonStyle(.glassProminent).tint(.deepJade)
        .accessibilityIdentifier("graph.translate")
    }

    @ViewBuilder private func scanned(_ page: ScanPage) -> some View {
        @Bindable var graph = graph
        VStack(spacing: 12) {
            Picker(tr("graph_result"), selection: $graph.mode) {
                ForEach(GraphMode.allCases, id: \.self) { mode in
                    Text(tr(mode.rawValue)).tag(mode).disabled(mode == .translated && graph.outputs.isEmpty)
                }
            }.pickerStyle(.segmented)
            if graph.mode == .image {
                ImagePreview(page: page, translations: graph.outputs) { cameraRequest += 1 }
            } else if graph.mode == .paired || graph.outputs.isEmpty {
                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(graph.originals.indices, id: \.self) { index in
                        VStack(alignment: .leading, spacing: 5) {
                            Text(graph.originals[index]).foregroundStyle(.secondary)
                            if graph.outputs.indices.contains(index) {
                                Text(graph.outputs[index]).font(.body.weight(.medium))
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                        Divider()
                    }
                }.padding(16).background(.background.opacity(0.8), in: .rect(cornerRadius: 22))
            } else {
                result
            }
            HStack {
                Button(tr("graph_edit"), systemImage: "pencil") { editing = true }
                    .buttonStyle(.glass).accessibilityIdentifier("graph.correct")
                Spacer()
                if graph.mode != .translated && !graph.outputs.isEmpty { outputActions }
                else { readButton(original: true) }
            }
        }
    }

    private var result: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                Text(tr("graph_result")).font(.subheadline.bold()).foregroundStyle(Color.jade)
                Spacer()
                if let id = graph.resultID, let item = graph.history.items.first(where: { $0.id == id }) {
                    Button(tr("graph_favorite"), systemImage: item.favorite ? "star.fill" : "star") {
                        graph.history.favorite(id)
                    }.labelStyle(.iconOnly).tint(item.favorite ? Color.orange : Color.jade)
                }
            }
            Text(graph.translation).font(.title3).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("graph.output")
            HStack { Spacer(); outputActions }
        }
        .padding(18)
        .background(Color.sage.opacity(0.38), in: .rect(cornerRadius: 25))
    }

    @ViewBuilder private var outputActions: some View {
        readButton(original: false)
        Button(tr(copied ? "copied" : "copy_text"), systemImage: copied ? "checkmark" : "doc.on.doc") {
            UIPasteboard.general.string = graph.translation
            copied = true
        }
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(1.5))
            copied = false
        }
        .accessibilityIdentifier("graph.copy")
        .labelStyle(.iconOnly).buttonStyle(.glass)
        ShareLink(item: graph.translation) { Label(tr("share"), systemImage: "square.and.arrow.up") }
            .labelStyle(.iconOnly).buttonStyle(.glass)
    }

    private func readButton(original: Bool) -> some View {
        let reading = reader.original == original
        return Button(tr(reading ? "stop" : "graph_read"), systemImage: reading ? "stop.fill" : "speaker.wave.2") {
            reader.stop()
            guard !reading else { return }
            let text = original ? graph.original : graph.translation
            let language = original ? graph.actualSource : graph.target
            if !reader.read(text, language: language, original: original) {
                graph.error = tr("graph_no_voice")
            }
        }
        .labelStyle(.iconOnly).buttonStyle(.glass)
        .disabled(model.active)
    }
}

private struct SourceEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var lines: [String]
    let onSave: ([String]) -> Void
    var body: some View {
        NavigationStack {
            List(lines.indices, id: \.self) { index in
                TextField(tr("graph_original"), text: $lines[index], axis: .vertical)
            }
            .navigationTitle(tr("graph_edit"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(tr("cancel")) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(tr("save")) { onSave(lines); dismiss() }
                        .disabled(lines.contains { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
                }
            }
        }
    }
}
