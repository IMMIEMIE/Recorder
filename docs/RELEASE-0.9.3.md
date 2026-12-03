# 声笺 0.9.3

本版将 macOS 与 Android 双端的 Google Gemini Live 默认模型升级为最新发布的正式版同传模型 **Gemini 4 Live Translate**（`models/gemini-4-live-translate`），显著降低同传启动延迟，同时增强旧版默认配置自动迁移与模型分类兼容性。

## macOS 与 Android 双端

- **Gemini Live 默认升级为 Gemini 4 Live Translate**：macOS 与 Android 的 Gemini Live 默认模型由 `models/gemini-3.5-live-translate-preview` 升级为正式版 `models/gemini-4-live-translate`，继续沿用 `translationConfig` 专用同传协议，覆盖 70+ 语种连续实时同传与云端译音，典型延迟由 2.5~3 秒降至 2 秒以内。[Gemini 4 Live Translate 升级](https://github.com/IMMIEMIE/Recorder/pull/78)（关闭 [#77](https://github.com/IMMIEMIE/Recorder/issues/77)）
- **旧默认模型无感自动升级并保护自定义配置**：从 `v0.9.0`（`models/gemini-2.5-flash-native-audio-preview-12-2025`）与 `v0.9.1`/`v0.9.2`（`models/gemini-3.5-live-translate-preview`）升级且未修改官方默认地址的用户会自动迁移至 `models/gemini-4-live-translate`；自定义代理端点、自定义模型 ID 及 Vertex AI `projects/…/models/…` 全路径均原样保留。
- **模型识别与新一代实时模型兼容加固**：双端在识别专用同传模型与纯音频实时模型时仅截取模型名段，避免 Vertex AI Project ID 触发误判，并以边界规则兼容 `gemini-4-live`、`gemini-4-flash-live`、`gemini-4-pro-live` 等新一代纯音频实时模型，关闭译音时自动走 `AUDIO` 模态 + 双向转写而不触发 `1007`。
- **双端引导文案与 9 语种本地化同步更新**：同步更新 macOS 与 Android 服务卡片的延迟标签（`<2s`）、简介、全部 9 种界面语言文案以及 `docs/PROVIDERS.md` 对接说明。

## 安装

| 平台 | 安装包 | 系统要求 |
| --- | --- | --- |
| Android | `Recorder-0.9.3-android.apk` | Android 8.0 或更新（系统声音捕获需 Android 10 及以上），使用正式发行签名。 |
| macOS | `Recorder-0.9.3-arm64.dmg` | Apple Silicon，macOS 14 或更新。使用 ad-hoc 签名，尚未经 Apple 公证。 |

每份安装包均附有 SHA-256 校验文件。
