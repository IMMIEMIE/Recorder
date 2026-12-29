import AppKit
import SwiftUI

/// Session list: "新建会话" on top, groups by last update, newest first.
struct SessionSidebar: View {
    @ObservedObject var model: AppModel
    @Environment(\.locale) private var locale
    @State private var renaming: SessionSummary?
    @State private var renameText = ""
    @State private var deleting: SessionSummary?

    private var groups: [(SessionGroup, [SessionSummary])] {
        let now = Date()
        let grouped = Dictionary(grouping: model.sessionSummaries) { SessionGroup.of(updatedAtMs: $0.updatedAtMs, now: now) }
        return SessionGroup.allCases.compactMap { group in grouped[group].map { (group, $0) } }
    }

    var body: some View {
        List(selection: Binding(get: { model.selectedSessionID }, set: { model.selectSession($0) })) {
            ForEach(groups, id: \.0) { group, items in
                Section(LocalizedStringKey(group.title)) {
                    ForEach(items) { item in
                        row(item).tag(item.id).contextMenu { menu(item) }
                    }
                }
            }
        }
        .disabled(model.recoveringAudio)
        .overlay {
            if model.recoveringAudio {
                ProgressView().controlSize(.small)
            } else if model.sessionSummaries.isEmpty {
                Text(model.persistSessions ? "还没有会话记录" : "会话记录已关闭\n本次运行的会话不会保存")
                    .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center).padding()
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            Button { model.newSession() } label: {
                Label("新建会话", systemImage: "square.and.pencil").frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.borderless).controlSize(.large)
            .disabled(model.sessionLocked)
            .help(model.sessionLocked ? "录制结束后才能新建会话" : "开始一个空白会话；当前会话保留在列表中")
            .padding(.horizontal, 14).padding(.vertical, 10)
        }
        .alert("重命名会话", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("标题", text: $renameText)
            Button("取消", role: .cancel) { renaming = nil }
            Button("确定") { if let item = renaming { model.renameSession(item.id, to: renameText) }; renaming = nil }
        }
        .confirmationDialog("删除此会话？", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            presenting: deleting) { item in
            Button("删除", role: .destructive) { model.deleteSession(item.id); deleting = nil }
            Button("取消", role: .cancel) { deleting = nil }
        } message: { item in
            Text("「\(item.title)」的文字记录和本地录音将从本机删除，无法撤销。")
        }
    }

    private func row(_ item: SessionSummary) -> some View {
        HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title).lineLimit(1).truncationMode(.tail)
                Text(Self.time(item.updatedAtMs, locale: locale)).font(.caption2).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if item.id == model.recordingSessionID {
                Image(systemName: "record.circle").foregroundStyle(DesignTokens.recording).help("录制中").accessibilityLabel("录制中")
            } else if item.hasAudio {
                Image(systemName: "waveform").font(.caption2).foregroundStyle(.secondary).help("包含本地录音").accessibilityLabel("包含本地录音")
            }
        }.padding(.vertical, 2)
    }

    @ViewBuilder private func menu(_ item: SessionSummary) -> some View {
        Button("重命名…") { renameText = item.title; renaming = item }
        Button("导出会话…") { model.exportRequest = SessionExportRequest(sessionID: item.id) }
        Button("导出音频…") { model.exportSessionAudio(item.id) }
            .disabled(!item.hasAudio || item.id == model.recordingSessionID || model.audioStorageBusy)
        Divider()
        Button("删除…", role: .destructive) { deleting = item }
            .disabled(!model.canDeleteSession(item.id))
    }

    static func time(_ ms: Int64, locale: Locale) -> String {
        let date = Date(timeIntervalSince1970: Double(ms) / 1000)
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.setLocalizedDateFormatFromTemplate(Calendar.current.isDateInToday(date) ? "jm"
            : Calendar.current.isDate(date, equalTo: Date(), toGranularity: .year) ? "MMMdjm" : "yMMMd")
        return formatter.string(from: date)
    }
}

/// Anchors `NSSharingServicePicker` cleanly to a SwiftUI button.
private struct ShareAnchorView: NSViewRepresentable {
    @Binding var view: NSView?
    func makeNSView(context: Context) -> NSView {
        let anchor = NSView(frame: .zero)
        DispatchQueue.main.async { self.view = anchor }
        return anchor
    }
    func updateNSView(_ nsView: NSView, context: Context) {
        if view !== nsView {
            DispatchQueue.main.async { self.view = nsView }
        }
    }
}

