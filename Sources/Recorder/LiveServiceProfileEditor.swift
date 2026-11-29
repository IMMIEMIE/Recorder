import AppKit
import SwiftUI

struct LiveServiceProfileEditor: View {
    @ObservedObject var model: AppModel

    var body: some View {
        let _ = model.liveKeyRevision
        let profiles = model.liveConfiguration.catalog.profiles
        let isVolcAst = model.liveProfile.isVolcAst
        let currentHasKey = model.hasLiveKey(for: model.liveProfile)

        VStack(alignment: .leading, spacing: 14) {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                ForEach(profiles) { item in
                    let selected = item.id == model.liveProfile.id
                    let configured = selected ? currentHasKey : model.hasLiveKey(for: item)
                    Button {
                        guard !selected else { return }
                        withAnimation(.easeInOut(duration: 0.18)) {
                            model.selectLiveProfile(item.id)
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 6) {
                                Text(verbatim: item.name)
                                    .font(.subheadline.weight(selected ? .semibold : .medium))
                                    .foregroundStyle(selected ? DesignTokens.onPrimaryContainer : DesignTokens.onSurface)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.82)
                                Spacer(minLength: 4)
                                Circle()
                                    .fill(configured ? DesignTokens.complete : DesignTokens.outlineVariant.opacity(0.65))
                                    .frame(width: 7, height: 7)
                                    .help(LocalizedStringKey(configured ? "已配置密钥" : "未配置密钥"))
                            }
                            Text(LocalizedStringKey(item.serviceSubtitleKey))
                                .font(.caption)
                                .foregroundStyle(selected ? DesignTokens.onPrimaryContainer.opacity(0.85) : DesignTokens.onSurfaceVariant)
                                .lineLimit(1)
                            HStack(spacing: 4) {
                                Image(systemName: configured ? "checkmark.circle.fill" : "circle")
                                    .font(.system(size: 10))
                                    .foregroundStyle(configured ? DesignTokens.complete : DesignTokens.outline)
                                Text(LocalizedStringKey(configured ? "已配置密钥" : "未配置密钥"))
                                    .font(.caption2)
                                    .foregroundStyle(configured ? DesignTokens.complete : DesignTokens.onSurfaceVariant)
                                    .lineLimit(1)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .background(
                            RoundedRectangle(cornerRadius: DesignTokens.radiusButton, style: .continuous)
                                .fill(selected ? DesignTokens.primaryContainer.opacity(0.65) : DesignTokens.surfaceContainerLow)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: DesignTokens.radiusButton, style: .continuous)
                                .strokeBorder(selected ? DesignTokens.primary : DesignTokens.outlineVariant, lineWidth: selected ? 1.5 : 1)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: DesignTokens.radiusButton, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }

            LiveServiceGuideView(profile: model.liveProfile)
                .id("guide-" + model.liveProfile.id)
                .transition(.opacity)

            VStack(alignment: .leading, spacing: 12) {
                LabeledContent("专用 API Key") {
                    SecureField(
                        LocalizedStringKey(currentHasKey ? "已保存，留空保留当前密钥" : "填写此服务的专用 API Key"),
                        text: $model.liveKeyInput
                    )
                }
                if isVolcAst {
                    Picker("源语言", selection: $model.liveProfile.sourceLanguage) {
                        ForEach(LiveServiceProfile.supportedSourceLanguages, id: \.0) { code, label in
                            Text(LocalizedStringKey(label)).tag(code)
                        }
                    }
                }
            }
            .id(model.liveProfile.id)
            .transition(.opacity)
        }
    }
}

/// Capability tags, a one-line summary, the official guide link and the "copy prompt for AI" button
/// of the selected built-in service. The prompt is a static template; no saved key is ever included.
struct LiveServiceGuideView: View {
    let profile: LiveServiceProfile
    @ObservedObject private var interface = InterfaceLanguageSettings.shared
    @State private var copied = false

    var body: some View {
        let guide = LiveServiceGuide.forProfile(profile)
        VStack(alignment: .leading, spacing: 8) {
            // Long locales (German, Tamil) stack the tags rather than clip them.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) { tags(guide) }
                VStack(alignment: .leading, spacing: 4) { tags(guide) }
            }
            Text(LocalizedStringKey(guide.summary))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 14) {
                Link(destination: guide.guideURL) {
                    Label("查看对接指南", systemImage: "arrow.up.right.square")
                }
                .font(.caption)
                .help(guide.guideURL.absoluteString)
                Button {
                    let text = guide.prompt(serviceName: profile.name) { interface.string($0) }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                    copied = true
                } label: {
                    Label(copied ? "已复制" : "复制给 AI 的提示词", systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(.link)
                .font(.caption)
                .help("复制一段配置提示词，粘贴给任意 AI 助手获取分步开通与填写指导；不含你的密钥。")
            }
        }
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            copied = false
        }
    }

