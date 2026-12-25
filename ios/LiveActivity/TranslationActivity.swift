import ActivityKit
import AppIntents
import Foundation

struct TranslationActivity: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        let status: String
        let translation: String
    }

    let title: String
    let stopLabel: String
    let start: Date
    let session: String
}

struct StopTranslationIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Stop translation"
    static let isDiscoverable = false

    @Parameter(title: "Session") var session: String
    @MainActor static var onStop: ((String) -> Void)?

    init() {}
    init(session: String) { self.session = session }

    @MainActor
    func perform() async throws -> some IntentResult {
        Self.onStop?(session)
        return .result()
    }
}
