# 声笺 0.9.0

本版为 macOS 与 Android 双端的云端 LiveTranslate 实时转译新增两套协议适配器：**Gemini Live API** 与 **Seed-LiveInterpret 2.0（豆包同声传译 2.0）**。用户现在可以在「Qwen LiveTranslate 3.8 / Gemini Live 1.0 / Seed-LiveInterpret 2.0」三套协议之间自由创建配置并切换使用。

## macOS 与 Android 双端

- **新增 Gemini Live API 协议适配器（`gemini-live` · `1.0`）**：支持 Google AI Studio（`x-goog-api-key` 请求头鉴权）与 Vertex AI 多地域端点（`Authorization: Bearer` 鉴权），原生对接 `BidiGenerateContent` WebSocket 双向流，支持纯字幕及 24 kHz PCM 实时译音播报、原文与译文配对、打断保留、尾句排空与错误/限流分类。[Gemini Live 适配改动](https://github.com/IMMIEMIE/Recorder/pull/58)（关闭 [#56](https://github.com/IMMIEMIE/Recorder/issues/56)）
- **新增 Seed-LiveInterpret 2.0 协议适配器（`volc-ast` · `2.0`）**：支持火山引擎（国内直连）与 BytePlus（海外）同声传译 2.0 二进制 WebSocket + 零依赖轻量 Protobuf 线缆编解码，兼容新版单 API Key（`X-Api-Key`）与旧版双凭证（`X-Api-App-Key` + `X-Api-Access-Key`），支持源语言选择（含自动与中英双语 `zhen`）、纯字幕（S2T）及 24 kHz PCM 同传译音（S2S）模式。[Seed-LiveInterpret 2.0 适配改动](https://github.com/IMMIEMIE/Recorder/pull/59)（关闭 [#57](https://github.com/IMMIEMIE/Recorder/issues/57)）
- **三协议配置统一管理与多语言补齐**：双端设置页新增协议选择与默认值自动填充，保留既有 Qwen 3.8 配置与密钥完全向后兼容，录制中锁定协议修改并在切换协议时清空草稿密钥；补齐 macOS 与 Android 全部九种界面语言资源。

## 安装

| 平台 | 安装包 | 系统要求 |
| --- | --- | --- |
| Android | `Recorder-0.9.0-android.apk` | Android 8.0 或更新（系统声音捕获需 Android 10 及以上），使用正式发行签名。 |
| macOS | `Recorder-0.9.0-arm64.dmg` | Apple Silicon，macOS 14 或更新。使用 ad-hoc 签名，尚未经 Apple 公证。 |

每份安装包均附有 SHA-256 校验文件。
