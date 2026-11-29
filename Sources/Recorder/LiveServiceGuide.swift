import Foundation

/// Static introduction for each built-in LiveTranslate service: capability tags, a one-line summary,
/// the official guide link and a ready-to-paste "prompt for an AI assistant". Everything here is a
/// fixed template: nothing from the user's saved settings or keys is ever interpolated into the prompt.
/// Text values are localization keys (Simplified Chinese source strings); `docs/PROVIDERS.md` mirrors them.
struct LiveServiceGuide: Equatable {
    var tags: [String]
    var summary: String
    var guideURL: URL
    /// The protocol, default address and model as shipped; technical identifiers, not localized.
    var protocolLine: String
    /// Localization key: the per-service list of fields the user fills in.
    var fields: String

    static let promptTemplate = """
我正在为「声笺」（一款 macOS / Android 实时转写与翻译应用）配置云端实时转译服务「%1$@」，请一步步指导我完成开通和填写。

【协议与默认值】
%2$@
官方文档：%3$@

【声笺里需要填写的项目】
%4$@

【请你完成】
1. 按该服务当前最新的控制台界面，说明开通入口在哪里（如有国内站和国际站之分，请分别说明）。
2. 如何购买或领取免费额度，以及大致的计费方式（请提醒我以官网为准）。
3. 如何创建 API Key 或所需凭证，以及需要开启哪些权限。
4. 上面每一项分别应填写什么、在控制台的哪里找到。
5. 常见报错的排查方法：401/403（密钥或权限）、429（限流或并发上限）、地区受限、服务或资源未开通、模型 ID 不可用。

【注意】
我不会把真实的 API Key 发给你，也请不要向我索要；需要举例时请使用占位符。如果你不确定某个界面是否已经改版，请直接说明，并告诉我官方文档中对应的位置。
"""

    static func forProfile(_ profile: LiveServiceProfile) -> LiveServiceGuide {
        if profile.isSoniox {
            return LiveServiceGuide(
                tags: ["极速 ~0.3s", "海外服务", "仅字幕"],
                summary: "Soniox 实时转写翻译，定稿约 0.3 秒，支持 60+ 语种和句中混说；只返回字幕，不支持云端译音。",
                guideURL: URL(string: "https://docs.soniox.com/translation/stt-translation/rt-translation")!,
                protocolLine: "Soniox Real-time API (\(SonioxProtocol.protocolID) \(SonioxProtocol.version)) · WebSocket \(SonioxProtocol.defaultEndpoint) · model \(SonioxProtocol.defaultModelID) · one-way translation",
                fields: """
· 专用 API Key：在 Soniox 控制台（console.soniox.com）创建的 API Key，需要实时语音转写权限
· 服务地址（高级设置）：一般保持默认
· 模型 ID（高级设置）：实时模型，默认值见上；官方发布新版本后可在此更新
· 播放译音：Soniox 只返回文字字幕，声笺里无法开启云端译音
""")
        }
        if profile.isVolcAst {
            return LiveServiceGuide(
                tags: ["高精度 2~3s", "国内直连", "原声复刻译音"],
                summary: "火山引擎豆包同声传译 2.0，延迟约 2~3 秒，国内直连，可生成复刻说话人音色的译音。",
                guideURL: URL(string: "https://www.volcengine.com/docs/6561/1756902")!,
                protocolLine: "Seed-LiveInterpret 2.0 (\(LiveServiceProfile.volcAstProtocolID) \(LiveServiceProfile.volcAstVersion)) · WebSocket \(LiveServiceProfile.volcAstDefaultEndpoint) · X-Api-Resource-Id \(LiveServiceProfile.volcAstDefaultResourceID)",
                fields: """
· 专用 API Key：在火山引擎豆包语音控制台开通「同声传译 2.0」后创建的 API Key（新版控制台，单个 Key）
· 资源 ID（高级设置）：默认 volc.service_type.10053，需已开通该服务
· App Key（选填，高级设置）：仅旧版控制台的双凭证需要；此时 API Key 一栏填写 Access Key
· 源语言：可选自动、中英双语或指定语言
""")
        }
        if profile.isGeminiLive {
            return LiveServiceGuide(
                tags: ["高精度 2.5~3s", "需访问 Google", "支持译音"],
                summary: "Google Gemini Live 专用同传模型，延迟约 2.5~3 秒，覆盖 70+ 语种连续同传，支持云端译音。",
                guideURL: URL(string: "https://ai.google.dev/gemini-api/docs/live-api/live-translate")!,
                protocolLine: "Gemini Live API (\(GeminiLiveProtocol.protocolID) \(GeminiLiveProtocol.version), BidiGenerateContent) · WebSocket \(GeminiLiveProtocol.defaultEndpoint) · model \(GeminiLiveProtocol.defaultModelID)",
                fields: """
· 专用 API Key：Google AI Studio 创建的 API Key（以 AIza 开头）；使用 Vertex AI 时填写 OAuth 访问令牌
· 服务地址（高级设置）：AI Studio 保持默认；Vertex AI 需改为对应区域的 aiplatform.googleapis.com 地址
· 模型 ID（高级设置）：默认为 Live Translate 专用同传模型；Vertex AI 填写 projects/…/models/… 完整路径
""")
        }
        return LiveServiceGuide(
            tags: ["高精度 ~2.3s", "国内/海外多区", "支持译音"],
            summary: "千问实时音视频翻译（阿里云百炼），延迟约 2.3 秒，国内与海外多地域可用，支持云端译音。",
            guideURL: URL(string: "https://platform.qianwenai.com/docs/developer-guides/speech/realtime-translation")!,
            protocolLine: "Qwen LiveTranslate (\(LiveServiceProfile.qwenProtocolID) \(LiveServiceProfile.qwenVersion), Realtime session.update) · WebSocket \(LiveServiceProfile.qwenDefaultEndpoint) · model \(LiveServiceProfile.qwenDefaultModelID)",
            fields: """
· 专用 API Key：千问AI平台（qianwenai.com）的 API Key；若改用阿里云百炼工作空间地址，则填写该工作空间所在地域的 API Key
· 服务地址（高级设置）：默认值见上；也可换成 wss://{WorkspaceId}.cn-beijing.maas.aliyuncs.com/api-ws/v1/realtime 这类地域专属地址
· 模型 ID（高级设置）：默认值见上
· 断句方式、阈值、静音时长（高级设置）：一般保持默认
""")
    }

    /// Builds the prompt in the current interface language. `localize` maps a source key to its translation.
    func prompt(serviceName: String, localize: (String) -> String) -> String {
        String(format: localize(Self.promptTemplate), serviceName, protocolLine, guideURL.absoluteString, localize(fields))
    }
}