/// Compact native macOS mini-player shown on finished sessions containing recorded local audio.
struct SessionAudioPlayerBar: View {
    @ObservedObject var model: AppModel
    @ObservedObject var player: SessionAudioPlayer
    @ObservedObject private var interface = InterfaceLanguageSettings.shared
    @State private var scrubbing = false
    @State private var scrubValue: Double = 0
    @State private var shareAnchor: NSView?

    var body: some View {
        if player.timeline != nil && !model.sessionLocked {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                    Button { model.stopReplay(); player.togglePlayPause() } label: {
                        Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .frame(width: 24, height: 24)
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.circle)
                    .tint(DesignTokens.primary)
                    .help(player.isPlaying ? "暂停播放" : "播放录音")
                    .accessibilityLabel(player.isPlaying ? "暂停播放" : "播放录音")

                    Text(SessionAudioPlayer.formatTime(scrubbing ? Int64(scrubValue.rounded()) : player.currentTimeMs))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 40, alignment: .trailing)

                    Slider(
                        value: Binding(
                            get: { scrubbing ? scrubValue : Double(player.currentTimeMs) },
                            set: { scrubValue = $0 }
                        ),
                        in: 0...max(1, Double(player.durationMs)),
                        onEditingChanged: { editing in
                            if editing {
                                scrubbing = true
                                scrubValue = Double(player.currentTimeMs)
                            } else {
                                scrubbing = false
                                player.seek(toTimelineMs: Int64(scrubValue.rounded()))
                            }
                        }
                    )
                    .controlSize(.small)
                    .tint(DesignTokens.primary)

                    Text(SessionAudioPlayer.formatTime(player.durationMs))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 40, alignment: .leading)

                    Menu {
                        ForEach(SessionAudioPlayer.supportedRates, id: \.self) { rate in
                            Button {
                                player.setRate(rate)
                            } label: {
                                if abs(player.playbackRate - rate) < 0.001 {
                                    Label(SessionAudioPlayer.formatRate(rate), systemImage: "checkmark")
                                } else {
                                    Text(SessionAudioPlayer.formatRate(rate))
                                }
                            }
                        }
                    } label: {
                        Text(SessionAudioPlayer.formatRate(player.playbackRate))
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(DesignTokens.surfaceContainerHigh, in: Capsule())
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help("播放倍速")

                    if model.exportingAudio {
                        ProgressView().controlSize(.small)
                    }

                    Button { model.exportSessionAudio(nil) } label: {
                        Image(systemName: "arrow.down.circle")
                    }
                    .buttonStyle(.borderless)
                    .disabled(model.audioStorageBusy)
                    .help("导出音频（.m4a）…")
                    .accessibilityLabel("导出音频")

                    Button {
                        model.prepareAudioForSharing(nil) { url in
                            guard let url, let anchor = shareAnchor else { return }
                            let picker = NSSharingServicePicker(items: [url])
                            picker.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
                        }
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .buttonStyle(.borderless)
                    .disabled(model.audioStorageBusy)
                    .background(ShareAnchorView(view: $shareAnchor))
                    .help("分享音频…")
                    .accessibilityLabel("分享音频")

                    Button { model.revealSessionAudioInFinder(nil) } label: {
                        Image(systemName: "folder")
                    }
                    .buttonStyle(.borderless)
                    .help("在 Finder 中显示")
                    .accessibilityLabel("在 Finder 中显示")
                }

                if !player.errorMessage.isEmpty {
                    Text(verbatim: interface.localizeMessage(player.errorMessage))
                        .font(.caption2)
                        .foregroundStyle(DesignTokens.error)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(DesignTokens.surfaceContainerLow, in: RoundedRectangle(cornerRadius: 10))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(DesignTokens.outlineVariant.opacity(0.45), lineWidth: 1)
            )
            .padding(.horizontal, 24)
            .padding(.vertical, 10)
            .onDisappear { player.stop() }
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)) { _ in
                player.pause()
            }
        }
    }
}

/// "继续录制 …" and reconnect markers inside a transcript.
struct SessionMarker: View {
    let text: String
    var body: some View {
        HStack(spacing: 10) {
            VStack { Divider() }
            Text(text).font(.caption).foregroundStyle(.secondary).lineLimit(2).multilineTextAlignment(.center)
            VStack { Divider() }
        }.padding(.vertical, 2)
    }
}

