import SwiftUI
import UniformTypeIdentifiers

struct SessionListView: View {
    let library: SessionLibrary
    let onSelect: () -> Void
    var title = tr("sessions")
    @State private var search = ""
    @State private var actions = SessionActions()

    var body: some View {
        let sessions = library.sessions
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = query.isEmpty ? sessions : sessions.filter { $0.title.localizedStandardContains(query) }
        let groups = Dictionary(grouping: matches) { SessionGroup.of(updatedAtMs: $0.updatedAtMs) }
        List {
            Section {
                Button {
                    show(nil)
                } label: {
                    Label(tr("new_session"), systemImage: "square.and.pencil")
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .accessibilityIdentifier("history.new")
            } footer: {
                if !library.saveSessions { Text(tr("history_off")) }
            }
            if !library.loaded {
                ProgressView().frame(maxWidth: .infinity).listRowBackground(Color.clear)
            } else if matches.isEmpty {
                ContentUnavailableView(tr(sessions.isEmpty ? "empty_history" : "no_matching_sessions"),
                                       systemImage: sessions.isEmpty ? "clock" : "magnifyingglass")
                    .listRowBackground(Color.clear)
            } else {
                ForEach(SessionGroup.allCases, id: \.rawValue) { group in
                    if let files = groups[group] {
                        Section(group.title) {
                            ForEach(files) { file in
                                item(file, group: group)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle(title)
        .navigationSubtitle(sessions.isEmpty ? "" : tr("session_count", sessions.count))
        .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .automatic), prompt: tr("search_sessions"))
        .modifier(SessionDialogs(library: library, actions: $actions))
    }

    private func show(_ id: String?) {
        library.selectedID = id
        search = ""
        onSelect()
    }

    private func item(_ file: SessionRecord, group: SessionGroup) -> some View {
        let active = file.id == library.recordingID
        let selected = file.id == library.selectedID
        let updated = Date(timeIntervalSince1970: Double(file.updatedAtMs) / 1000)
        return HStack(spacing: 8) {
            Button {
                show(file.id)
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: active ? "waveform" : "text.bubble")
                        .symbolEffect(.variableColor.iterative, isActive: active)
                        .font(.title3)
                        .foregroundStyle(active ? .red : .accentColor)
                        .frame(width: 26)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(file.title).lineLimit(2).fontWeight(.medium)
                        HStack(spacing: 8) {
                            Text(updated, format: .dateTime.hour().minute().month(group == .today ? .omitted : .abbreviated)
                                .day(group == .today ? .omitted : .defaultDigits))
                            if active {
                                Text(tr("recording")).foregroundStyle(.red).bold()
                            } else if file.hasAudio {
                                Label(SessionAudioTimeline.formatTime(ms: file.totalAudioDurationMs), systemImage: "waveform")
                                    .foregroundStyle(Color.jade)
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    if selected {
                        Image(systemName: "checkmark").font(.callout.bold()).foregroundStyle(.tint)
                    }
                }
                .contentShape(Rectangle())
                .padding(.vertical, 5)
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
            Menu {
                actions.options(file: file, active: active, action: $actions)
            } label: {
                Image(systemName: "ellipsis")
                    .frame(width: 36, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(tr("session_actions"))
        }
        .contextMenu { actions.options(file: file, active: active, action: $actions) }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if !active {
                Button(tr("delete"), systemImage: "trash", role: .destructive) { actions.deleting = file }
            }
            Button(tr("rename"), systemImage: "pencil") { actions.rename(file) }.tint(.indigo)
        }
        .swipeActions(edge: .leading, allowsFullSwipe: false) {
            Button(tr("export"), systemImage: "square.and.arrow.up") { actions.exporting = file }.tint(.accentColor)
        }
    }
}

/// Actions for the session shown in the transcript header.
struct SessionMenu: View {
    let library: SessionLibrary
    @State private var actions = SessionActions()

    var body: some View {
        Menu {
            if let file = library.selected {
                actions.options(file: file, active: file.id == library.recordingID, action: $actions)
            }
        } label: {
            Label(tr("session_actions"), systemImage: "ellipsis")
                .frame(width: 44, height: 44).contentShape(.rect)
        }
        .disabled(library.selected == nil)
        .accessibilityIdentifier("session.actions")
        .modifier(SessionDialogs(library: library, actions: $actions))
    }
}

private struct SessionActions {
    var renaming: SessionRecord?
    var draft = ""
    var deleting: SessionRecord?
    var exporting: SessionRecord?

    mutating func rename(_ file: SessionRecord) {
        draft = file.title
        renaming = file
    }

    @ViewBuilder
    func options(file: SessionRecord, active: Bool, action: Binding<Self>) -> some View {
        Button(tr("rename"), systemImage: "pencil") { action.wrappedValue.rename(file) }
        Button(tr("export"), systemImage: "square.and.arrow.up") { action.wrappedValue.exporting = file }
        Divider()
        Button(tr(active ? "cannot_delete_recording" : "delete"), systemImage: "trash", role: .destructive) {
            action.wrappedValue.deleting = file
        }
        .disabled(active)
    }
}

private struct SessionDialogs: ViewModifier {
    let library: SessionLibrary
    @Binding var actions: SessionActions

    func body(content: Content) -> some View {
        content
            .alert(tr("rename_session"), isPresented: presented($actions.renaming), presenting: actions.renaming) { file in
                TextField(tr("rename_session"), text: $actions.draft)
                Button(tr("save")) { library.rename(id: file.id, title: actions.draft) }
                Button(tr("cancel"), role: .cancel) {}
            } message: { _ in
                Text(tr("automatic_title"))
            }
            .alert(tr("delete_session_question"), isPresented: presented($actions.deleting), presenting: actions.deleting) { file in
                Button(tr("delete"), role: .destructive) { library.delete(id: file.id) }
                Button(tr("cancel"), role: .cancel) {}
            } message: { file in
                Text(tr("delete_session_detail", file.title))
            }
            .sheet(item: $actions.exporting) { file in SessionExportView(file: file, store: library.store) }
    }

    private func presented(_ record: Binding<SessionRecord?>) -> Binding<Bool> {
        Binding(get: { record.wrappedValue != nil }, set: { if !$0 { record.wrappedValue = nil } })
    }
}

struct ClearSessionsButton: View {
    let library: SessionLibrary
    var onBeforeClear: () -> Void = {}
    @State private var confirming = false

    var body: some View {
        Button(tr("delete_sessions"), systemImage: "trash", role: .destructive) { confirming = true }
            .disabled(!library.loaded || library.recordingID != nil || library.sessions.isEmpty)
            .alert(tr("delete_all_question"), isPresented: $confirming) {
                Button(tr("delete_all"), role: .destructive) {
                    onBeforeClear()
                    library.deleteAll()
                }
                Button(tr("cancel"), role: .cancel) {}
            } message: {
                Text(tr("delete_all_detail"))
            }
    }
}

struct ClearAudioButton: View {
    let library: SessionLibrary
    var onBeforeClear: () -> Void = {}
    @State private var confirming = false

    var body: some View {
        let hasAudio = library.audioStorageBytes > 0 || library.sessions.contains(where: \.hasAudio)
        Button(tr("clear_audio_only"), systemImage: "waveform.slash", role: .destructive) { confirming = true }
            .disabled(!library.loaded || library.recordingID != nil || !hasAudio)
            .accessibilityIdentifier("settings.clearAudio")
            .alert(tr("clear_audio_question"), isPresented: $confirming) {
                Button(tr("clear_audio_confirm"), role: .destructive) {
                    onBeforeClear()
                    library.clearAllAudio()
                }
                Button(tr("cancel"), role: .cancel) {}
            } message: {
                Text(tr("clear_audio_detail"))
            }
    }
}

/// Compact Liquid Glass mini-player shown on completed sessions that contain recorded original audio.
struct SessionAudioPlayerBar: View {
    let session: SessionRecord
    let store: SessionStore
    let player: SessionAudioPlayer
    @Binding var collapsed: Bool
    var canCollapse = true

    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var dragging = false
    @State private var dragMs: Double = 0
    @State private var exporting = false
    @State private var saveTask: Task<Void, Never>?
    @State private var exportDocument: AudioExportDocument?
    @State private var exportTempDir: URL?
    @State private var showingFileExporter = false
    @State private var exportError: String?

    private var totalMs: Double {
        max(1, Double(player.totalDurationMs > 0 ? player.totalDurationMs : session.totalAudioDurationMs))
    }

    private var displayedMs: Int64 {
        dragging ? Int64(dragMs.rounded()) : player.currentTimeMs
    }

    private func rateLabel(_ rate: Float) -> String {
        rate == Float(Int(rate)) ? "\(Int(rate))×" : String(format: "%g×", rate)
    }

    private func toggleCollapsed() {
        if reduced {
            collapsed.toggle()
        } else {
            withAnimation(.snappy(duration: 0.24)) {
                collapsed.toggle()
            }
        }
    }

    var body: some View {
        let totalLabel = SessionAudioTimeline.formatTime(ms: Int64(totalMs))
        let currentLabel = SessionAudioTimeline.formatTime(ms: displayedMs)
        let exportName = SessionExport.audioFileName(session)
        let errorText = exportError ?? player.error
        let isCollapsed = collapsed && canCollapse && errorText == nil
        let progress = min(1, max(0, Double(displayedMs) / totalMs))
        let nonDefaultSpeed = abs(player.rate - 1.0) > 0.01

        VStack(spacing: 0) {
            VStack(spacing: 8) {
                HStack(spacing: isCollapsed ? 10 : 8) {
                    Button {
                        player.togglePlayPause()
                    } label: {
                        Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                            .font(isCollapsed ? .subheadline.weight(.semibold) : .headline)
                            .frame(width: isCollapsed ? 30 : 34, height: isCollapsed ? 30 : 34)
                    }
                    .buttonStyle(.glassProminent)
                    .tint(.deepJade)
                    .disabled(!player.hasPlayableAudio)
                    .accessibilityLabel(tr(player.isPlaying ? "audio_player_pause" : "audio_player_play"))
                    .accessibilityIdentifier("audio.playPause")

                    if isCollapsed {
                        Button {
                            toggleCollapsed()
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "waveform")
                                    .symbolEffect(.variableColor.iterative, isActive: player.isPlaying && !reduced)
                                    .font(.subheadline)
                                    .foregroundStyle(Color.jade)
                                Text("\(currentLabel) / \(totalLabel)")
                                    .font(.caption.monospacedDigit().weight(.medium))
                                    .foregroundStyle(player.isPlaying ? .primary : .secondary)
                                    .lineLimit(1)
                                if nonDefaultSpeed {
                                    Text(rateLabel(player.rate))
                                        .font(.caption2.monospacedDigit().weight(.semibold))
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(.primary.opacity(0.08), in: Capsule())
                                }
                                if exporting {
                                    ProgressView().controlSize(.mini)
                                }
                                Spacer(minLength: 0)
                            }
                            .frame(minHeight: 32)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(tr("audio_player_expand"))
                    } else {
                        Slider(
                            value: Binding(
                                get: { dragging ? dragMs : Double(player.currentTimeMs) },
                                set: { value in
                                    dragging = true
                                    dragMs = value
                                }
                            ),
                            in: 0...totalMs,
                            onEditingChanged: { editing in
                                if editing {
                                    dragging = true
                                    dragMs = Double(player.currentTimeMs)
                                } else {
                                    let target = Int64(dragMs.rounded())
                                    dragging = false
                                    player.seek(toMs: target)
                                }
                            }
                        )
                        .tint(.jade)
                        .disabled(!player.hasPlayableAudio)
                        .accessibilityLabel(tr("audio_player_progress"))
                        .accessibilityIdentifier("audio.scrubber")

                        Menu {
                            ForEach(SessionAudioPlayer.supportedRates, id: \.self) { option in
                                Button {
                                    player.setRate(option)
                                } label: {
                                    if option == player.rate {
                                        Label(rateLabel(option), systemImage: "checkmark")
                                    } else {
                                        Text(rateLabel(option))
                                    }
                                }
                            }
                        } label: {
                            Text(rateLabel(player.rate))
                                .font(.caption.weight(.semibold))
                                .monospacedDigit()
                                .frame(minWidth: 38, minHeight: 28)
                        }
                        .buttonStyle(.glass)
                        .accessibilityLabel(tr("audio_player_speed"))
                        .accessibilityIdentifier("audio.speed")
                    }

                    if canCollapse {
                        Button {
                            toggleCollapsed()
                        } label: {
                            Image(systemName: "chevron.down")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .rotationEffect(.degrees(isCollapsed ? 0 : 180))
                                .frame(width: 30, height: 30)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(tr(isCollapsed ? "audio_player_expand" : "audio_player_collapse"))
                        .accessibilityIdentifier("audio.collapseToggle")
                    }
                }

                if !isCollapsed {
                    HStack(spacing: 12) {
                        Text("\(currentLabel) / \(totalLabel)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                        if exporting {
                            HStack(spacing: 5) {
                                ProgressView().controlSize(.mini)
                                Text(tr("audio_export_merging")).font(.caption).foregroundStyle(.secondary)
                            }
                        } else {
                            Button {
                                startAudioSave()
                            } label: {
                                Label(tr("audio_export_save"), systemImage: "folder")
                                    .font(.caption.weight(.medium))
                            }
                            .buttonStyle(.borderless)
                            .disabled(!player.hasPlayableAudio)
                            .accessibilityIdentifier("audio.save")

                            ShareLink(
                                item: SessionAudioTransferable(session: session, store: store),
                                preview: SharePreview(exportName, image: Image(systemName: "waveform"))
                            ) {
                                Label(tr("audio_export_share"), systemImage: "square.and.arrow.up")
                                    .font(.caption.weight(.medium))
                            }
                            .buttonStyle(.borderless)
                            .disabled(!player.hasPlayableAudio)
                            .accessibilityIdentifier("audio.share")
                        }
                    }
                    .transition(.opacity)

                    if let errorText {
                        Text(errorText)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, isCollapsed ? 7 : 10)

            if isCollapsed {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Rectangle()
                            .fill(Color.primary.opacity(0.1))
                        if progress > 0 {
                            Rectangle()
                                .fill(Color.jade)
                                .frame(width: geo.size.width * progress)
                        }
                    }
                }
                .frame(height: 2.5)
                .accessibilityHidden(true)
            }
        }
        .clipShape(.rect(cornerRadius: 18))
        .glassEffect(in: .rect(cornerRadius: 18))
        .onChange(of: isCollapsed) { _, nowCollapsed in
            if nowCollapsed {
                dragging = false
            }
        }
        .fileExporter(
            isPresented: $showingFileExporter,
            document: exportDocument,
            contentType: .mpeg4Audio,
            defaultFilename: exportDocument?.filename ?? exportName
        ) { result in
            cleanupTempExport()
            if case .failure = result {
                exportError = tr("save_failed")
            }
        }
        .onDisappear {
            saveTask?.cancel()
            saveTask = nil
            exporting = false
            if !showingFileExporter { cleanupTempExport() }
        }
    }

    private func startAudioSave() {
        exportError = nil
        exporting = true
        saveTask = Task { @MainActor [session, store] in
            defer { exporting = false }
            do {
                let prepared = try await SessionAudioMerger.prepareExportURL(for: session, store: store)
                let temporary = prepared.isTemporary ? prepared.url.deletingLastPathComponent() : nil
                guard !Task.isCancelled else {
                    if let temporary { try? FileManager.default.removeItem(at: temporary) }
                    return
                }
                exportDocument = AudioExportDocument(fileURL: prepared.url, filename: SessionExport.audioFileName(session))
                exportTempDir = temporary
                showingFileExporter = true
            } catch {
                if !Task.isCancelled { exportError = tr("audio_export_failed") }
            }
        }
    }

    private func cleanupTempExport() {
        exportDocument = nil
        if let dir = exportTempDir {
            exportTempDir = nil
            try? FileManager.default.removeItem(at: dir)
        }
    }
}

struct SessionAudioTransferable: Transferable {
    let session: SessionRecord
    let store: SessionStore

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .mpeg4Audio) { item in
            let url = try await SessionAudioMerger.prepareFriendlyShareURL(
                for: item.session,
                store: item.store
            )
            return SentTransferredFile(url, allowAccessingOriginalFile: false)
        }
    }
}

struct AudioExportDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.mpeg4Audio] }
    let fileURL: URL

    let filename: String?
    init(fileURL: URL, filename: String? = nil) {
        self.fileURL = fileURL
        self.filename = filename
    }
    init(configuration: ReadConfiguration) throws {
        throw CocoaError(.fileReadUnsupportedScheme)
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        try FileWrapper(url: fileURL, options: .immediate)
    }
}

private struct SessionExportView: View {
    let file: SessionRecord
    let store: SessionStore
    @Environment(\.dismiss) private var dismiss
    @State private var format = SessionExportFormat.txt
    @State private var content = SessionExportContent.bilingual
    @State private var audioExporting = false
    @State private var audioSaved = false
    @State private var audioFailed = false
    @State private var audioDocument: AudioExportDocument?
    @State private var audioTempDir: URL?
    @State private var showingAudioExporter = false

    var body: some View {
        let text = SessionExport.render(file, format: format, content: content)
        let name = SessionExport.fileName(file, format: format)
        let audioName = SessionExport.audioFileName(file)
        NavigationStack {
            Form {
                if file.hasAudio {
                    Section(tr("audio_export_section")) {
                        HStack {
                            Label(audioName, systemImage: "waveform")
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Text(SessionAudioTimeline.formatTime(ms: file.totalAudioDurationMs))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        ShareLink(
                            item: SessionAudioTransferable(session: file, store: store),
                            preview: SharePreview(audioName, image: Image(systemName: "waveform"))
                        ) {
                            Label(tr("audio_export_share"), systemImage: "square.and.arrow.up")
                        }
                        Button {
                            prepareAudioSave()
                        } label: {
                            HStack {
                                Label(
                                    audioExporting ? tr("audio_export_merging") : (audioSaved ? tr("saved") : tr("audio_export_save")),
                                    systemImage: audioSaved ? "checkmark" : "folder"
                                )
                                if audioExporting {
                                    Spacer()
                                    ProgressView().controlSize(.small)
                                }
                            }
                        }
                        .disabled(audioExporting)
                        .fileExporter(
                            isPresented: $showingAudioExporter,
                            document: audioDocument,
                            contentType: .mpeg4Audio,
                            defaultFilename: audioName
                        ) { result in
                            audioDocument = nil
                            if let dir = audioTempDir {
                                audioTempDir = nil
                                try? FileManager.default.removeItem(at: dir)
                            }
                            switch result {
                            case .success: audioSaved = true
                            case .failure: audioFailed = true
                            }
                        }
                        .alert(tr("audio_export_failed"), isPresented: $audioFailed) {
                            Button(tr("ok"), role: .cancel) {}
                        }
                    }
                }
                Section {
                    Picker(tr("format"), selection: $format) {
                        ForEach(SessionExportFormat.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    Picker(tr("content"), selection: $content) {
                        ForEach(SessionExportContent.allCases) { Text($0.title).tag($0) }
                    }
                } footer: {
                    Text(tr("export_hint"))
                }
                Section(tr("export_preview")) {
                    Text(verbatim: String(text.prefix(1200)) + (text.count > 1200 ? "…" : ""))
                        .font(.callout.monospaced())
                        .lineLimit(10)
                        .textSelection(.enabled)
                }
                Section {
                    TextExportActions(text: text, name: name)
                }
            }
            .navigationTitle(tr("export_session"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(role: .close) { dismiss() } }
            }
        }
        .presentationDetents([.large])
    }

    private func prepareAudioSave() {
        audioExporting = true
        audioSaved = false
        let file = self.file
        let store = self.store
        Task {
            do {
                let prepared = try await SessionAudioMerger.prepareExportURL(for: file, store: store)
                await MainActor.run {
                    audioExporting = false
                    audioDocument = AudioExportDocument(fileURL: prepared.url)
                    audioTempDir = prepared.isTemporary ? prepared.url.deletingLastPathComponent() : nil
                    showingAudioExporter = true
                }
            } catch {
                await MainActor.run {
                    audioExporting = false
                    audioFailed = true
                }
            }
        }
    }
}

/// Shared by session and error-log exports. No temporary export is staged in the app's documents.
struct TextExportActions: View {
    let text: String
    let name: String
    var shareTitle = tr("share")
    var saveTitle = tr("save_to_file")
    var copyTitle = tr("copy")
    @State private var saving = false
    @State private var saved = false
    @State private var copied = false
    @State private var failed = false

    var body: some View {
        ShareLink(item: text, subject: Text(name)) {
            Label(shareTitle, systemImage: "square.and.arrow.up")
        }
        Button(saved ? tr("saved") : saveTitle, systemImage: saved ? "checkmark" : "folder") {
            saving = true
        }
        .fileExporter(isPresented: $saving, document: ExportDocument(text: text.hasSuffix("\n") ? text : text + "\n"),
                      contentType: name.hasSuffix(".md") ? ExportDocument.markdown : .plainText,
                      defaultFilename: name) { result in
            switch result {
            case .success: saved = true
            case .failure: failed = true
            }
        }
        .alert(tr("save_failed"), isPresented: $failed) { Button(tr("ok"), role: .cancel) {} }
        Button(copied ? tr("copied") : copyTitle, systemImage: copied ? "checkmark" : "doc.on.doc") {
            UIPasteboard.general.string = text
            copied = true
        }
        .onChange(of: text) {
            saved = false
            copied = false
        }
    }
}

private struct ExportDocument: FileDocument {
    static let markdown = UTType(filenameExtension: "md") ?? UTType(importedAs: "net.daringfireball.markdown", conformingTo: .plainText)
    static var readableContentTypes: [UTType] { [.plainText, markdown] }
    var text: String

    init(text: String) { self.text = text }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        text = String(decoding: data, as: UTF8.self)
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}
