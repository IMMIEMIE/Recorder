# 声笺 iOS v0.10.0

在 Xcode 打开 [Shengjian.xcodeproj](Shengjian.xcodeproj)，选 **Shengjian** 和一台 iPhone 模拟器，按 ⌘R 运行。支持 iPhone、iPad，部署目标为 iOS 26.0。工程使用 Xcode 27.3 和 iOS 27.3 SDK 验证，无第三方运行依赖。

界面与功能依据 [Android 0.9.4 源码](https://github.com/IMMIEMIE/Recorder/tree/97decdcf0637c36187cd31a48b542e0bda43f5af/android) 和[原版设计规范](https://github.com/IMMIEMIE/Recorder/blob/97decdcf0637c36187cd31a48b542e0bda43f5af/docs/DESIGN.md)。iOS 目录包含从该版本适配的 Swift 协议、会话文件、导出和错误日志代码，沿用九种语言资源与纸笺声波图标。没有更改现有平台的运行逻辑。

## 界面

底栏包含语音、图文、历史和设置。语音页顶部可切换单人和双人。双人模式支持面对面对话。历史页分别查看语音会话与图文记录。以下为 iPhone 17 Pro 模拟器截图。录制、文字和图片结果使用测试输入和示例译文。

| 语音 | 录制 | 双人对话 |
| --- | --- | --- |
| ![翻译](Preview/Translation.png) | ![双语字幕](Preview/Recording.png) | ![面对面](Preview/Dialogue.png) |
| **文字翻译** | **图片覆盖** | **双语对照** |
| ![文字](Preview/Text.png) | ![图片](Preview/Photo.png) | ![双语](Preview/Bilingual.png) |
| **图文** | **历史** | **设置** |
| ![图文](Preview/Graph.png) | ![历史](Preview/History.png) | ![服务配置](Preview/Settings.png) |

iPhone 使用原生[底部标签栏](https://developer.apple.com/documentation/swiftui/enhancing-your-app-content-with-tab-navigation)和 [Liquid Glass](https://developer.apple.com/documentation/swiftui/applying-liquid-glass-to-custom-views) 控件。宽屏 iPad 在语音页并排显示会话列表与正文，标签栏遵循 iPadOS 布局。

## 文字、拍照和相册

1. 打开「图文」，选择目标语言，输入文字或使用粘贴按钮。Apple 本地模式默认等输入暂停 0.6 秒后翻译。首次使用可点「翻译」确认语言包下载。语言包安装后，受支持的语种可离线使用。自动识别有误时可手选原文语言。
2. 也可点「拍照」或「相册」。Vision 在本机识别文字。点「校对原文」修正识别结果，可切换图片覆盖、双语和仅译文。点图片放大，长按「按住看原图」对照，点文字区域查看单独译文。只有选择保存翻译图片时才申请相册添加权限。
   在三种结果页底部，点「再拍一张」继续拍照，或点「换图」从相册重新选择。全屏查看时也能点左上角的相机。下一张图片识别成功后才会替换当前内容。
3. 图文页左上角可切换到「AI 增强」。在「设置 → 图文 AI 翻译」填写兼容 OpenAI Chat Completions 的 HTTPS 地址、模型 ID 和密钥。可填服务基址或完整路径。测试连接会发送示例句子，成功后点「保存」。AI 模式只在手动翻译时提交原文或识别出的文字，可能计费。密钥按地址保存在钥匙串，语音服务单独配置。
4. 译文可以朗读、复制和分享。语音会话进行时会暂停图文朗读，避免回录。点底部录音状态可回到正在进行的会话。
5. 「历史 → 图文」支持搜索原文或译文、收藏、重开、删除和独立清空。仅在本机保存完成的文字对，原图不进入历史。再次打开图片记录会显示文字。可在设置关闭「保存图文历史」或「本地自动翻译」。

## 第一次语音翻译

1. 点「配置服务」，选择 Qwen LiveTranslate、Gemini Live、Seed-LiveInterpret 2.0 或 Soniox。可查看接入指南、复制不含个人配置的 AI 提示词。高级设置支持自定义服务地址、模型或资源 ID、断句参数及恢复默认。火山服务可选源语言。
2. 填写该服务的 API Key，点「测试连接」。测试只检查握手和会话配置，不采集音频。成功后保存。修改地址会清空未保存的密钥，留空保留当前地址已有的密钥。失败的测试不会自动覆盖旧配置。正式构建只允许 WSS。
3. 回到「语音」，选音源和目标语言，点「开始实时翻译」。麦克风权限在开始时申请。支持中、英、日、韩、法、德、西、俄八种目标语言。录制中可切换语言和已经配置的服务。点停止后等待尾句。
4. 「译音」支持流式或定稿后播放、音量和单独停播。Soniox 只返回字幕。外放可能回录，建议使用耳机。开启蓝牙麦克风后若没有合适的设备，将尝试使用内置麦克风。

应用把所选音源的音频发往所选服务，可能产生费用。「双人 → 面对面」只用麦克风，并行使用两条连接，输入用量约为单向的两倍。首次开启双路云端翻译前会提示用量。可切换上下两侧的语言、互换双方、旋转上半屏。语种无法确认时两侧都显示原文。对话外放译音时会暂时上传静音以避免回授，这段时间说的话可能不会被识别。

## 会话和后台使用

- **语音**　未定稿行实时更新。上滑阅读时暂停跟随，点「回到最新」恢复。点定稿行复制，长按可选原文或译文。录制中保留最近约 1000 行显示内容。网络切换、断线、拥塞时显示状态，支持自动重连、限流退避和连接断点。
- **历史 → 语音**　按日期分组，支持搜索、重命名、追加录制、删除和清空。浏览历史不会改变正在录制的会话。导出可选 TXT 或 Markdown，再选双语、原文或译文，可复制、分享或存到文件。
- **保存和隐私**　默认只在本机保存已定稿文字，文件位于应用私有的 `Library/Application Support/sessions`，排除系统备份。关闭保存后，含新增临时内容的会话仅留内存，重新开启保存也不会补写。音频不落盘，密钥按归一化地址保存在本机钥匙串。设置中的错误日志会脱敏，可查看、复制、分享、导出和清空，保留 30 天。
- **实时活动**　在锁屏或灵动岛查看状态和停止操作。为保护对话隐私，默认隐藏译文，可在设置中单独开启。系统可限制实时活动刷新。参见 [ActivityKit](https://developer.apple.com/documentation/activitykit/displaying-live-data-with-live-activities)。
- **悬浮字幕**　开启后提供双语或仅译文的画中画预览。在语音页点预览上的画中画按钮可主动打开。自动进入、位置、尺寸和跨应用显示受 iOS 画中画设置和设备能力限制。它采用 [AVKit](https://developer.apple.com/documentation/avkit/avpictureinpicturecontroller)，不申请安卓式悬浮窗权限。

## 真机运行和系统声音

1. 选择 **Shengjian** 和已连接的 iPhone，按 ⌘R 调试。主应用、Broadcast 和 ActivityWidget 共用项目级设置 `SHENGJIAN_BUNDLE_ID`，默认前缀为 `com.shengjian`。首次配置时，可在 `ios/Config/Signing.local.xcconfig` 分两行写入 `DEVELOPMENT_TEAM[sdk=iphoneos*] = 你的团队ID` 和 `SHENGJIAN_DEBUG_SUFFIX[sdk=iphoneos*] = .你的唯一后缀`。后缀用英文或数字，保留开头的点。此文件已加入 Git 忽略列表，只影响真机 Debug 构建。换用其他标识会安装为独立应用。
2. **iOS 27 及以上**使用 [ScreenCaptureKit 的系统选择器](https://developer.apple.com/documentation/screencapturekit/capturing-screen-content-on-ios)授权共享。在支持的设备上选择系统声音或系统与麦克风混音。仅订阅音频，排除应用自身译音。工程已声明音频和屏幕捕获[后台模式](https://developer.apple.com/documentation/bundleresources/information-property-list/uibackgroundmodes)。
3. **iOS 26** 使用 ReplayKit 直播扩展。系统音频需要为 Shengjian 与 Broadcast 注册并配置同一 [App Group](https://developer.apple.com/documentation/xcode/configuring-app-groups)，标识为 `group.<主应用 Bundle ID>`。将项目的 `SHENGJIAN_APP_GROUP_ENTITLEMENTS` 设为 `Config/Capture.entitlements`，让两个目标使用同一份授权文件。首次使用时在系统面板确认开始直播。扩展丢弃视频和系统提供的麦克风缓冲区，只把应用音频通过组内 Unix 套接字交给主应用。混音使用主应用麦克风。纯系统声音模式切后台可能被挂起，播放译音期间会短暂静音共享音频。
4. 模拟器不提供系统声音采集。未启用 App Group 的 iOS 26 构建仍能使用麦克风模式。受保护内容、通话或拒绝共享的应用可能没有可用声音。

## 验证

在仓库根目录执行。可将 iPhone 17 Pro 替换为本机已有的模拟器。

```bash
xcodebuild -project ios/Shengjian.xcodeproj -scheme Shengjian \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro' \
  -parallel-testing-enabled NO -testLanguage zh-Hans -testRegion CN test

xcodebuild -project ios/Shengjian.xcodeproj -scheme Shengjian \
  -destination 'generic/platform=iOS' -configuration Release CODE_SIGNING_ALLOWED=NO build

python3 ios/Tests/run_engine_tests.py
```

- 图文测试覆盖真实 Vision 文字识别、图片方向与覆盖区域、图文历史、自动翻译取消、AI 服务地址和响应校验。界面测试不调用付费服务。实机需再验证拍照、语言包下载、朗读和相册写入。
- 模拟器测试覆盖音频重采样与混音、协议状态机、语言和服务切换、双路会话、脱敏、历史和导出、密钥隔离、四个导航入口。集成测试用临时钥匙串条目和合成音频检查收尾、续录和会话归属。
- Python 脚本在 Mac 上编译同一份 Swift 引擎，启动四个仅监听回环地址的 WebSocket 服务，检查正常流程、连接拒绝、重定向、对话和断线恢复。无需真实密钥。
- 手动测试 Qwen 可运行 `python3 tests/mock_livetranslate_server.py /tmp/shengjian-port.txt`，把文件中的端口填入 Debug 版的 `ws://127.0.0.1:<端口>/ok`，使用 `mock-only`。停止测试后恢复默认地址。
- 未签名 Release 构建只能验证编译。发布前仍需用签名真机验证麦克风、蓝牙、扬声器回声、系统音频、后台与中断、实时活动、画中画以及所选云端账号的实际响应。