struct SessionExportSheet: View {
    @ObservedObject var model: AppModel
    let request: SessionExportRequest
    @AppStorage("sessions.export.format") private var format = SessionExportFormat.txt.rawValue
    @AppStorage("sessions.export.content") private var content = SessionExportContent.bilingual.rawValue
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("导出会话").font(.title3.bold())
            Text(title).foregroundStyle(.secondary).lineLimit(2)
            Picker("格式", selection: $format) {
                ForEach(SessionExportFormat.allCases) { Text(LocalizedStringKey($0.title)).tag($0.rawValue) }
            }.pickerStyle(.radioGroup)
            Picker("内容", selection: $content) {
                ForEach(SessionExportContent.allCases) { Text(LocalizedStringKey($0.title)).tag($0.rawValue) }
            }.pickerStyle(.radioGroup)
            Text("只导出已定稿的文字，不含识别中的文字、录音以及服务地址、API Key 等配置。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("取消", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("导出…") {
                    let id = request.sessionID
                    let format = SessionExportFormat(rawValue: format) ?? .txt
                    let content = SessionExportContent(rawValue: content) ?? .bilingual
                    dismiss()
                    // The save panel attaches to the main window once this sheet has closed.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { model.exportSession(id, format: format, content: content) }
                }.keyboardShortcut(.defaultAction)
            }
        }.padding(24).frame(minWidth: 380, idealWidth: 420)
        .onAppear { title = model.sessionForExport(request.sessionID)?.title ?? "" }
    }
}

struct SessionSettingsView: View {
    @ObservedObject var model: AppModel
    @State private var confirmClear = false
    @State private var confirmClearAudio = false

    private var formattedAudioSize: String {
        ByteCountFormatter.string(fromByteCount: model.audioStorageBytes, countStyle: .file)
    }

    private var hasAnyAudio: Bool {
        model.audioStorageBytes > 0 || model.sessionSummaries.contains(where: \.hasAudio)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("会话记录").font(.title2.bold())
            Toggle("保存会话记录", isOn: $model.persistSessions)
                .disabled(model.sessionLocked || model.audioStorageBusy)
            Text("开启时，每个会话定稿的原文和译文保存在本机（~/Library/Application Support/LocalRecorder/sessions），不会上传。译音和识别中的文字从不保存。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text("关闭后不再写入磁盘：已有会话仍可查看、导出和删除，新的会话只在本次运行期间保留。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Divider()
            Toggle("录制原始音频", isOn: $model.saveAudio)
                .disabled(!model.persistSessions || model.sessionLocked)
            Text("开启时，录制同步将原始音频保存为本机 .m4a 文件（16 kHz 单声道 AAC，约 21 MB/小时），仅存于本机应用私有目录，绝不上传、不进入错误日志。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if !model.persistSessions {
                Text("关闭「保存会话记录」时，原始音频同步不写盘；已有历史录音仍可回放、导出和删除。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else if model.sessionLocked {
                Text("录制中不可修改原始音频录制开关，结束后可更改。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button("仅清理全部录音（保留文字记录）…", role: .destructive) { confirmClearAudio = true }
                    .disabled(model.sessionLocked || model.audioStorageBusy || !hasAnyAudio)
                Spacer()
                Text("本地录音已占用空间：\(formattedAudioSize)").font(.caption).foregroundStyle(.secondary)
            }
            Divider()
            HStack {
                Button("清空全部会话…", role: .destructive) { confirmClear = true }
                    .disabled(model.sessionLocked || model.audioStorageBusy || (model.sessionSummaries.isEmpty && !hasAnyAudio))
                Spacer()
                Text("共 \(model.sessionSummaries.count) 个会话").font(.caption).foregroundStyle(.secondary)
            }
            if model.sessionLocked { Text("录制结束后才能清空。").font(.caption).foregroundStyle(.secondary) }
        }
        .onAppear { model.refreshAudioStorageBytes() }
        .confirmationDialog("清理全部本地录音？", isPresented: $confirmClearAudio) {
            Button("仅清理全部录音", role: .destructive) { model.clearAllSessionAudio() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将删除本机全部原始录音文件并保留文字记录；仅含录音、没有文字的会话也会一并移除，无法撤销。")
        }
        .confirmationDialog("清空全部会话？", isPresented: $confirmClear) {
            Button("清空全部会话", role: .destructive) { model.deleteAllSessions() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将从本机删除全部 \(model.sessionSummaries.count) 个会话的文字记录和本地录音，无法撤销。")
        }
    }
}
