import NaturalLanguage
import SwiftUI
import Translation

struct GraphTranslationJob: Identifiable, Sendable {
    let id: UUID
    let texts: [String]
    let source: String?
    let target: String
    let ai: Bool
    var automatic = false

    func resolveSource() throws -> String {
        if let source, !source.isEmpty { return source }
        let sample = texts.joined(separator: "\n").prefix(5000)
        // Numbers and punctuation can be put straight back into the same OCR boxes.
        guard sample.contains(where: \.isLetter) else { return target }
        if let language = NLLanguageRecognizer.dominantLanguage(for: String(sample)), language != .undetermined {
            return language.rawValue
        }
        if ai { return "und" }
        throw AIError.message(tr("gt_detect"))
    }

    func sameLanguage(_ resolved: String) -> Bool {
        let a = Locale.Language(identifier: resolved)
        let b = Locale.Language(identifier: target)
        return a.languageCode != nil && a.languageCode == b.languageCode && a.script == b.script
    }

    // OCR often puts a price or page number in its own box. Leave those boxes and
    // intentionally erased labels intact instead of sending blank text for translation.
    var translatableIndices: [Int] {
        texts.indices.filter { texts[$0].contains(where: \.isLetter) }
    }

    func replacing(_ indices: [Int], with words: [String]) throws -> [String] {
        guard indices.count == words.count else { throw AIError.message(tr("gt_response")) }
        var result = texts
        for (i, word) in zip(indices, words) { result[i] = word }
        return result
    }
}

struct GraphTranslationOutput: Sendable {
    let translations: [String]
    let source: String

    // Link each response to its original image region, regardless of completion order.
    static func ordered(_ responses: [TranslationSession.Response], count: Int) throws -> [String] {
        var result = Array(repeating: "", count: count)
        for response in responses {
            guard let identifier = response.clientIdentifier, let i = Int(identifier),
                  result.indices.contains(i), result[i].isEmpty,
                  !response.targetText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw AIError.message(tr("gt_response"))
            }
            result[i] = response.targetText
        }
        guard !result.contains("") else { throw AIError.message(tr("gt_response")) }
        return result
    }
}

extension View {
    func graphTranslation(job: GraphTranslationJob?,
                          completion: @escaping (UUID, Result<GraphTranslationOutput, Error>) -> Void) -> some View {
        background {
            if let job {
                // Keep the input editor and its keyboard alive across translation requests.
                GraphTranslationTask(job: job, completion: completion)
                    .id(job.id)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }
}

private struct GraphTranslationTask: View {
    let job: GraphTranslationJob
    let completion: (UUID, Result<GraphTranslationOutput, Error>) -> Void
    @State private var config: TranslationSession.Configuration?
    @State private var resolved = ""
    @State private var started = false
    @State private var session: TranslationSession?

    var body: some View {
        Color.clear
            .task {
                guard !started else { return }
                started = true
                do {
                    try Task.checkCancellation()
                    guard !job.texts.isEmpty else { throw AIError.message(tr("gt_detect")) }
                    resolved = try job.resolveSource()
                    let indices = job.translatableIndices
                    if indices.isEmpty || (job.sameLanguage(resolved) && (!job.ai || job.source != nil)) {
                        finish(.success(.init(translations: job.texts, source: resolved)))
                    } else if job.ai {
                        // A cloud job must originate from an explicit user action.
                        guard !job.automatic else { throw AIError.message(tr("gt_privacy")) }
                        let profile = try GraphAIProfile.saved()
                        let batch = GraphTranslationJob(id: job.id, texts: indices.map { job.texts[$0] },
                                                        source: job.source, target: job.target, ai: true)
                        let words = try await profile.translate(batch, key: profile.credential())
                        let translations = try job.replacing(indices, with: words)
                        finish(.success(.init(translations: translations, source: resolved)))
                    } else {
                        let source = Locale.Language(identifier: resolved)
                        let target = Locale.Language(identifier: job.target)
                        let status = await LanguageAvailability().status(from: source, to: target)
                        try Task.checkCancellation()
                        switch status {
                        case .installed: break
                        case .supported:
                            // Debounced typing must never keep asking for a download.
                            guard !job.automatic else { throw AIError.message(tr("gt_install")) }
                        case .unsupported: throw AIError.message(tr("gt_unavailable"))
                        @unknown default: throw AIError.message(tr("gt_unavailable"))
                        }
                        config = TranslationSession.Configuration(source: source, target: target)
                    }
                } catch { finish(.failure(error)) }
            }
            .translationTask(config) { apple in
                guard !Task.isCancelled, !job.ai, config != nil else { return }
                session = apple
                defer { session = nil }
                do {
                    if !(await apple.isReady) {
                        guard !job.automatic, apple.canRequestDownloads else { throw AIError.message(tr("gt_download")) }
                        try await apple.prepareTranslation()
                    }
                    try Task.checkCancellation()
                    let indices = job.translatableIndices
                    let requests = indices.enumerated().map { index, region in
                        TranslationSession.Request(sourceText: job.texts[region], clientIdentifier: String(index))
                    }
                    let responses = try await apple.translations(from: requests)
                    let ordered = try GraphTranslationOutput.ordered(responses, count: requests.count)
                    let translations = try job.replacing(indices, with: ordered)
                    finish(.success(.init(translations: translations, source: resolved)))
                } catch TranslationError.notInstalled {
                    finish(.failure(AIError.message(tr("gt_download"))))
                } catch { finish(.failure(error)) }
            }
            .onDisappear { session?.cancel() }
    }

    private func finish(_ result: Result<GraphTranslationOutput, Error>) {
        guard !Task.isCancelled else { return }
        completion(job.id, result)
    }
}
