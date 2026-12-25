import Foundation
import Translation

@MainActor
protocol DuoTranslating: AnyObject {
    func translate(_ job: GraphTranslationJob) async throws -> GraphTranslationOutput
    func cancel()
}

/// A conversation has a fixed language pair and only one active speaker.
/// Reuse the local model across consecutive sentences in the same direction.
/// Owning the session here also decouples translation from SwiftUI redraws.
@MainActor
final class DuoTranslator: DuoTranslating {
    private var session: TranslationSession?
    private var direction: (source: String, target: String)?

    func translate(_ job: GraphTranslationJob) async throws -> GraphTranslationOutput {
        try Task.checkCancellation()
        guard !job.ai, let source = job.source, job.texts.count == 1, let text = job.texts.first else {
            throw AIError.message(tr("gt_privacy"))
        }
        guard !job.translatableIndices.isEmpty, !job.sameLanguage(source) else {
            return GraphTranslationOutput(translations: [text], source: source)
        }
        let model: TranslationSession
        if let session, direction?.source == source, direction?.target == job.target {
            model = session
        } else {
            cancel()
            model = TranslationSession(installedSource: Locale.Language(identifier: source),
                                       target: Locale.Language(identifier: job.target))
            session = model
            direction = (source, job.target)
            let ready = await model.isReady
            try Task.checkCancellation()
            guard ready else {
                cancel()
                throw AIError.message(tr("duo_download"))
            }
        }
        do {
            let response = try await model.translate(text)
            try Task.checkCancellation()
            return GraphTranslationOutput(translations: [response.targetText], source: source)
        } catch {
            // A correction may already have installed a replacement session.
            if session === model { cancel() }
            if case TranslationError.notInstalled = error { throw AIError.message(tr("duo_download")) }
            throw error
        }
    }

    func cancel() {
        session?.cancel()
        session = nil
        direction = nil
    }
}
