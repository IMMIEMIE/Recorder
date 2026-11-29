import AppKit
import SwiftUI

/// Settings → 错误日志: the redacted local error log, newest first (docs/ERROR-LOG.md).
final class ErrorLogViewModel: ObservableObject {
    @Published private(set) var entries: [ErrorLogEntry] = []
    @Published private(set) var count = 0
    @Published private(set) var loaded = false
    let store: ErrorLogStore?

    init(store: ErrorLogStore?) {
        self.store = store
        store?.onChange = { [weak self] in self?.refreshCount() }
        refreshCount()
    }

    func refreshCount() { store?.count { [weak self] in self?.count = $0 } }

    /// Opening the viewer prunes expired days before reading.
    func reload() {
        guard let store else { loaded = true; return }
        store.entries { [weak self] entries in
            self?.entries = entries; self?.loaded = true
            self?.refreshCount()
        }
    }

    func clear() {
        store?.clear { [weak self] in self?.entries = []; self?.count = 0 }
    }

    func copy(_ entries: [ErrorLogEntry]) {
        guard !entries.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(ErrorLogEntry.report(entries), forType: .string)
    }

    func export(onError: @escaping (String) -> Void) {
        guard !entries.isEmpty else { return }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        TextExport.save(ErrorLogEntry.report(entries) + "\n", fileName: "声笺-errors-\(formatter.string(from: Date())).txt",
                        fileExtension: "txt", title: "导出错误日志", onError: onError)
    }
}

struct ErrorLogSettingsView: View {
    @ObservedObject var log: ErrorLogViewModel
    @ObservedObject private var interface = InterfaceLanguageSettings.shared
    @State private var expanded: Set<String> = []
    @State private var confirmClear = false
    @State private var message = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("错误日志").font(.title2.bold())
                Spacer()
                Text("共 \(log.count) 条").font(.caption).foregroundStyle(.secondary)
            }
            Text("仅存本机，保留 30 天").font(.callout)
            Text("记录测试连接失败、会话中断和音频采集等错误，便于排查或反馈问题。API Key、鉴权信息、地址参数、音频、转写原文和译文都不会写入。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("复制全部") { log.copy(log.entries); message = "已复制" }.disabled(log.entries.isEmpty)
                Button("导出…") { log.export { message = $0 } }.disabled(log.entries.isEmpty)
                Button("刷新") { log.reload() }
                Spacer()
                Button("清空…", role: .destructive) { confirmClear = true }.disabled(log.count == 0 && log.entries.isEmpty)
            }
            if !message.isEmpty {
                Text(verbatim: interface.localizeMessage(message)).font(.caption).foregroundStyle(.secondary)
            }
            Divider()
            if log.entries.isEmpty {
                Text(log.loaded ? "暂无错误记录" : "正在读取…").font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center).padding(.vertical, 24)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(Array(log.entries.enumerated()), id: \.offset) { index, entry in
                            row(entry, id: "\(index):\(entry.timestamp)")
                        }
                    }
                }
            }
        }
        .padding(24)
        .onAppear { log.reload() }
        .confirmationDialog("清空错误日志？", isPresented: $confirmClear) {
            Button("清空错误日志", role: .destructive) { log.clear(); message = "" }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将从本机删除全部 \(log.count) 条错误记录，无法撤销。")
        }
    }

    @ViewBuilder private func row(_ entry: ErrorLogEntry, id: String) -> some View {
        let open = expanded.contains(id)
        VStack(alignment: .leading, spacing: 6) {
            Button {
                if open { expanded.remove(id) } else { expanded.insert(id) }
            } label: {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: open ? "chevron.down" : "chevron.right").font(.caption).frame(width: 12)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(verbatim: Self.localTime(entry)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            Text(Self.categoryTitle(entry.category)).font(.caption.bold())
                            Text(verbatim: Self.serviceName(entry)).font(.caption).foregroundStyle(.secondary)
                        }
                        if let summary = entry.userMessage ?? entry.detail {
                            Text(verbatim: summary).font(.callout).lineLimit(open ? nil : 2).multilineTextAlignment(.leading)
                        }
                        if !entry.chips.isEmpty {
                            HStack(spacing: 4) {
                                ForEach(entry.chips, id: \.self) { chip in
                                    Text(verbatim: chip).font(.caption2.monospaced())
                                        .padding(.horizontal, 6).padding(.vertical, 2)
                                        .background(DesignTokens.errorContainer, in: Capsule())
                                        .foregroundStyle(DesignTokens.onErrorContainer)
                                }
                            }
                        }
                    }
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
            if open {
                Text(verbatim: entry.report).font(.caption.monospaced()).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(8)
                    .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                Button("复制此条") { log.copy([entry]); message = "已复制" }.buttonStyle(.link).font(.caption)
            }
        }
        .padding(10)
        .background(Color.secondary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
    }

    static func categoryTitle(_ category: String) -> LocalizedStringKey {
        switch category {
        case "test_connection": return "测试连接"
        case "session_error": return "会话错误"
        case "session_interrupted": return "会话中断"
        case "audio_error": return "音频采集"
        case "engine_error": return "本地引擎"
        default: return LocalizedStringKey(category)
        }
    }

    static func serviceName(_ entry: ErrorLogEntry) -> String {
        switch entry.service?.protocolID {
        case LiveServiceProfile.qwenProtocolID: return LiveServiceProfile.qwenDisplayName
        case LiveServiceProfile.geminiProtocolID: return LiveServiceProfile.geminiDisplayName
        case LiveServiceProfile.volcAstProtocolID: return LiveServiceProfile.volcAstDisplayName
        case LiveServiceProfile.sonioxProtocolID: return LiveServiceProfile.sonioxDisplayName
        case "hy-simulmt": return "Hy-SimulMT"
        case "local-backend": return entry.modelID ?? "Local"
        case "audio-input": return entry.sessionParams?["audioSource"] ?? ""
        default: return entry.service?.protocolID ?? ""
        }
    }

    static func localTime(_ entry: ErrorLogEntry) -> String {
        guard let date = entry.date else { return entry.timestamp }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.string(from: date)
    }
}
