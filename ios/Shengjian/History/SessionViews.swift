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
                        HStack {
                            Text(updated, format: .dateTime.hour().minute().month(group == .today ? .omitted : .abbreviated)
                                .day(group == .today ? .omitted : .defaultDigits))
                            if active {
                                Text(tr("recording")).foregroundStyle(.red).bold()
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
            .sheet(item: $actions.exporting) { file in SessionExportView(file: file) }
    }

    private func presented(_ record: Binding<SessionRecord?>) -> Binding<Bool> {
        Binding(get: { record.wrappedValue != nil }, set: { if !$0 { record.wrappedValue = nil } })
    }
}

struct ClearSessionsButton: View {
    let library: SessionLibrary
    @State private var confirming = false

    var body: some View {
        Button(tr("delete_sessions"), systemImage: "trash", role: .destructive) { confirming = true }
            .disabled(!library.loaded || library.recordingID != nil || library.sessions.isEmpty)
            .alert(tr("delete_all_question"), isPresented: $confirming) {
                Button(tr("delete_all"), role: .destructive) { library.deleteAll() }
                Button(tr("cancel"), role: .cancel) {}
            } message: {
                Text(tr("delete_all_detail"))
            }
    }
}

private struct SessionExportView: View {
    let file: SessionRecord
    @Environment(\.dismiss) private var dismiss
    @State private var format = SessionExportFormat.txt
    @State private var content = SessionExportContent.bilingual

    var body: some View {
        let text = SessionExport.render(file, format: format, content: content)
        let name = SessionExport.fileName(file, format: format)
        NavigationStack {
            Form {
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
