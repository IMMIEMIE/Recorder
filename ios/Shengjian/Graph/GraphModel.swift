import Foundation
import Observation
import NaturalLanguage

enum GraphLanguages {
    static let choices = ["zh-Hans", "zh-Hant", "en", "ja", "ko", "fr", "es", "de", "ru", "pt", "it",
                          "ar", "nl", "hi", "id", "pl", "th", "tr", "uk", "vi", "ta", "he", "sv", "el", "ro"]
    static func name(_ code: String) -> String {
        if code.isEmpty { return tr("source_language_auto") }
        let ui = InterfaceLanguage.selected
        let locale = ui == "system" ? Locale.autoupdatingCurrent : Locale(identifier: ui)
        return locale.localizedString(forIdentifier: code) ?? code
    }

    static func detect(_ text: String) -> String? {
        guard let language = NLLanguageRecognizer.dominantLanguage(for: String(text.prefix(1500))),
              language != .undetermined else { return nil }
        return language.rawValue
    }
}

enum GraphMode: String, CaseIterable {
    case image = "graph_image", paired = "bilingual", translated = "translation_only"
}

/// Each change invalidates the translation token, including changes to only one OCR box.
/// A response arriving after a cancellation must never change the sheet or its history.
@MainActor @Observable
final class GraphModel {
    let history: GraphHistory
    private let defaults: UserDefaults
    private(set) var page: ScanPage?
    private(set) var originals = [""]
    private(set) var outputs: [String] = []
    private(set) var source = ""
    private(set) var target: String
    private(set) var detected: String?
    private(set) var ai = false
    private(set) var job: GraphTranslationJob?
    private(set) var resultID: UUID?
    private var fromPhoto = false
    private var autoDraftID: UUID?
    @ObservationIgnored private var scheduled: Task<Void, Never>?
    var error: String?
    var scanning = false
    var mode: GraphMode = .paired
    var saveHistory: Bool {
        didSet { defaults.set(saveHistory, forKey: "graph.persist"); autoDraftID = nil }
    }
    var instant: Bool {
        didSet {
            defaults.set(instant, forKey: "graph.instant")
            if !instant { scheduled?.cancel() }
        }
    }

    init(defaults: UserDefaults = .standard, store: GraphStore = GraphStore()) {
        self.defaults = defaults
        history = GraphHistory(store: store)
        target = defaults.string(forKey: "graph.target") ?? "zh-Hans"
        // User defaults may come from a persisted switch or a launch argument.
        let saveKey = defaults.object(forKey: "graph.persist") == nil ? "sessions.persist.enabled" : "graph.persist"
        saveHistory = defaults.object(forKey: saveKey) == nil || defaults.bool(forKey: saveKey)
        instant = defaults.object(forKey: "graph.instant") == nil || defaults.bool(forKey: "graph.instant")
    }

    var original: String { originals.joined(separator: "\n") }
    var translation: String { outputs.joined(separator: "\n") }
    var canTranslate: Bool { !scanning && originals.contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } }
    var actualSource: String { source.isEmpty ? detected ?? "" : source }

    func cancel() {
        scheduled?.cancel()
        scheduled = nil
        job = nil
    }

    private func changed(schedule: Bool = true) {
        cancel()
        outputs = []
        detected = nil
        resultID = nil
        error = nil
        guard schedule && instant && !ai && canTranslate else { return }
        scheduled = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
            self?.request(automatic: true)
        }
    }

    func type(_ text: String) {
        let old = original
        if text.isEmpty || !text.hasPrefix(old) && !old.hasPrefix(text) { autoDraftID = nil }
        page = nil
        fromPhoto = false
        originals = [text]
        changed()
    }

    func clear() {
        page = nil
        mode = .paired
        fromPhoto = false
        autoDraftID = nil
        originals = [""]
        changed(schedule: false)
    }

    func imported(_ scan: ScanPage) {
        scanning = false
        page = scan
        originals = scan.blocks.map(\.text)
        fromPhoto = true
        mode = .image
        autoDraftID = nil
        changed()
    }

    func correct(_ blocks: [String]) {
        guard let current = page, blocks.count == current.blocks.count, blocks != originals,
              !blocks.contains(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else { return }
        page = ScanPage(image: current.image, blocks: zip(current.blocks, blocks).map {
            ImageBlock(text: $1, rect: $0.rect)
        })
        originals = blocks
        changed()
    }

    func selectSource(_ code: String) {
        guard code != source else { return }
        source = code
        autoDraftID = nil
        changed()
    }

    func selectTarget(_ code: String) {
        guard code != target else { return }
        target = code
        defaults.set(code, forKey: "graph.target")
        autoDraftID = nil
        changed()
    }

    func swap() {
        let previous = actualSource.isEmpty ? GraphLanguages.detect(original) : actualSource
        guard let previous, !previous.isEmpty else { error = tr("gt_detect"); return }
        if page == nil && !outputs.isEmpty { originals = [translation] }
        source = target
        target = previous
        autoDraftID = nil
        defaults.set(target, forKey: "graph.target")
        changed()
    }

    func useAI(_ on: Bool) {
        guard ai != on else { return }
        ai = on
        autoDraftID = nil
        changed()
    }

    func request(automatic: Bool = false) {
        guard canTranslate, !(automatic && ai) else { return }
        cancel()
        error = nil
        // A text entry can contain multiple lines. Preserve it as one passage for context.
        job = GraphTranslationJob(id: UUID(), texts: originals, source: source.isEmpty ? nil : source,
                                  target: target, ai: ai, automatic: automatic)
    }

    func finish(_ id: UUID, _ outcome: Result<GraphTranslationOutput, Error>) {
        guard let active = job, active.id == id else { return }
        job = nil
        switch outcome {
        case .failure(let failure):
            if !(failure is CancellationError) { error = failure.localizedDescription }
        case .success(let response):
            guard response.translations.count == originals.count else { error = tr("gt_response"); return }
            outputs = response.translations
            detected = response.source
            guard saveHistory else { return }
            let draft = active.automatic && page == nil
            let unlocked = autoDraftID.flatMap { id in history.items.first { $0.id == id && !$0.favorite } }
            let recordID = (draft ? unlocked?.id : nil) ?? UUID()
            autoDraftID = draft ? recordID : nil
            resultID = recordID
            history.save(GraphRecord(id: recordID, date: Date(), originals: originals, translations: outputs,
                                     source: response.source, target: target, photo: fromPhoto, ai: ai))
        }
    }

    func open(_ record: GraphRecord) {
        cancel()
        page = nil
        fromPhoto = record.photo
        originals = record.originals
        outputs = record.translations
        source = record.source
        detected = nil
        target = record.target
        ai = record.ai
        resultID = record.id
        mode = .paired
        autoDraftID = nil
        error = nil
    }
}
