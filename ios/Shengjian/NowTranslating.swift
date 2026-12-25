import ActivityKit
import Foundation

@MainActor
final class NowTranslating {
    typealias Content = TranslationActivity.ContentState
    private var activity: Activity<TranslationActivity>?
    private var latest: Content?
    private var sender: Task<Void, Never>?

    init() {
        for old in Activity<TranslationActivity>.activities {
            Task { await old.end(nil, dismissalPolicy: .immediate) }
        }
    }

    func begin(status: String, stop: @escaping () -> Void) {
        end()
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        let id = UUID().uuidString
        let attrs = TranslationActivity(title: tr("app_name"), stopLabel: tr("stop"), start: .now, session: id)
        let state = Content(status: status, translation: "")
        activity = try? Activity.request(attributes: attrs, content: .init(state: state, staleDate: nil))
        StopTranslationIntent.onStop = { if $0 == id { stop() } }
    }

    func update(status: String, translation: String) {
        guard let activity else { return }
        latest = Content(status: status, translation: String(translation.suffix(200)))
        guard sender == nil else { return }
        sender = Task { [weak self] in
            // Coalesce the partial tokens. Avoid displaying any text from a previous session.
            while let self, self.activity?.id == activity.id, !Task.isCancelled {
                guard let value = self.latest else { self.sender = nil; break }
                self.latest = nil
                if activity.content.state != value {
                    await activity.update(.init(state: value, staleDate: .now.addingTimeInterval(300)))
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    func end() {
        StopTranslationIntent.onStop = nil
        sender?.cancel()
        sender = nil
        latest = nil
        if let activity { Task { await activity.end(nil, dismissalPolicy: .immediate) } }
        activity = nil
    }
}
