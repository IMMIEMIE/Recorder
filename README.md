# 声笺 · Local Recorder

> Local-first, real-time speech transcription and translation for Apple Silicon Macs.
> 面向 Apple Silicon Mac 的本地优先实时语音转写与翻译工具。

![A microphone feeding a waveform into multilingual transcripts and subtitles](assets/readme/hero.png)

[![Platform](https://img.shields.io/badge/platform-macOS%2014%2B-000000?logo=apple)](https://www.apple.com/macos/)
[![Architecture](https://img.shields.io/badge/architecture-Apple%20Silicon-555555)](#requirements--环境要求)
[![License](https://img.shields.io/badge/license-Recorder%20NoAnthropic%201.0-blue.svg)](LICENSE)

## iOS 与 Apple Watch v0.10.0

在 Xcode 打开 [ios/Shengjian.xcodeproj](ios/Shengjian.xcodeproj)，选 Shengjian 和一台 iPhone。支持 iOS 26 及以上。单人同传和同机双人对话需要配置实时翻译服务。在 iPhone「语音 → 双人」中，可一键选择「面对面」或「手表互联」。声笺自动检测配对手表的连接状态。手表互联时两人用各自的设备轮流说话。默认与单人、面对面共用实时翻译服务，双方分别控制译音。也可开启「仅在 iPhone 本地翻译」，使用离线识别、翻译和系统朗读。图文页可输入文字、拍照或从相册导入，默认在本机识别和翻译，支持可选的 AI 增强。参见 [界面截图、真机签名、使用说明与测试](ios/README.md)。

## Windows x86 测试版

`codex/windows-x86` 分支新增原生 Windows 32 位桌面移植，支持 Windows 10 1809 及以上（也可在 64 位 Windows 运行）。安装包包含 .NET 运行环境和 Whisper CPU 引擎：

- 安装版：`dist/Shengjian-0.5.0-windows-x86-setup.exe`
- 免安装版：`dist/Shengjian-0.5.0-windows-x86-portable.zip`（完整解压后运行 `Shengjian.exe`）
- 首次使用：设置 → 本地模型 → 下载 Whisper Tiny → 保存；再选择音源开始转写。

已移植麦克风、系统声音、音频文件、本地 Whisper、OpenAI 兼容转写、千问流式 ASR、文字版 LiveTranslate、API 逐句翻译、置顶字幕、托盘、快捷键及 TXT/SRT 导出。MLX/Qwen 本地识别及本地翻译、AI 提问、译音播放暂未移植。模型不包含在安装包中，本地模式无需 API Key。

x64 0.6.1 预览版（Windows 11，CPU/NVIDIA CUDA，本地 Qwen3-ASR/Whisper 与本地翻译）的说明同样在 [windows/README.md](windows/README.md)。修复与迁移计划见 [windows/FIX-MIGRATION-PLAN.md](windows/FIX-MIGRATION-PLAN.md)。

构建和验证详情见 [Windows 开发与使用说明](windows/README.md)。下方原有说明主要针对 macOS 版。

## What it does / 项目简介

**声笺 (Shengjian)** turns microphone, audio-file, or system-audio input into near-real-time text on your Mac. Recognition can use local MLX models, an OpenAI-compatible audio transcription API, or a streaming WebSocket ASR service (Qwen-Audio ASR Flash Streaming); the app can also show a floating subtitle window and translate completed sentences with either a local model or an API.

**声笺**可将麦克风、音频文件或系统声音近实时转写为文本。识别可使用本机 MLX 模型、兼容 OpenAI 音频转写接口的 API 或千问流式语音识别（WebSocket）；应用还支持悬浮字幕窗口，以及通过本地模型或 API 对定稿句子进行翻译。

Local transcription does not upload audio. Cloud LiveTranslate streams audio to the selected service; the experimental local Hy-SimulMT mode runs offline after its model is downloaded and its runtime has passed validation. API transcription sends speech segments to the selected service. Model downloads, optional AI prompts, and optional API translation also require network access; see [Privacy / 隐私](#privacy--隐私) for the exact boundary.

本地转写不会上传音频。云端 LiveTranslate 会持续发送音频到所选服务；实验性的本地 Hy-SimulMT 模式在模型下载完成、推理程序通过验证后离线运行。API 识别会将语音片段发送到所选服务。模型下载、可选 AI 提问和可选 API 翻译也需要联网；准确的数据边界见[隐私](#privacy--隐私)。

## Highlights / 特性

- **Three audio sources** — microphone, audio file (WAV, AIFF, M4A, MP3, and other system-decodable formats), or system audio.
  **三种音源** — 麦克风、音频文件（WAV、AIFF、M4A、MP3 等系统可解码格式）和系统声音。
- **Local, near-real-time transcription** — Qwen3-ASR 1.7B by default; Whisper Large v3 Turbo is also available.
  **本地近实时识别** — 默认 Qwen3-ASR 1.7B，也可切换至 Whisper Large v3 Turbo。
- **API transcription** — OpenAI-compatible audio transcription or streaming WebSocket ASR (text appears while you speak), with configurable address, model ID, and API key.
  **API 识别** — 支持 OpenAI 兼容音频转写和 WebSocket 流式识别（边说边出字），可配置地址、模型 ID 与 API Key。
- **Smart endpointing** — reuses previews and conservatively detects sentence endings to reduce duplicate inference and awkward cutoffs.
  **智能定稿** — 复用预览结果并保守判断句末，减少重复推理与生硬断句。
- **Live translation** — local Qwen3/Hunyuan models or saved OpenAI-compatible API profiles, with nine target languages.
  **实时翻译** — 可用本地 Qwen3/Hunyuan 模型或已保存的 OpenAI 兼容 API 服务，并内置九种目标语言。
- **Subtitle and workflow tools** — always-on-top subtitles, text copy/export, menu-bar controls, and configurable shortcuts.
  **字幕与工作流工具** — 置顶字幕、复制与导出文本、菜单栏控制及可配置快捷键。

## Requirements / 环境要求

| Requirement / 要求 | Details / 说明 |
| --- | --- |
| Hardware / 硬件 | Apple Silicon Mac |
| Operating system / 系统 | macOS 14 Sonoma 或更高版本 |
| Build tools / 构建工具 | Xcode with the Metal Toolchain component (`xcodebuild -downloadComponent MetalToolchain`) / 完整 Xcode 及 Metal Toolchain 组件 |
| Disk & network / 磁盘与网络 | Model weights are downloaded separately; the default ASR model is about 4.08 GB / 模型权重需另行下载；默认识别模型约 4.08 GB |

> The app is currently locally signed and not notarized, so macOS may require manual approval on first launch.
> 当前应用为本地签名、未公证版本；首次启动时 macOS 可能要求手动允许。

## Quick start / 快速开始

### Build from source / 从源码构建

```bash
git clone https://github.com/IMMIEMIE/Recorder.git
cd Recorder
./scripts/build.sh
open "dist/声笺.app"
```

`build.sh` builds the Swift app (ordinary local MLX inference via [mlx-swift](https://github.com/ml-explore/mlx-swift), dependencies pinned in `Package.resolved`), compiles the MLX Metal kernels, and produces `dist/声笺.app`. A verified Hy-SimulMT helper is bundled separately when its real-model validation report matches the executable. Running the app needs no Python environment. To make a DMG as well:

`build.sh` 构建 Swift 应用（普通本地模型通过 mlx-swift 在进程内推理，依赖版本锁定于 `Package.resolved`），编译 MLX 的 Metal 内核，生成 `dist/声笺.app`。当真实模型验证报告与可执行文件匹配时，另行打包 Hy-SimulMT 辅助进程；运行应用无需 Python 环境。如需 DMG，可继续运行：

```bash
./scripts/package.sh
```

### First transcription / 第一次转写

1. In **Settings → Transcription**, choose a local ASR model and select **Download model**, or choose **API service** and enter its base URL, audio transcription model ID, and API key before selecting **Connect / Switch**.
   在**设置 → 转写**选择本地识别模型并点击**下载模型**，或选择 **API 服务**，填写 Base URL、音频转写模型 ID 和 API Key 后点击**连接 / 切换**。
2. Choose microphone, audio file, or system audio in the main window.
   在主窗口选择麦克风、音频文件或系统声音。
3. Click **Start transcription** and grant the requested macOS permission.
   点击**开始转写**，按提示授予 macOS 权限。
4. Stop to process the final phrase; then copy or export the transcript.
   停止后会处理尾句；随后可复制或导出文本。

Both apps follow the system language by default. To choose Simplified Chinese, Traditional Chinese, English, Japanese, Korean, Spanish, French, German, or Tamil, open **Settings → Transcription → Interface language** on macOS or **Settings → Interface language** on Android. On Android 13 and later, you can also use the system’s app language settings.
两端默认跟随系统。要选择简体中文、繁体中文、英语、日语、韩语、西班牙语、法语、德语或泰米尔语，请打开 macOS 的**设置 → 转写 → 界面语言**或 Android 的**设置 → 界面语言**。Android 13 及以上也可通过系统的应用语言设置切换。

Select a session in the sidebar to review it or **Continue recording**. Click a caption to play the original audio at that point. Right-click to copy text. The player joins recorded segments in order, supports 0.75× to 2× playback, and lets you save or share one M4A file. You can still export TXT or Markdown in both languages, source only, or translation only.
选中侧栏里的会话即可回看或**继续录制**。有录音的字幕可以点按定位回放，右键复制文字。播放器按顺序连续播放各段录音，支持 0.75～2 倍速，也可保存或分享合并后的 M4A 文件。即使没有定稿文字，录音仍会保留。文字仍可按双语、仅原文或仅译文导出为 TXT 或 Markdown。

The default shortcut is `Control + Option + Space`. Open subtitle mode from the toolbar or menu bar. Subtitles show only the latest lines (YouTube-style bars or shadowed text); drag them or use the arrow keys (Shift: faster, Option: finer) while they are focused, and right-click for size, lines, background and translation. In the main window, new text no longer pulls you down while you read earlier lines; use “回到底部” (⌘↓) to jump back and follow again.
默认快捷键为 `Control + Option + Space`；可从工具栏或菜单栏打开字幕模式。字幕只显示最新几行文字（每行半透明底色，或仅文字带阴影）；可拖动，或在字幕获得焦点时用方向键移动（⇧ 加速、⌥ 微调），右键可调整字号、行数、背景与译文。主窗口中向上翻看历史时，新文字不会再强制滚到底部；点「回到底部」（⌘↓）即可返回并继续自动跟随。

## Models and translation / 模型与翻译

### Speech recognition / 语音识别

| Preset / 预设 | Model ID | Approx. download / 约下载大小 |
| --- | --- | --- |
| Qwen3-ASR 1.7B (default / 默认) | `mlx-community/Qwen3-ASR-1.7B-bf16` | 4.08 GB |
| Whisper Large v3 Turbo | `mlx-community/whisper-large-v3-turbo` | 1.61 GB |

Custom MLX-compatible Qwen3-ASR or Whisper IDs and local model directories are supported. Arbitrary Hugging Face and raw PyTorch/Transformers checkpoints are not directly supported.
支持兼容 MLX 的自定义 Qwen3-ASR / Whisper ID 与本地模型目录；不直接支持任意 Hugging Face 模型或原始 PyTorch/Transformers 权重。

For API recognition, enter the base URL such as `https://api.example.com/v1` and a model that supports `POST /audio/transcriptions`. The app sends WAV speech segments, including provisional previews, to that service; preview requests can increase usage and fees. API recognition requires a connection and does not download model weights.
API 识别请填写 Base URL（如 `https://api.example.com/v1`）和支持 `POST /audio/transcriptions` 的模型。应用会将 WAV 语音片段（包括预览片段）发送给该服务；预览请求可能增加用量和费用。API 识别无需下载模型，但需要联网。

#### Streaming ASR over WebSocket / WebSocket 流式识别

在**设置 → 转写**选择 **API 服务 → API 类型 → WebSocket 调用**，只需填写千问AI平台（qianwenai.com）的 API Key。模型固定为 `qwen-audio-3.0-asr-flash-streaming`，接口固定为 `wss://maas.qianwenaiapi.com/api-ws/v1/inference`，不可修改。

点击**保存 / 启用**，可先用**测试连接**确认密钥和模型权限，再回到主窗口开始转写。若已开启 LiveTranslate 独立模式，先在 LiveTranslate 页将它关闭。测试连接只启动识别任务，不采集或发送音频。

录音期间，音频约每 100 ms 一帧持续发送到服务端，识别中的文字实时显示；服务端检测到停顿后定稿整句，定稿句照常进入逐句翻译。停顿时长用转写设置中的「停顿定稿」调整（对应服务端 `max_sentence_silence`），「语言」设置作为识别语种提示。实时音频流会发送给该服务，按音频时长计费（模型页标价 ¥0.00033/秒）。密钥只在原生客户端使用，不交给本地推理后端或写入配置文件。早期版本保存的其他地址或模型（如千问实时语音 `…/api-ws/v1/realtime`）会自动改为上述固定值，并沿用已保存的密钥。阿里云百炼的密钥不能用于此接口。

协议依据：[模型页面](https://www.qianwenai.com/models/qwen-audio-3.0-asr-flash-streaming)、[WebSocket 接入指南](https://help.aliyun.com/zh/model-studio/fun-asr-realtime-websocket-api)、[客户端事件](https://help.aliyun.com/zh/model-studio/fun-asr-client-events)、[服务端事件](https://help.aliyun.com/zh/model-studio/fun-asr-server-events)。

### Sentence translation / 逐句翻译

Translation runs only after a segment is finalized, never on transient preview text. Choose **Local model** or **API service** in **Settings → Translation**.
翻译只处理定稿文本，不会发送识别中的预览文字。在**设置 → 翻译**中选择**本地模型**或 **API 服务**。

| Local preset / 本地预设 | Model ID | Approx. download / 约下载大小 |
| --- | --- | --- |
| Qwen3 4B Instruct (default / 默认) | `mlx-community/Qwen3-4B-Instruct-2507-4bit` | 2.26 GB |
| Hunyuan-MT 7B | `mlx-community/Hunyuan-MT-7B-4bit` | 4.22 GB |

Targets are Simplified Chinese, Traditional Chinese, English, Japanese, Korean, French, German, Spanish, and Russian. API translation sends only finalized text to the saved service; fees are determined by that provider.

目标语言包括简体中文、繁體中文、英语、日语、韩语、法语、德语、西班牙语和俄语。API 翻译仅将定稿文本发送给已保存服务；费用由服务商决定。

### LiveTranslate 独立实时翻译

顶部的**使用 LiveTranslate 独立转写与翻译**开关启用该模式；下方的**使用本地模型 Hy-SimulMT**开关选择本地模型，关闭时使用云端 Qwen。升级后恢复原来的本地或云端选择，两种方式的设置分别保留。

#### 云端 Qwen

在**设置 → LiveTranslate**关闭本地模型开关，填写专用 API Key，选择目标语言，点击**保存**和**测试连接**，然后开启主开关。返回主窗口选择音源并开始转写，无需下载识别或翻译模型。

- 内置四个云端服务：Qwen LiveTranslate、Gemini Live、Seed-LiveInterpret 2.0 和极速档 Soniox（定稿约 0.3 秒，只提供字幕，不支持译音）。每张服务卡片标注档位、延迟、适用网络和译音能力，提供「查看对接指南」和「复制给 AI 的提示词」（按界面语言生成，不含密钥）。各服务的开通步骤、需要填写的项目和协议要点见 [docs/PROVIDERS.md](docs/PROVIDERS.md)。

- Qwen 预设模型为 `qwen3.8-livetranslate-flash-realtime`；默认地址为 `wss://maas.qianwenaiapi.com/api-ws/v1/realtime`。也可填写账户对应的工作空间 WSS 地址，例如 `wss://{WorkspaceId}.cn-beijing.maas.aliyuncs.com/api-ws/v1/realtime`；密钥须与地址所属区域和工作空间匹配。
- 点「新建」填写名称、WSS 地址和模型 ID。服务需兼容 Qwen LiveTranslate 3.8。可在同一地址保存多个模型，共用该地址的密钥。点击「保存」后可在「服务配置」中直接切换。测试草稿会等待服务确认语言、输出方式和译音格式。
- 「断句和上行音频」可选静音检测或说话人检测。默认使用 PCM16 单声道 16 kHz，静音阈值 0.5、时长 1000 毫秒。运行 `PROBE_PROFILE="配置名称" PROBE_SESSION=1 scripts/probe_livetranslate.sh` 可以用该配置测量握手和字幕延迟。也可从此处复制配置到 JSON 文件，使用 `PROBE_CONFIG=文件路径` 运行同一探针。
- 麦克风、系统声音和音频文件均支持；原文和译文边生成边显示，可使用悬浮字幕、复制和 TXT/Markdown 导出。默认仅输出文字；可在设置中开启「播放译音」并设置音量，保存后在下次会话生效，使用系统当前输出设备。播放时机可选「边说边播放」（默认，收到译音即播放）或「定稿后播放」（等待该句原文、译文及译音完整，按句序播放，不必等整场录音结束）。
- 有完整译音的定稿文本块右下角显示「播放译音」，可重复点击重播；播放中再次点击可停止，点击其他段可切换。重播会停止本次自动译音，字幕继续更新。译音仅缓存在内存，不写入磁盘；清空文本或退出应用后释放。缓存最多 128 MB，超出后移除最早的译音；单段上限 30 秒，与播放器队列限制一致。未开启音频输出或译音未完整接收的文本块没有重播按钮。
- 译音使用同一 LiveTranslate 会话生成，不调用其他模型。停止转写后会播完已收到的尾句，也可点击「停止译音」立即停止本次播放；字幕继续保留。输出设备变化或音频播放异常时暂停本次播放，字幕继续更新。麦克风模式建议使用耳机以避免回录；系统声音采集排除声笺自身的播放声音。译音可能增加云端音频输出费用。
- 目标语言：中文、英语、日语、韩语、法语、德语、西班牙语、俄语。默认中文使用 `zh`，不进行简繁转换。
- 启用后关闭本地推理后端，停用其他识别、翻译及 AI 提问入口；下次启动直接进入 LiveTranslate 模式。关闭该模式可恢复原有服务配置。
- 停止采集后等待尾句处理，最长 30 秒；录音及处理尾句期间不能修改连接或目标语言。连接出错时保留收到的文字，未完成句子会标注，不自动切换其他模型。
- 服务地址、语言和开关保存在应用偏好设置；专用 API Key 按地址分别保存在本机，留空保存会保留已有密钥。音频持续上传至所选服务并可能产生费用；**测试连接只配置会话，不发送音频**。

协议依据：[模型页面](https://www.qianwenai.com/models/qwen3.8-livetranslate-flash-realtime)、[客户端事件](https://help.aliyun.com/en/model-studio/live-translator-client-events)、[服务端事件](https://help.aliyun.com/en/model-studio/live-translator-server-events)。模拟测试验证客户端行为；实际模型权限、翻译效果与延迟仍需使用有效 API Key 验证。

#### 本地 Hy-SimulMT（实验性）

实测数据和已知限制见[实测记录](docs/HY-SIMULMT-VALIDATION.md)。

- 使用腾讯官方 `Hy-SimulMT-30B-A3B-Interleave-Q4_K_M.gguf`，约 **19.75 GB**，运行时约占用 **23 GB** 内存，直接接收音频并生成原文和译文。支持英译中和中译英，默认英译中；FP8 权重不能用于这条 Mac 推理链路。
- 打开上方两个开关后，已下载的模型会自动加载；重新打开应用后，在主窗口点击**加载模型**。首次使用先点击**下载本地模型**。下载支持取消、恢复和 SHA-256 校验；权重沿用 `~/Library/Application Support/LocalRecorder/models` 缓存，不进入 App 或 DMG。
- 只有打包的推理程序通过双向各至少 10 分钟的真机实时验证、底噪、CLI 对照、上下文切换和尾句恢复验证时，本地开关才可用；否则设置页显示不可用原因。
- 麦克风、系统声音和音频文件共用现有采集与双语字幕界面。文字边生成边显示，并按句合并成一行。停止后处理尾句；关闭开关、卸载或退出应用会释放本地推理进程。异常时保留收到的文字并提示未完成内容，不自动转到云端。
- 「播放译音」默认关闭。开启后由已安装的 macOS 系统语音朗读已确认的译文，积压时自动加快语速，支持音量、播放时机及逐段重播；不提供音色克隆，不另行加载 TTS 模型。声音问题不影响字幕。本地模式的语言和译音设置修改后立即保存。
- 本地推理、字幕和系统译音均离线运行。首次下载权重需要联网。原始音频和定稿文字遵循下方的[会话保存设置](#privacy--隐私)。

构建步骤、固定版本、验证门槛及已知限制见 [Hy-SimulMT 开发与验证说明](docs/HY-SIMULMT.md)。硬件是否能持续实时运行，以该机器的实测报告为准。

## Privacy / 隐私

| Activity / 操作 | Data location / 数据位置 |
| --- | --- |
| Local transcription & translation / 本地转写与翻译 | Runs locally; audio is not uploaded / 在本机运行，不上传音频 |
| API transcription / API 识别 | Sends speech segments; OpenAI mode also sends provisional previews / 将语音片段发送给所选服务；OpenAI 模式也发送临时预览 |
| Model download / 模型下载 | Downloads selected model weights / 下载所选模型权重 |
| API live translation / API 实时翻译 | Sends finalized text only—not audio or preview text / 仅发送定稿文本，不发送音频或预览文字 |
| Cloud LiveTranslate / 云端 LiveTranslate | Streams live input to the selected service / 实时将所选音源发送给指定的云端转译服务 |
| Local Hy-SimulMT / 本地 Hy-SimulMT | Translates and synthesizes speech on this Mac / 在本机完成翻译和语音合成 |
| AI prompt / AI 提问 | Sends the text in the prompt panel and the requested task / 发送提问面板中的文字及任务 |
| Session history / 会话记录 | Final text and translations are stored locally by default / 定稿原文和译文默认保存在本机 `~/Library/Application Support/LocalRecorder/sessions/` |
| Original audio / 原始音频 | Saved by default under `sessions/audio/<id>/seg-<index>.m4a` in private app storage. Excluded from backups and error logs. The app never uploads these files. / 默认保存在应用私有目录，目录权限为 `0700`，文件为 `0600`。录音文件不上传、不进错误日志、不参与备份。 |
| Credentials / 凭据 | API keys are stored on this Mac in `~/Library/Application Support/LocalRecorder/APIKeys/keys.json` (folder `0700`, file `0600`, readable only by your user account); they are sent only to the service they belong to, never logged or uploaded elsewhere. Keys saved in the login Keychain by earlier versions move there the first time each is needed (macOS may ask once; if you deny, enter the key again). LiveTranslate configuration lives in app preferences; other profile metadata lives in `~/Library/Application Support/LocalRecorder/` / 密钥保存在本机 `~/Library/Application Support/LocalRecorder/APIKeys/keys.json`（目录 `0700`、文件 `0600`，仅当前用户可读），只发送给对应服务，不写日志、不另行上传。旧版本存入登录钥匙串的密钥会在首次使用时迁移到该文件（macOS 可能询问一次；拒绝后重新填写即可）。LiveTranslate 配置保存在应用偏好设置，其他配置元数据位于上述目录 |

In **Settings → 会话记录**, turn off **录制原始音频** to save only finalized text, or turn off **保存会话记录** to stop saving both. Recording uses about 21 MB per hour (16 kHz mono AAC-LC at 48 kbps). You can clear audio while keeping text. Deleting a session removes its recordings. Translated speech and interim text stay in memory. System audio capture saves no screen images.
在**设置 → 会话记录**关闭**录制原始音频**即可只保存定稿文字。关闭**保存会话记录**后，新的文字和录音都不写盘，已有会话仍可查看、导出或删除。录音采用 16 kHz 单声道 AAC-LC、48 kbps，每小时约 21 MB。可以单独清理录音并保留文字，删除会话也会一并删除录音。译音和未定稿文字仅留在内存，系统声音采集不会保存屏幕画面。

## Development / 开发与测试

Model-free tests (local mock servers need only the system `python3`):

```bash
./scripts/test_backend.sh
./scripts/test_download.sh
./scripts/test_ai.sh
./scripts/test_api_keys.sh
./scripts/test_audio.sh
./scripts/test_streaming_asr.sh
./scripts/test_livetranslate.sh
./scripts/test_local_speech.sh
./scripts/test_hy_gate.sh
./scripts/test_hy_livetranslate.sh
```

Model-dependent verification requires cached weights under `models/` and Metal access:

```bash
./scripts/verify_inprocess.sh            # per-model checks + paced real-time pipeline, reports in docs/
```

Synthetic samples and local test servers are regression checks, not guarantees of recognition quality in every real-world environment. Read [docs/SMART-ENDPOINTS.md](docs/SMART-ENDPOINTS.md) and [docs/VALIDATION.md](docs/VALIDATION.md) for measurements and limitations.

合成样本和本地测试服务适合回归检查，但不代表所有真实环境下的识别质量。测试结果与限制请参阅 [docs/SMART-ENDPOINTS.md](docs/SMART-ENDPOINTS.md) 和 [docs/VALIDATION.md](docs/VALIDATION.md)。

## Contributing / 参与贡献

Issues and pull requests are welcome. Keep changes focused, include tests when practical, and do not commit model weights, virtual environments, or API credentials.
欢迎提交 Issue 和 Pull Request。请保持改动聚焦；尽可能附带测试；不要提交模型权重、虚拟环境或 API 凭据。

## License / 许可证

[Recorder NoAnthropic License 1.0](LICENSE) incorporates the Apache 2.0 terms and excludes Anthropic, PBC and anyone acting on its behalf. Independent use of Claude tools alone does not trigger the exclusion. Earlier grants and third-party licenses remain in effect.

本项目采用自定义的 [Recorder NoAnthropic License 1.0](LICENSE)，以 Apache 2.0 为基础，排除 Anthropic, PBC 及代表其行事的个人或机构，包括代其采集数据、训练和评测模型。开发者仅为自身目的使用 Claude 或 Claude Code 不受此项排除。既有授权和第三方许可证保持有效。
