import SwiftUI

struct GraphAISettings: View {
    @State private var endpoint = UserDefaults.standard.string(forKey: GraphAIProfile.endpointPreference) ?? ""
    @State private var model = UserDefaults.standard.string(forKey: GraphAIProfile.modelPreference) ?? ""
    @State private var key = ""
    @State private var message = ""
    @State private var failed = false
    @State private var testing: Task<Void, Never>?

    static var isConfigured: Bool { (try? GraphAIProfile.saved().credential()) != nil }

    private var hasKey: Bool {
        guard let profile = try? GraphAIProfile(endpoint: endpoint, model: model) else { return false }
        return (try? profile.credential()) != nil
    }

    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading) {
                    Text(tr("endpoint")).font(.subheadline)
                    TextField("https://api.openai.com/v1/chat/completions", text: Binding(
                        get: { endpoint },
                        set: { if endpoint != $0 { key = ""; endpoint = $0 } }
                    ), axis: .vertical)
                    .keyboardType(.URL)
                    .accessibilityIdentifier("graph.endpoint")
                }
                VStack(alignment: .leading) {
                    Text(tr("model_id")).font(.subheadline)
                    TextField(tr("model_id"), text: $model)
                        .accessibilityIdentifier("graph.model")
                }
                VStack(alignment: .leading) {
                    Text(tr("api_key")).font(.subheadline)
                    SecureField(tr(hasKey ? "key_saved" : "enter_service_key"), text: $key)
                        .accessibilityIdentifier("graph.key")
                }
            } header: {
                Text("OpenAI · Chat Completions")
            } footer: {
                Text(tr("gt_privacy"))
            }
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .disabled(testing != nil)

            Section {
                if testing != nil {
                    Button { testing?.cancel() } label: {
                        HStack { ProgressView(); Text(tr("cancel_connection")) }
                    }
                } else {
                    Button(tr("test_connection"), action: test)
                        .accessibilityIdentifier("graph.probe")
                }
                Button(tr("save"), action: save)
                    .disabled(testing != nil)
                    .accessibilityIdentifier("graph.save")
            } footer: {
                if !message.isEmpty {
                    Label(message, systemImage: failed ? "exclamationmark.circle" : "checkmark.circle")
                        .foregroundStyle(failed ? Color.red : Color.jade)
                }
            }
        }
        .navigationTitle(tr("gt_title"))
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: endpoint) { message = "" }
        .onChange(of: model) { message = "" }
        .onChange(of: key) { if !key.isEmpty { message = "" } }
        .onDisappear { testing?.cancel() }
    }

    private func save() {
        do {
            let profile = try GraphAIProfile(endpoint: endpoint, model: model)
            try profile.save(key)
            key = ""
            failed = false
            message = tr("saved")
        } catch {
            failed = true
            message = error.localizedDescription
        }
    }

    private func test() {
        guard testing == nil else { return }
        message = ""
        testing = Task {
            defer { testing = nil }
            do {
                let profile = try GraphAIProfile(endpoint: endpoint, model: model)
                let sample = GraphTranslationJob(id: UUID(), texts: ["Hello!"], source: "en", target: "zh-Hans", ai: true)
                _ = try await profile.translate(sample, key: profile.credential(key))
                try Task.checkCancellation()
                failed = false
                message = tr("gt_verified")
            } catch {
                guard !Task.isCancelled else { return }
                failed = true
                message = tr("test_failure", error.localizedDescription)
            }
        }
    }
}
