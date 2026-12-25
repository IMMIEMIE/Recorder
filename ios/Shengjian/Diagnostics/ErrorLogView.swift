import SwiftUI

extension ErrorLogStore {
    /// Pass the credential only for redaction. This interface has no transcript or audio fields.
    func record(profile: LiveServiceProfile, diagnostics: LiveEndDiagnostics? = nil, secret: String,
                category: String, message: String = "", params: [String: String] = [:]) {
        var event = ErrorLogEvent(category: category)
        event.secrets = [secret]
        event.userMessage = message
        event.sessionParams = params
        if category == "audio_error" {
            event.protocolID = "audio-input"
            event.authMode = "none"
        } else {
            event.profileID = profile.id
            event.protocolID = profile.protocolID
            event.version = profile.version
            event.endpoint = profile.endpoint
            event.modelID = profile.modelID
            if profile.isVolcAst {
                event.authMode = "x-api-key"
                if !profile.sourceLanguage.isEmpty { event.sessionParams["sourceLanguage"] = profile.sourceLanguage }
                event.sessionParams["mode"] = params["audioOutput"] == "true" ? "s2s" : "s2t"
            } else if profile.isGeminiLive {
                let bearer = URL(string: profile.endpoint).map { GeminiLiveProtocol.usesBearerAuth(url: $0, key: secret) }
                event.authMode = bearer == true ? "authorization-bearer" : "x-goog-api-key"
            } else {
                event.authMode = "authorization-bearer"
            }
            event.httpStatus = diagnostics?.httpStatus
            event.wsCloseCode = diagnostics?.closeCode
            event.traceID = diagnostics?.traceID ?? ""
            event.serviceCode = diagnostics?.serviceCode ?? ""
            event.detail = diagnostics?.reason ?? ""
        }
        record(event)
    }
}

struct ErrorLogView: View {
    var store = ErrorLogStore.shared
    @State private var entries: [ErrorLogEntry] = []
    @State private var loaded = false
    @State private var confirming = false
    @State private var count = 0
    @State private var copied: String?

    var body: some View {
        List {
            Section {
                Label(tr("error_log_note"), systemImage: "lock.shield")
                Text(tr("error_log_privacy")).foregroundStyle(.secondary).font(.footnote)
            }
            if !loaded {
                ProgressView(tr("error_log_loading")).frame(maxWidth: .infinity).listRowBackground(Color.clear)
            } else if entries.isEmpty {
                ContentUnavailableView(tr("error_log_empty"), systemImage: "checkmark.circle")
                    .listRowBackground(Color.clear)
            } else {
                Section {
                    TextExportActions(text: ErrorLogEntry.report(entries), name: Self.fileName(),
                                      shareTitle: tr("error_log_share"), saveTitle: tr("error_log_export"),
                                      copyTitle: tr("error_log_copy_all"))
                }
                Section(tr("error_log_count", count)) {
                    ForEach(Array(entries.enumerated()), id: \.offset) { _, entry in
                        entryView(entry)
                            .id(entry.timestamp + entry.category)
                    }
                }
            }
        }
        .navigationTitle(tr("error_log_title"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(tr("error_log_clear"), systemImage: "trash", role: .destructive) { confirming = true }
                    .disabled(count == 0)
            }
        }
        .alert(tr("error_log_clear_title"), isPresented: $confirming) {
            Button(tr("error_log_clear_confirm"), role: .destructive) { store.clear() }
            Button(tr("cancel"), role: .cancel) {}
        } message: {
            Text(tr("error_log_clear_message", count))
        }
        .onAppear {
            store.onChange = reload
            reload()
        }
        .onDisappear { store.onChange = nil }
    }

    private func reload() {
        store.entries { entries = $0; loaded = true }
        store.count { count = $0 }
    }

    private func entryView(_ entry: ErrorLogEntry) -> some View {
        DisclosureGroup {
            Text(verbatim: entry.report)
                .font(.footnote.monospaced())
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Button(tr(copied == entry.report ? "copied" : "error_log_copy_one"), systemImage: "doc.on.doc") {
                UIPasteboard.general.string = entry.report
                copied = entry.report
            }
            .buttonStyle(.borderless)
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                Text(entry.localizedCategory).font(.headline)
                if let date = entry.date {
                    Text(date, format: .dateTime.month().day().hour().minute().second())
                        .foregroundStyle(.secondary).font(.caption.monospacedDigit())
                }
                if let message = entry.userMessage { Text(message).font(.subheadline).lineLimit(3) }
                let details = [entry.service?.protocolID].compactMap { $0 } + entry.chips
                if !details.isEmpty {
                    Text(details.joined(separator: " · ")).font(.caption.monospaced()).foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 3)
        }
    }

    static func fileName(_ date: Date = Date()) -> String {
        let time = SessionExport.stamp(SessionRecord.nowMs(date), "yyyyMMdd-HHmmss", zone: .gmt)
        return "声笺-errors-\(time).txt"
    }
}

private extension ErrorLogEntry {
    var localizedCategory: String {
        switch category {
        case "test_connection": tr("error_log_category_test")
        case "session_error": tr("error_log_category_session_error")
        case "session_interrupted": tr("error_log_category_interrupted")
        case "audio_error": tr("error_log_category_audio")
        default: tr("error_log_category_engine")
        }
    }
}