    @ViewBuilder private func tags(_ guide: LiveServiceGuide) -> some View {
        ForEach(guide.tags, id: \.self) { tag in
            Text(LocalizedStringKey(tag))
                .font(.caption2.weight(.medium))
                .foregroundStyle(DesignTokens.onSurfaceVariant)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill(DesignTokens.surfaceContainerLow))
                .overlay(Capsule().strokeBorder(DesignTokens.outlineVariant, lineWidth: 1))
                .lineLimit(1)
                .fixedSize()
        }
    }
}

struct LiveServiceAdvancedSettings: View {
    @ObservedObject var model: AppModel
    @State private var expanded = false

    var body: some View {
        let isVolcAst = model.liveProfile.isVolcAst
        let isGeminiLive = model.liveProfile.isGeminiLive
        let endpointPlaceholder = isVolcAst
            ? LiveServiceProfile.volcAstDefaultEndpoint
            : model.liveProfile.isSoniox ? LiveServiceProfile.sonioxDefaultEndpoint
            : (isGeminiLive ? "wss://generativelanguage.googleapis.com/ws/…" : "wss://…/api-ws/v1/realtime")

        DisclosureGroup("高级设置", isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 10) {
                LabeledContent("服务地址") {
                    TextField(endpointPlaceholder, text: $model.liveProfile.endpoint)
                }
                Text("可自定义地域专属端点（如阿里云 WorkspaceId、Vertex AI 或 BytePlus 地址）。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                LabeledContent(LocalizedStringKey(isVolcAst ? "资源 ID" : "模型 ID")) {
                    if isVolcAst {
                        TextField(LiveServiceProfile.volcAstDefaultResourceID, text: $model.liveProfile.modelID)
                    } else {
                        TextField("模型 ID", text: $model.liveProfile.modelID)
                    }
                }
                if isVolcAst {
                    LabeledContent("App Key（选填）") {
                        TextField("留空使用新版单 API Key；旧版双凭证填 App Key", text: $model.liveProfile.appKey)
                    }
                    Text("默认仅填写专用 API Key（X-Api-Key）。如使用旧版火山语音双凭证，请在此填写 App Key 并在 API Key 栏填写 Access Key。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if !isGeminiLive && !model.liveProfile.isSoniox {
                    Picker("断句方式", selection: $model.liveProfile.turnDetection) {
                        Text("静音检测").tag("server_vad")
                        Text("说话人检测").tag("speaker_detection")
                    }
                    if model.liveProfile.turnDetection == "server_vad" {
                        LabeledContent("阈值") { TextField("0.5", value: $model.liveProfile.threshold, format: .number) }
                        LabeledContent("静音时长（毫秒）") { TextField("1000", value: $model.liveProfile.silenceMS, format: .number) }
                    }
                }
                LabeledContent("上行音频") { Text("PCM16 · 16 kHz · 单声道") }
                HStack(spacing: 12) {
                    Button("恢复默认") {
                        withAnimation(.easeInOut(duration: 0.15)) {
                            model.resetLiveProfileToDefault()
                        }
                    }
                    Button("复制已保存的探针配置") {
                        guard let data = try? JSONEncoder().encode(model.liveConfiguration),
                              let text = String(data: data, encoding: .utf8) else { return }
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(text, forType: .string)
                    }
                }
                .padding(.top, 2)
            }
            .padding(.top, 8)
        }
    }
}

struct SlowLiveServiceView: View {
    @ObservedObject var model: AppModel
    var body: some View {
        let _ = model.liveKeyRevision
        let alternatives = model.configuredAlternativeLiveProfiles
        VStack(alignment: .leading, spacing: 6) {
            Text("「\(model.liveConfiguration.profile.name)」服务处理较慢，字幕可能延迟。")
            if !alternatives.isEmpty {
                HStack(spacing: 8) {
                    ForEach(alternatives) { profile in
                        Button("切换到「\(profile.name)」") { model.switchRecordingProfile(profile) }
                    }
                }
            }
        }
    }
}
