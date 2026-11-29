# 声笺 0.9.1

本版把 macOS 与 Android 双端的云端 LiveTranslate 实时转译整理为四个内置服务卡片，新增 **Soniox 极速档**（定稿约 0.3 秒，仅字幕），并为每个服务提供对接指南和「复制给 AI 的提示词」。本版同时包含 0.9.0 草稿中的 Gemini Live 与 Seed-LiveInterpret 2.0 协议适配。

## macOS 与 Android 双端

- **新增 Soniox 低延迟服务（`soniox-rt` · `1.0`）**：默认模型 `stt-rt-v6`，单向翻译到目标语言，开启语义断句；API Key 只通过 `Authorization: Bearer` 请求头发送，不写进首条消息或 URL。「测试连接」以服务的 `pong` 确认密钥、模型和目标语言均被接受，不发送音频。原文与译文按行配对，句末迟到的译文仍归入刚结束的一行；停止录音时保留最后一句。Soniox 只提供字幕，选中时「播放译音」不可用，其他服务的译音设置保持不变。[Soniox 对接改动](https://github.com/IMMIEMIE/Recorder/pull/65)（关闭 [#62](https://github.com/IMMIEMIE/Recorder/issues/62)）
- **服务卡片介绍、对接指南与 AI 提示词**：四张服务卡片显示档位与延迟、适用网络和译音能力标签及一句简介；「查看对接指南」打开官方文档；「复制给 AI 的提示词」按当前界面语言生成分步开通与排错提示词，只含静态文字和内置默认值，不含已保存的密钥或自定义地址。各服务的填写项目、协议要点和价格查阅日期见 `docs/PROVIDERS.md`。9 种界面语言均已补齐。（[#65](https://github.com/IMMIEMIE/Recorder/pull/65)）
- **收敛为内置服务卡片**：移除自由新建配置，设置页改为内置服务卡片切换，低频项目收进「高级设置」；旧版多配置会无损迁移到对应服务，已保存的密钥无需重新输入；新增「恢复默认」，只重置当前服务的地址和模型参数。[服务卡片改动](https://github.com/IMMIEMIE/Recorder/pull/64)（关闭 [#60](https://github.com/IMMIEMIE/Recorder/issues/60)）
- **Gemini Live 默认改用专用同传模型** `gemini-3.5-live-translate-preview`，通过 `translationConfig` 指定目标语言；旧的默认模型会自动升级，自定义模型 ID 保持不变。[Gemini Live 改动](https://github.com/IMMIEMIE/Recorder/pull/63)（关闭 [#61](https://github.com/IMMIEMIE/Recorder/issues/61)）

## 安装

| 平台 | 安装包 | 系统要求 |
| --- | --- | --- |
| Android | `Recorder-0.9.1-android.apk` | Android 8.0 或更新（系统声音捕获需 Android 10 及以上），使用正式发行签名。 |
| macOS | `Recorder-0.9.1-arm64.dmg` | Apple Silicon，macOS 14 或更新。使用 ad-hoc 签名，尚未经 Apple 公证。 |

每份安装包均附有 SHA-256 校验文件。
