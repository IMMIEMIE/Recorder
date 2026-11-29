# 声笺 0.9.2

本版在 0.9.1 草稿（四内置云端 LiveTranslate 服务卡片、Soniox 极速档、Gemini Live 3.5 与 Seed-LiveInterpret 2.0）的基础上，修复豆包同传 2.0 译音底噪与 Soniox 仅字幕界面/音频路由问题，统一全部内置服务为单 API Key 鉴权，并新增双端本地脱敏错误日志。

## macOS 与 Android 双端

- **修复豆包 Seed-LiveInterpret 2.0 译音强底噪**：按火山引擎 / BytePlus 同声传译 2.0 协议规范，`target_audio` 在 `format: "pcm"` + `rate: 24000` 下返回 32-bit `Float32` LE 浮点音频（不响应 `bits: 16`）。双端新增逐轮 4 字节跨帧对齐与 `Float32 LE → Int16 LE` 限幅转换层，消除译音底噪与失真，并完善拆包 `"OggS"` 拦截与尾字节不完整提示。[豆包译音解码修复](https://github.com/IMMIEMIE/Recorder/pull/72)（关闭 [#69](https://github.com/IMMIEMIE/Recorder/issues/69)）
- **修复 Soniox 仅字幕服务界面与外放防回声判断**：Android 主页底部工具栏与面对面「对话模式」（中栏按钮与溢出菜单）在选中 Soniox 时隐藏译音开关与停止译音入口，同时保留其他服务已保存的译音偏好；音频路由改用 `speechOutputActive` 判断外放防回声；录制中热切至仅字幕服务时自动停止播放并在切回支持译音的服务时恢复；macOS 与 Android 错误日志同步改记实际生效的 `speechOutputActive`。[Soniox 能力感知修复](https://github.com/IMMIEMIE/Recorder/pull/73)（关闭 [#70](https://github.com/IMMIEMIE/Recorder/issues/70)）
- **新增本地脱敏错误日志与设置页查看器**：记录连接失败、握手超时、服务端限流/鉴权错误及音频异常的结构化诊断信息（HTTP 状态码、WebSocket 关闭码、服务错误码、Trace ID 与会话参数），仅存本机并自动保留 30 天，支持展开详情、复制、导出与清空；所有 API Key / Token / URL 凭证均严格脱敏，绝不记录字幕原文与译文。补齐双端 9 种界面语言。[错误日志改动](https://github.com/IMMIEMIE/Recorder/pull/71)（关闭 [#66](https://github.com/IMMIEMIE/Recorder/issues/66)）
- **豆包 Seed-LiveInterpret 2.0 统一为单 API Key 鉴权**：移除「App Key（选填）」与旧版 `X-Api-App-Key` / `X-Api-Access-Key` 双凭证路径，四个内置服务统一只填写一个「专用 API Key」（豆包仅发送 `X-Api-Key`）；旧配置中已保存的 `appKey` 升级后自动忽略且不再写回。[单密钥鉴权改动](https://github.com/IMMIEMIE/Recorder/pull/68)（关闭 [#67](https://github.com/IMMIEMIE/Recorder/issues/67)）

## 安装

| 平台 | 安装包 | 系统要求 |
| --- | --- | --- |
| Android | `Recorder-0.9.2-android.apk` | Android 8.0 或更新（系统声音捕获需 Android 10 及以上），使用正式发行签名。 |
| macOS | `Recorder-0.9.2-arm64.dmg` | Apple Silicon，macOS 14 或更新。使用 ad-hoc 签名，尚未经 Apple 公证。 |

每份安装包均附有 SHA-256 校验文件。
