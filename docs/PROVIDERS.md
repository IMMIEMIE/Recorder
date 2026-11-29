# 云端实时转译服务对接指南

声笺的云端 LiveTranslate 内置四个服务（macOS 与 Android 相同）。每张服务卡片上显示档位、延迟、适用网络和译音能力，提供「查看对接指南」（跳转到下表的官方文档）和「复制给 AI 的提示词」两个入口。

本文档与应用内的卡片文字、提示词同步维护：修改任何一项时，同时修改 `Sources/Recorder/LiveServiceGuide.swift`、`android/core/src/main/kotlin/com/localrecorder/live/LiveServiceGuide.kt`，以及 macOS / Android 的 9 套本地化资源（`python3 scripts/check_localization.py` 校验）。

## 选型一览

| 服务 | 档位与延迟 | 适用网络 | 云端译音 | 对接指南 |
| --- | --- | --- | --- | --- |
| Qwen LiveTranslate（`qwen-livetranslate` 3.8） | 高精度，约 2.3 秒 | 国内/海外多地域 | 支持 | [千问AI平台：实时音视频翻译](https://platform.qianwenai.com/docs/developer-guides/speech/realtime-translation) |
| Gemini Live（`gemini-live` 1.0） | 高精度，约 2.5~3 秒，70+ 语种 | 需能访问 Google | 支持 | [Gemini API：Live Translate](https://ai.google.dev/gemini-api/docs/live-api/live-translate) |
| Seed-LiveInterpret 2.0（`volc-ast` 2.0） | 高精度，约 2~3 秒 | 国内直连 | 支持，可复刻说话人音色 | [火山引擎：同声传译 2.0](https://www.volcengine.com/docs/6561/1756902) |
| Soniox（`soniox-rt` 1.0） | 极速，定稿约 0.3 秒，60+ 语种、句中混说 | 海外服务 | 不支持（仅字幕） | [Soniox：实时翻译](https://docs.soniox.com/translation/stt-translation/rt-translation) |

延迟为各服务公开的典型值，实际取决于网络、语速和断句。应用内不显示价格：各家计费方式不同且常有调整，请以官网为准。

## 各服务需要填写的项目

所有服务的 API Key 都只保存在本机（macOS `<root>/APIKeys/keys.json`，Android Keystore），按服务地址隔离，只发送给对应服务，不会写入配置文件或提示词。

### Qwen LiveTranslate

- 专用 API Key：千问AI平台（qianwenai.com）的 API Key。若改用阿里云百炼工作空间地址，填写该工作空间所在地域的 API Key。
- 服务地址（高级设置）：默认 `wss://maas.qianwenaiapi.com/api-ws/v1/realtime`，也可换成 `wss://{WorkspaceId}.cn-beijing.maas.aliyuncs.com/api-ws/v1/realtime` 等地域专属地址。
- 模型 ID（高级设置）：默认 `qwen3.8-livetranslate-flash-realtime`。
- 断句方式、阈值、静音时长（高级设置）：一般保持默认。

### Gemini Live

- 专用 API Key：Google AI Studio 创建的 API Key（`AIza…`），通过 `x-goog-api-key` 请求头发送；使用 Vertex AI 时填写 OAuth 访问令牌（`Authorization: Bearer`）。
- 服务地址（高级设置）：AI Studio 保持默认；Vertex AI 改为对应区域的 `aiplatform.googleapis.com` 地址。
- 模型 ID（高级设置）：默认 `models/gemini-3.5-live-translate-preview`；Vertex AI 填写 `projects/…/models/…` 完整路径。

### Seed-LiveInterpret 2.0

- 专用 API Key：火山引擎豆包语音控制台开通「同声传译 2.0」后创建的 API Key（新版控制台单 Key，`X-Api-Key`）。
- 资源 ID（高级设置）：默认 `volc.service_type.10053`，需已开通该服务。
- 只需这一个 API Key：声笺只发送 `X-Api-Key`，不再支持旧版控制台的 App Key + Access Key 双凭证（`X-Api-App-Key` + `X-Api-Access-Key`）。旧配置里保存的 App Key 会在升级后自动丢弃。
- 源语言：自动、中英双语或指定语言。

### Soniox（极速档）

- 专用 API Key：在 [Soniox 控制台](https://console.soniox.com) 创建的 API Key，需要实时语音转写权限。
- 服务地址（高级设置）：默认 `wss://stt-rt.soniox.com/transcribe-websocket`。
- 模型 ID（高级设置）：默认 `stt-rt-v6`。Soniox 发布新的实时模型后，可在此更新（旧模型下线后官方会自动路由到新版本）。
- 播放译音：Soniox 是语音到文字的翻译，只返回字幕。选中 Soniox 时「播放译音」开关不可用；保存的译音偏好对其他服务保持不变。
- 计费：2026-11-29 查阅 [Soniox 定价页](https://soniox.com/pricing)，实时转写约 $0.12/小时，翻译等高级用法按 token 计费，以官网为准。

## Soniox 协议要点

- 鉴权：`Authorization: Bearer <API Key>` 请求头。首条消息里的 `api_key` 字段已被 Soniox 弃用（2027-01-15 起拒绝只在该字段携带密钥的连接），声笺从不发送它，也不把密钥放进 URL。
- 首条文本消息：`model`、`audio_format: "pcm_s16le"`、`sample_rate: 16000`、`num_channels: 1`、`enable_endpoint_detection: true`、`enable_language_identification: true`、`translation: {"type": "one_way", "target_language": <目标语言>}`。
- 就绪确认：随后发送 `{"type": "ping", "id": 1}`。服务在流真正开始后才回 `pong`，所以收到 `pong` 即表示密钥、模型和目标语言都被接受；「测试连接」以此为准，不采集也不发送音频。
- 音频：二进制帧，16 kHz 单声道 PCM16。结束时发送空文本帧，服务处理完尾音后返回 `finished: true` 并关闭连接。
- 结果：每条响应的 `tokens` 同时包含原文（`translation_status: "original"` 或 `"none"`）和译文（`"translation"`）。`is_final: true` 的 token 只发送一次，累加保存；非定稿 token 每次响应整体重写。`<end>`（语义断句）结束一行；`<end>` 之后、新语音之前到达的定稿译文仍归属刚结束的那一行。
- 错误：按 `error_type` 分类——`unauthenticated`/`permission_denied` 为密钥或权限错误，`organization_balance_exhausted` 等为额度不足，`limit_exceeded`/`max_concurrent_*` 为限流（Android 按限流退避重连），`invalid_request`/`model_not_available` 为配置错误，`request_timeout`、`max_duration_reached` 和 5xx 可重连。服务端返回的原始错误文字不会显示或记录。
- 测试：`tests/mock_soniox_server.py`（`scripts/test_livetranslate.sh`、Android `:core:test` 的 `SonioxLiveTests`）。

## 「复制给 AI 的提示词」

每个服务的提示词由固定模板生成，包含：声笺的使用场景、协议与默认值、官方文档链接、该服务在声笺里需要填写的项目，以及请 AI 按最新控制台给出「开通入口 → 购买或领取免费额度 → 创建 Key → 填入声笺字段 → 常见报错（401/403、429、地区受限、资源未开通、模型不可用）排查」的分步指导。提示词跟随当前界面语言（9 种），只使用静态文本和内置默认值，不包含已保存的密钥、自定义地址或会话内容。
