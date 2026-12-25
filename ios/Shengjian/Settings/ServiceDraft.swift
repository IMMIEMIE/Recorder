import SwiftUI

/// A failed or pending test must never silently overwrite the last working key.
@MainActor @Observable
final class ServiceDraft {
    var profile = LiveServiceProfile() {
        didSet {
            if oldValue.endpoint != profile.endpoint || oldValue.id != profile.id { key = "" }
            edited()
        }
    }
    var key = "" { didSet { edited() } }
    var reveal = false
    var message = ""
    private(set) var rejected = false
    private var blockAutosave = false
    private var probeTask: Task<Void, Never>?

    private func edited() {
        blockAutosave = false
        rejected = false
        message = ""
    }

    func reset(to value: LiveServiceProfile) {
        profile = value
        key = ""
        reveal = false
    }

    func hasSavedKey(_ model: RecorderModel) -> Bool {
        if profile.endpoint == model.config.endpoint { return model.configuredHere }
        guard let key = try? model.config.validated(for: profile).credential() else { return false }
        return !key.isEmpty
    }

    @discardableResult
    func save(into model: RecorderModel, explicit: Bool = false) -> Bool {
        guard !model.testing else { return false }
        if !explicit && key.isEmpty && model.config.profile == profile { return true }
        guard !blockAutosave || explicit else { return false }
        do {
            let value = try model.config.validated(for: profile)
            try model.apply(value, key: key)
            reset(to: model.config.profile)
            message = tr("saved")
            return true
        } catch {
            message = InterfaceLanguage.message(error.localizedDescription)
            rejected = true
            return false
        }
    }

    func select(_ service: LiveServiceProfile, model: RecorderModel) {
        guard service.id != profile.id, save(into: model) else { return }
        reset(to: service)
        if !save(into: model) { return }
        message = ""
    }

    func restore(_ model: RecorderModel) {
        reset(to: profile.resetToDefault())
        if save(into: model, explicit: true) { message = tr("service_reset_done") }
    }

    func cancelTest() { probeTask?.cancel() }

    func test(_ model: RecorderModel) {
        guard !model.active, !model.testing else { return }
        model.testing = true
        blockAutosave = true
        rejected = false
        message = tr("test_in_progress")
        probeTask = Task {
            defer {
                model.testing = false
                probeTask = nil
            }
            do {
                let value = try model.config.validated(for: profile)
                let testSecret = try value.credential(replacing: key)
                guard !testSecret.isEmpty else { throw AIError.message(tr("err_missing_api_key")) }
                try await model.engine.test(configuration: value, key: testSecret)
                blockAutosave = false
                message = tr("test_succeeded")
            } catch is CancellationError {
                message = ""
            } catch {
                rejected = true
                message = tr("test_failure", InterfaceLanguage.message(error.localizedDescription))
            }
        }
    }
}
