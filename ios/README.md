# 声笺 iOS 与 watchOS v0.10.0

在 Xcode 打开 [Shengjian.xcodeproj](Shengjian.xcodeproj)，选 **Shengjian** 和一台 iPhone 模拟器，按 ⌘R 运行。支持 iPhone、iPad，部署目标为 iOS 26.0。工程使用 Xcode 27.3 和 iOS 27.3 SDK 验证，无第三方运行依赖。

界面与功能依据 [Android 0.9.4 源码](https://github.com/IMMIEMIE/Recorder/tree/97decdcf0637c36187cd31a48b542e0bda43f5af/android) 和[原版设计规范](https://github.com/IMMIEMIE/Recorder/blob/97decdcf0637c36187cd31a48b542e0bda43f5af/docs/DESIGN.md)。iOS 目录包含从该版本适配的 Swift 协议、会话文件、导出和错误日志代码，沿用九种语言资源与纸笺声波图标。没有更改现有平台的运行逻辑。

## 界面

底栏包含语音、图文、历史和设置。语音页顶部可切换「单人」和「双人」。iPhone 在「双人」下可选「面对面」或「手表互联」。横屏时，两组切换按钮并排显示，给字幕留出更多空间。历史页分别查看语音会话与图文记录。以下为 iPhone 17 Pro 模拟器截图。录制、文字和图片结果使用测试输入和示例译文。

| 语音 | 录制 | 双人对话 |
| --- | --- | --- |
| ![翻译](Preview/Translation.png) | ![双语字幕](Preview/Recording.png) | ![面对面](Preview/Dialogue.png) |
| **文字翻译** | **图片覆盖** | **双语对照** |
| ![文字](Preview/Text.png) | ![图片](Preview/Photo.png) | ![双语](Preview/Bilingual.png) |
| **图文** | **历史** | **设置** |
| ![图文](Preview/Graph.png) | ![历史](Preview/History.png) | ![服务配置](Preview/Settings.png) |

iPhone 使用原生[底部标签栏](https://developer.apple.com/documentation/swiftui/enhancing-your-app-content-with-tab-navigation)和 [Liquid Glass](https://developer.apple.com/documentation/swiftui/applying-liquid-glass-to-custom-views) 控件。宽屏 iPad 在语音页并排显示会话列表与正文，标签栏遵循 iPadOS 布局。

## Apple Watch 与 iPhone 对话

需要 iOS 26 及以上的 iPhone 和与它配对的 watchOS 26 及以上手表。在两端打开声笺开始对话，使用中请让 iPhone 保持在声笺对话页。单人、面对面、手表互联共用语音服务商、地址、模型、密钥和播放时机设置。也可在手表对话准备页开启「仅在 iPhone 本地翻译」，此选项会保留，关闭后恢复使用当前语音服务。图文 AI 配置单独管理。

| 在手机选择离线模式和语言 | 交给对方的 iPhone | 自己的 Apple Watch |
| --- | --- | --- |
| <img src="Preview/WatchSetup.png" width="245" alt="手表对话设置"> | <img src="Preview/WatchPhone.png" width="245" alt="手机显示双方的原文和译文"> | <img src="Preview/Watch.png" width="196" alt="手表优先显示对方说的话的译文"> |

对话截图来自配对模拟器。测试使用合成音频包和预设的识别、翻译结果，真实运行了 WatchConnectivity 传输和两端的对话界面。

1. 在 iPhone 点「语音 → 双人 → 手表互联」。手表未配对、未安装声笺或尚未打开时，手机会显示相应的提示。打开手表上的声笺，手机会自动更新连接状态。确认服务商和双方语言，征得对方同意后点「开始对话」。使用云端服务时，iPhone 需联网，会将双方发言的音频发给所选服务商，可能产生费用。密钥只在 iPhone 上读取。缺少密钥或连接失败时有提示，不会自动改用其他服务。连接和切换不会自行打开麦克风。
2. 把 iPhone 交给对方。两人轮流在自己的设备点按麦克风，开始后可以持续讲话，停顿不结束发言。说完再点一次停止。同一时间只有一台设备可以发言。手表只响应佩戴者的点按，iPhone 不会远程打开手表麦克风。
3. 字幕自动跟随最新一句。向上滚动可以回看，点向下箭头回到最新。手表把语言放在时钟旁，底部保留一排操作按钮。iPhone 的说话按钮跟随对方的语言。两端的扬声器开关相互独立，默认关闭。在接收译音的设备上打开扬声器。云端模式播放服务商返回的音频，Soniox 仅提供字幕。离线模式在接收端使用系统朗读，支持点按重听。自己开始说话、关闭朗读或结束对话时会停止播放。实际出声时间受系统语音和音频路由影响。
4. 首次使用需要各自的麦克风权限。离线模式还需要 iPhone 语音识别权限。离线使用前，先在 iPhone「图文」用 Apple 模式测试两个翻译方向，按提示下载语言包，并确认两种语言都可在本机听写。离线模式只用已安装的语言包，保持两台设备间的蓝牙或本地无线连接即可。部分语种或设备不支持本地听写或翻译，会显示提示，不会自动把语音发往云端。
5. 点击手机左上角的叉号结束对话，回到手表设置。两句之间也可以点「切换到面对面」直接结束手表会话并回到同机双人界面。两种模式共用语言选择。面对面录制中请先停止录制再切换。

### 手表息屏

- 在亮屏的手表上点按麦克风，看到计时开始后即可放下手腕。已经开始的收音可在后台继续，抬腕后点停止。手机仍负责识别、翻译和可选的译音播放。持续收音、传输会增加耗电。
- 手表作为接收端时，手机可以继续识别翻译。手表会尝试播完当前发言的译音，实时接收取决于系统是否仍在传递消息。抬腕后会同步最新字幕。
- 来电、Siri 等系统中断或连接长时间不可用时，收音会停止。回到手表上的声笺，确认连接后再点麦克风。应用不会在后台自行开启麦克风。参见 [Apple 对 watchOS 录音的说明](https://developer.apple.com/forums/thread/750432) 和 [WatchConnectivity 实时消息条件](https://developer.apple.com/documentation/watchconnectivity/wcsession/isreachable)。

### 连续发言与译音

| 原文增长后自动跟随译文 | 暂时断联时保留字幕 |
| --- | --- |
| <img src="Preview/WatchLive.png" width="208" alt="模拟器示例，最新译文与底部一排操作按钮"> | <img src="Preview/WatchReconnect.png" width="208" alt="模拟器示例，手表断线后仍能回看并重连"> |

- 发言没有固定结束时间。云端模式根据发言设备选择翻译方向，每轮只用一路实时服务。字幕和译音直接来自服务商。选择 Seed 时，开启译音的接收端使用语音到语音模式，音色还原效果取决于服务返回的音频。
- 离线模式下，iPhone 优先使用设备已安装且可用的 Apple 长语音识别模型。根据 [SpeechTranscriber 的定稿结果](https://developer.apple.com/documentation/speech/speechtranscriber/result) 更新字幕。预览可以改写，每个定稿片段进入一次本地翻译队列。模型把单个词确认为独立回答时仍会保留它。
- 若没有适用的本地长语音模型，则使用已安装的本机听写。听写的临时句号会等到后文或识别结果确认再提交。考虑到 [Apple 对单次听写时长的建议](https://developer.apple.com/documentation/speech/sfspeechrecognizer)，手机会自动接续多个短识别任务，切换时暂存音频，未说完的部分保留到下一段。两种模式都不按字数、词数、逗号或固定停顿切句。长时间没有定稿或明确句末时，可能要等更久才听到译音。
- 云端译音可在翻译期间流式播放，或按设置在定稿后播放。手表发言时由 iPhone 播放，手机发言时由 iPhone 通过本地连接向手表发送 24 kHz 单声道 PCM16 音频，手表按会话、发言和包序号去重播放。云端模式不再叠加系统朗读，也不提供文字重听。
- 离线模式每句译文完成后即可播放，下一句继续识别和翻译。手表接收手机发来的文字，通过表上的系统语音合成播放。已播字幕按会话和字幕编号去重，字幕修订、重连或抬腕不会触发整句重播。实际重复说的同一句话仍然分别保留。手动重听不受影响。
- 收音期间按原有设置保存已定稿的文字。停止时会处理最后一段音频和待翻译句子。翻译失败时保留原文，后面的句子照常翻译。本地翻译失败时，等本轮结束，可以在 iPhone 对应句子下点「重试翻译」。
- 本机不会自动朗读自己说的话。两台设备靠得很近时，外放仍可能被另一端收音，建议调低音量或使用耳机。

### 断联时回看

- 手机或手表暂时断开、应用退到后台时，两端都保留本次对话中已收到的字幕，可继续滚动回看。没有清空倒计时。手表上的当前对话只保存在内存中，系统终止应用后需要从手机重新同步。手表离线时可点左下角的叉号关闭本机回看，不影响手机。
- 已开始对话后，如果手表暂时离线，手机仍能点按说话并按本次会话选定的方式翻译。手机进入后台会暂停会话。手表短暂失联时会在内存中保留待发送的音频。手机会尝试翻译断线前连续收到的语音，未送达的部分需要重说。回到前台并重新连接后自动同步，不会自行重开麦克风或重新朗读整段记录。
- 点手机左上角的叉号或切换到面对面会结束对话。若手表离线，重新同步后才会收到结束通知。切换手表或取消配对后，手机上的旧对话仅供回看，不会发给新手表。iPhone「历史 → 语音」按现有保存设置保留已定稿的原文及成功的译文，A 为手表、B 为手机。手表互联模式只保留定稿文字，双方的音频均只用于本轮对话。

手表在前台定期检查连接。字幕没有变化时只传简短回执，唤醒或手动重连时重新获取最新页面。手表收音期间，若手机连续 9 秒没有收到新的音频包，手机会结束本次手表收音并处理已收到的部分。

手表通过 WatchConnectivity 按序发送单声道 16 kHz PCM 音频。每批最多 5 帧，收到回执再发送下一批。等待发送的音频只在内存缓存约 8 秒。连接仍可用时，发送失败的音频或结束标记最多重试一次。手机按轮次和序号忽略重复帧，不拼接缺口两侧的语音。字幕推送失败不影响正在进行的收音，手表可以通过后续回执重新同步。手机界面保留最近 200 句，手表在 48 KB 消息预算内同步最近 32 句，向上滚动可回看。

### 配对开发

- 在 Xcode 安装 watchOS 平台和运行时，选择已配对的 iPhone 与 Apple Watch。先用 `Shengjian` 方案运行手机端，再用 `ShengjianWatch` 方案运行手表端。iPhone 应用中已嵌入手表伴侣应用。
- 真机调试要在两台设备上分别开启开发者模式。若使用下文的个人本地签名配置，将两行 `[sdk=iphoneos*]` 复制为 `[sdk=watchos*]`，保证两端使用相同团队和调试后缀。手表标识为主应用标识加 `.watchkitapp`，`WKCompanionAppBundleIdentifier` 对应主应用。
- 如果 Xcode 仅列出 iPhone，请解锁手表，让手表与 Mac 使用同一个 Wi-Fi，在 Xcode → Open Developer Tool → [Device Hub](https://developer.apple.com/documentation/xcode/managing-your-simulated-and-physical-devices-in-device-hub) 里点「＋ → Pair Nearby Device…」选择手表。部分系统需先发起配对，手表「设置 → 隐私与安全性」中才会出现[开发者模式](https://developer.apple.com/documentation/xcode/enabling-developer-mode-on-a-device)。如有重启和信任提示，在手表上确认。较早版本的 watchOS 请保持配对的 iPhone 用数据线连接 Mac。开发版签名需要包含实际要调试的手表。
- 模拟器可验证连接、界面和消息处理。离线模式真机回归可在断开外网且保留蓝牙连接的条件下，在任一端一次录音中说三句，中间短暂停顿，最后再点结束。检查两端原文与译文是否按序保留，再换另一端重复。实际收音距离、扬声器、语言包、手腕放下及断开重连仍需配对真机验证。

## 文字、拍照和相册

1. 打开「图文」，选择目标语言，输入文字或使用粘贴按钮。Apple 本地模式默认等输入暂停 0.6 秒后翻译。首次使用可点「翻译」确认语言包下载。语言包安装后，受支持的语种可离线使用。自动识别有误时可手选原文语言。
2. 也可点「拍照」或「相册」。Vision 在本机识别文字。点「校对原文」修正识别结果，可切换图片覆盖、双语和仅译文。点图片放大，长按「按住看原图」对照，点文字区域查看单独译文。只有选择保存翻译图片时才申请相册添加权限。
   在三种结果页底部，点「再拍一张」继续拍照，或点「换图」从相册重新选择。全屏查看时也能点左上角的相机。下一张图片识别成功后才会替换当前内容。
3. 图文页左上角可切换到「AI 增强」。在「设置 → 图文 AI 翻译」填写兼容 OpenAI Chat Completions 的 HTTPS 地址、模型 ID 和密钥。可填服务基址或完整路径。测试连接会发送示例句子，成功后点「保存」。AI 模式只在手动翻译时提交原文或识别出的文字，可能计费。密钥按地址保存在钥匙串，语音服务单独配置。
4. 译文可以朗读、复制和分享。语音会话进行时会暂停图文朗读，避免回录。点底部录音状态可回到正在进行的会话。
5. 「历史 → 图文」支持搜索原文或译文、收藏、重开、删除和独立清空。仅在本机保存完成的文字对，原图不进入历史。再次打开图片记录会显示文字。可在设置关闭「保存图文历史」或「本地自动翻译」。

## 第一次语音翻译

1. 在底部「设置 → 实时转译服务」选择 Qwen LiveTranslate、Gemini Live、Seed-LiveInterpret 2.0 或 Soniox。可查看接入指南、复制不含个人配置的 AI 提示词。高级设置支持自定义服务地址、模型或资源 ID、断句参数及恢复默认。火山服务可选源语言。
2. 填写该服务的 API Key，点「测试连接」。测试只检查握手和会话配置，不采集音频。成功后保存。修改地址会清空未保存的密钥，留空保留当前地址已有的密钥。失败的测试不会自动覆盖旧配置。正式构建只允许 WSS。
3. 在「设置」选好音源，按需开启悬浮字幕。回到「语音」，确认当前音源，选择目标语言，点「开始实时翻译」。麦克风权限在开始时申请。支持中、英、日、韩、法、德、西、俄八种目标语言。录制中可切换目标语言。要更换服务或音源，请先停止录制，再到「设置」调整。
4. 「译音」支持流式或定稿后播放、音量和单独停播。Soniox 只返回字幕。外放可能回录，建议使用耳机。开启蓝牙麦克风后若没有合适的设备，将尝试使用内置麦克风。

应用把所选音源的音频发往所选服务，可能产生费用。「双人 → 面对面」只用麦克风，并行使用两条连接，输入用量约为单向的两倍。首次开启双路云端翻译前会提示用量。可切换上下两侧的语言、互换双方、旋转上半屏。遇到第三种语言或无法确定说话方时，每侧显示各自的译文，缺译时显示原文。只有确认说话方后才会播放对方的译音。面对面外放时，应用会尝试消除回声，检测到插话时会暂时降低译音音量。开启原始录音时，本地录音保留麦克风采集到的声音，只有发往识别服务的音频会过滤与译音高度匹配的回声片段。外放仍可能被麦克风收录，戴耳机可直接边听边说。

## 会话和后台使用

- **语音**　未定稿行实时更新。上滑阅读时暂停跟随，点「回到最新」恢复。点定稿行复制，长按可选原文或译文。录制中保留最近约 1000 行显示内容。网络切换、断线、拥塞时显示状态，支持自动重连、限流退避和连接断点。
- **历史 → 语音**　按日期分组，支持搜索、重命名、追加录制、删除和清空。浏览历史不会改变正在录制的会话。导出可选 TXT 或 Markdown，再选双语、原文或译文，可复制、分享或存到文件。
- **会话回放**　iPhone 的单向与面对面模式默认保存原始音频，覆盖麦克风、系统声音和混音。手表互联模式不录制原始音频。历史会话可以按字幕定位、连续回放各段录音、拖动进度条或使用 0.75～2 倍速。长按字幕可复制文字。多段录音可以无损合并为一个 M4A 文件供保存或分享。没有定稿文字时也会保留有效录音。
- **保存和隐私**　定稿原文、译文和原始音频默认位于应用私有的 `Library/Application Support/sessions`，排除系统备份。录音文件在 `audio/<id>/seg-<index>.m4a`，不上传、不进错误日志，格式为 16 kHz 单声道 AAC-LC、48 kbps，每小时约 21 MB。译音和未定稿文字只留在内存。密钥按归一化地址保存在本机钥匙串。脱敏的错误日志保留 30 天，可在设置中查看、复制、分享、导出和清空。
- **空间管理**　可在设置中关闭「录制原始音频」、查看占用或仅清理录音并保留文字。删除会话也会删除其录音。关闭「保存会话记录」后，新增文字和音频都不写盘，重新开启也不会补写临时会话。
- **实时活动**　在锁屏或灵动岛查看状态和停止操作。为保护对话隐私，默认隐藏译文，可在设置中单独开启。系统可限制实时活动刷新。参见 [ActivityKit](https://developer.apple.com/documentation/activitykit/displaying-live-data-with-live-activities)。
- **悬浮字幕**　开启后提供双语或仅译文的画中画预览。在语音页点预览上的画中画按钮可主动打开。自动进入、位置、尺寸和跨应用显示受 iOS 画中画设置和设备能力限制。它采用 [AVKit](https://developer.apple.com/documentation/avkit/avpictureinpicturecontroller)，不申请安卓式悬浮窗权限。

## 真机运行和系统声音

1. 选择 **Shengjian** 和已连接的 iPhone，按 ⌘R 调试。主应用、Broadcast 和 ActivityWidget 共用项目级设置 `SHENGJIAN_BUNDLE_ID`，默认前缀为 `com.shengjian`。首次配置时，可在 `ios/Config/Signing.local.xcconfig` 分两行写入 `DEVELOPMENT_TEAM[sdk=iphoneos*] = 你的团队ID` 和 `SHENGJIAN_DEBUG_SUFFIX[sdk=iphoneos*] = .你的唯一后缀`。后缀用英文或数字，保留开头的点。此文件已加入 Git 忽略列表，只影响真机 Debug 构建。换用其他标识会安装为独立应用。
2. **iOS 27 及以上**使用 [ScreenCaptureKit 的系统选择器](https://developer.apple.com/documentation/screencapturekit/capturing-screen-content-on-ios)授权共享。在支持的设备上选择系统声音或系统与麦克风混音。仅订阅音频，排除应用自身译音。工程已声明音频和屏幕捕获[后台模式](https://developer.apple.com/documentation/bundleresources/information-property-list/uibackgroundmodes)。
3. **iOS 26** 使用 ReplayKit 直播扩展。系统音频需要为 Shengjian 与 Broadcast 注册并配置同一 [App Group](https://developer.apple.com/documentation/xcode/configuring-app-groups)，标识为 `group.<主应用 Bundle ID>`。将项目的 `SHENGJIAN_APP_GROUP_ENTITLEMENTS` 设为 `Config/Capture.entitlements`，让两个目标使用同一份授权文件。首次使用时在系统面板确认开始直播。扩展丢弃视频和系统提供的麦克风缓冲区，只把应用音频通过组内 Unix 套接字交给主应用。混音使用主应用麦克风。纯系统声音模式切后台可能被挂起，播放译音期间会短暂静音共享音频。
4. 模拟器不提供系统声音采集。未启用 App Group 的 iOS 26 构建仍能使用麦克风模式。受保护内容、通话或拒绝共享的应用可能没有可用声音。

## 验证

在仓库根目录执行。可将 iPhone 17 Pro 替换为本机已有的模拟器。配对测试时先在手表上运行 ShengjianWatch。手机测试会检查跨模式服务商选择、手表入口、面对面切换、语言互换和返回流程，手表已连接时还会进入和退出交接界面。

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
