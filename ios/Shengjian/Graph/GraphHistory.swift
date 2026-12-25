import SwiftUI

/// The image stays in the editor. Only completed pairs can enter this store.
struct GraphRecord: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let date: Date
    let originals: [String]
    let translations: [String]
    let source: String
    let target: String
    let photo: Bool
    let ai: Bool
    var favorite = false

    var original: String { originals.joined(separator: "\n") }
    var translation: String { translations.joined(separator: "\n") }

    func matches(_ query: String) -> Bool {
        query.isEmpty || original.localizedStandardContains(query) || translation.localizedStandardContains(query)
    }
}

struct GraphStore: Sendable {
    let directory: URL
    init(directory: URL = URL.applicationSupportDirectory.appending(path: "graph-v1", directoryHint: .isDirectory)) {
        self.directory = directory
    }

    func read() throws -> [GraphRecord] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        let decoder = JSONDecoder()
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }.compactMap { file in
                guard let item = try? decoder.decode(GraphRecord.self, from: Data(contentsOf: file)),
                      !item.originals.isEmpty, item.translations.count == item.originals.count,
                      item.id.uuidString == file.deletingPathExtension().lastPathComponent else { return nil }
                return item
            }.sorted { $0.date > $1.date }
    }

    func write(_ item: GraphRecord) throws {
        var folder = directory
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        try JSONEncoder().encode(item).write(to: folder.appending(path: item.id.uuidString + ".json"),
                                             options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    func remove(_ id: UUID?) throws {
        let target = id.map { directory.appending(path: $0.uuidString + ".json") } ?? directory
        if FileManager.default.fileExists(atPath: target.path) {
            try FileManager.default.removeItem(at: target)
        }
    }
}

@MainActor @Observable
final class GraphHistory {
    private(set) var items: [GraphRecord] = []
    private(set) var loaded = false
    var failed = false
    private let store: GraphStore
    private let queue = DispatchQueue(label: "shengjian.graph.history", qos: .utility)

    init(store: GraphStore) {
        self.store = store
        queue.async { [weak self] in
            let existing = try? store.read()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let seen = Set(self.items.map(\.id))
                self.items += (existing ?? []).filter { !seen.contains($0.id) }
                self.loaded = true
                if existing == nil { self.failed = true }
            }
        }
    }

    private func persist(_ action: @escaping @Sendable (GraphStore) throws -> Void) {
        queue.async { [weak self, store] in
            do { try action(store) }
            catch {
                let snapshot = try? store.read()
                DispatchQueue.main.async { [weak self] in
                    if let snapshot { self?.items = snapshot }
                    self?.failed = true
                }
            }
        }
    }

    func save(_ item: GraphRecord) {
        items.removeAll { $0.id == item.id }
        items.insert(item, at: 0)
        persist { try $0.write(item) }
    }

    func favorite(_ id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].favorite.toggle()
        let edited = items[index]
        persist { try $0.write(edited) }
    }

    func remove(_ id: UUID?) {
        guard loaded else { return }
        items.removeAll { id == nil || $0.id == id }
        persist { try $0.remove(id) }
    }
}

struct GraphHistoryView: View {
    let model: RecorderModel
    @State private var query = ""
    @State private var favorites = false
    @State private var clearing = false

    var body: some View {
        @Bindable var history = model.graph.history
        let filter = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let items = history.items.filter { (!favorites || $0.favorite) && $0.matches(filter) }
        List {
            if !history.loaded {
                ProgressView().frame(maxWidth: .infinity)
            } else if items.isEmpty {
                ContentUnavailableView(tr("graph_empty"), systemImage: favorites ? "star" : "text.viewfinder")
                    .listRowBackground(Color.clear).accessibilityIdentifier("graph.history.empty")
            } else {
                ForEach(items) { item in
                    Button {
                        model.graph.open(item)
                        model.navigate(.graph)
                    } label: {
                        VStack(alignment: .leading, spacing: 7) {
                            HStack {
                                Image(systemName: item.photo ? "photo" : "text.alignleft")
                                Text(GraphLanguages.name(item.source) + " → " + GraphLanguages.name(item.target))
                                    .lineLimit(1)
                                if item.ai { Text("AI").bold() }
                                if item.favorite { Image(systemName: "star.fill").foregroundStyle(.orange) }
                                Spacer()
                                Text(item.date, format: .dateTime.month().day().hour().minute())
                                    .foregroundStyle(.secondary)
                            }.font(.caption).foregroundStyle(Color.jade)
                            Text(item.original).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                            Text(item.translation).foregroundStyle(.primary).lineLimit(3)
                        }.padding(.vertical, 5).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .swipeActions {
                        Button(tr("delete"), systemImage: "trash", role: .destructive) { history.remove(item.id) }
                    }
                    .swipeActions(edge: .leading) {
                        Button(tr("graph_favorite"), systemImage: item.favorite ? "star.slash" : "star") {
                            history.favorite(item.id)
                        }.tint(.orange)
                    }
                    .contextMenu {
                        Button(tr("graph_favorite"), systemImage: item.favorite ? "star.slash" : "star") {
                            history.favorite(item.id)
                        }
                        Button(tr("copy_text"), systemImage: "doc.on.doc") { UIPasteboard.general.string = item.translation }
                        ShareLink(item: item.translation)
                    }
                }
            }
        }
        .navigationTitle(tr("graph_history"))
        .searchable(text: $query, prompt: tr("graph_search"))
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(tr("graph_favorite"), systemImage: favorites ? "star.fill" : "star") { favorites.toggle() }
                    .tint(favorites ? .orange : .jade)
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button(tr("clear_all_action"), systemImage: "trash") { clearing = true }
                    .disabled(history.items.isEmpty || !history.loaded)
            }
        }
        .confirmationDialog(tr("graph_confirm_clear"), isPresented: $clearing, titleVisibility: .visible) {
            Button(tr("delete_all"), role: .destructive) { history.remove(nil) }
            Button(tr("cancel"), role: .cancel) {}
        }
        .alert(tr("save_failed"), isPresented: $history.failed) { Button(tr("ok")) {} }
    }
}
