# 声笺 0.9.4

本版在 0.9.3 草稿（双端默认升级 **Gemini 4 Live Translate** 正式版同传模型）的基础上，使用纯原生 AppKit 全面重构 macOS 悬浮字幕，并与「系统声音 / 系统声音 + 麦克风」录制深度联动，补齐自由缩放、连续背景透明度、毛玻璃质感、三态显示切换与鼠标穿透锁定等桌面级字幕体验。

## macOS 悬浮字幕全面升级

- **系统声音录制显性入口与自动联动**：切换到「系统声音」或「系统声音 + 麦克风」时，底部音源模式栏直接展示「悬浮字幕」快捷切换胶囊与「开始系统声音录制时自动打开悬浮字幕」偏好项（默认开启）；系统声音采集启动后自动弹出悬浮字幕，用户本轮手动关闭或 LiveTranslate 自动切线续录时不再强行弹回。[原生 AppKit 悬浮字幕重构](https://github.com/IMMIEMIE/Recorder/pull/80)（关闭 [#79](https://github.com/IMMIEMIE/Recorder/issues/79)）
- **纯原生 AppKit 架构与全屏覆盖**：移除 `NSHostingView`/SwiftUI 嵌套，基于 `NSPanel`（`.borderless` + `.nonactivatingPanel` + `.floating`）与 `NSVisualEffectView`（9-slice 圆角遮罩）实现，覆盖全屏视频与会议窗口时不抢占焦点；通过 Combine 精准订阅并采用 $O(1)$ 惰性逆序扫描，完全隔离高频音量电平刷新。
- **8 方向自由缩放与多屏记忆**：支持拖拽主体移动、四边与四角（8 方向）自由调整宽高（含原生缩放光标与右下角悬停握把）以及方向键微调（`⇧` 加速、`⌥` 微调）；窗口位置与尺寸持久化并兼容迁移旧版 `subtitle.*` 偏好，外接显示器断开时自动回落至可见屏幕区域。
- **连续背景透明度、外观风格与三态双段字幕**：悬停自动浮现顶部轻工具栏与原生样式 `NSPopover`，支持 **0%–100% 连续背景不透明度滑块**、**毛玻璃 / 深色底板 / 仅文字（带阴影）** 三种背景风格、**14–48 pt** 字号调节，以及 **双语 / 仅译文 / 仅原文** 一键切换；展示「前一句（弱化）+ 当前句（高亮）」双段过渡，由 CoreText 统一测量与绘制并随高度动态分配行数。
- **实用控制与隐私保护**：支持一键停止录制、主窗口关闭后一键重新拉起、**屏幕共享时隐藏字幕**（`sharingType = .none`）以及 **锁定位置（鼠标穿透）**（可在主界面与顶部菜单栏一键解锁）；全部新增界面文案同步覆盖 9 种语言。

## macOS 与 Android 双端（承接 0.9.3 草稿）

- **Gemini Live 默认升级为 Gemini 4 Live Translate**：macOS 与 Android 的 Gemini Live 默认模型升级为正式版 `models/gemini-4-live-translate`，典型同传延迟降至 2 秒以内，并支持旧默认配置无感自动升级及新一代实时模型兼容加固。[Gemini 4 Live Translate 升级](https://github.com/IMMIEMIE/Recorder/pull/78)（关闭 [#77](https://github.com/IMMIEMIE/Recorder/issues/77)）

## 安装

| 平台 | 安装包 | 系统要求 |
| --- | --- | --- |
| Android | `Recorder-0.9.4-android.apk` | Android 8.0 或更新（系统声音捕获需 Android 10 及以上），使用正式发行签名。 |
| macOS | `Recorder-0.9.4-arm64.dmg` | Apple Silicon，macOS 14 或更新。使用 ad-hoc 签名，尚未经 Apple 公证。 |

每份安装包均附有 SHA-256 校验文件。
