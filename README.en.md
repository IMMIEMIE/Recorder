# Sonoleaf

[简体中文](README.md) | **English**

> Local-first, real-time speech transcription and translation for Apple Silicon Macs. Chinese name: **声笺** (*Shēngjiān*, "a leaf of notepaper for the voice").

![A microphone feeding a waveform into multilingual transcripts and subtitles](assets/readme/hero.png)

[![Platform](https://img.shields.io/badge/platform-macOS%2014%2B-000000?logo=apple)](https://www.apple.com/macos/)
[![Architecture](https://img.shields.io/badge/architecture-Apple%20Silicon-555555)](#requirements)
[![License](https://img.shields.io/badge/license-Apache--2.0-blue.svg)](LICENSE)

> **About the name.** Sonoleaf is the product's English name. The app's English interface still shows the earlier transliteration "Shengjian". Build artifacts (`dist/声笺.app`, `Shengjian-*` Windows packages) and data folders (`~/Library/Application Support/LocalRecorder`) also keep their current names, so existing installs keep working.

## What it does

**Sonoleaf** turns microphone, audio-file, or system-audio input into near-real-time text on your Mac. Recognition can use local MLX models, an OpenAI-compatible audio transcription API, or a streaming WebSocket ASR service (Qwen-Audio ASR Flash Streaming). The app can also show a floating subtitle window and translate completed sentences with either a local model or an API.

Local transcription does not upload audio. Cloud LiveTranslate streams audio to the selected service. The experimental local Hy-SimulMT mode runs offline once its model is downloaded and its runtime has passed validation. API transcription sends speech segments to the selected service. Model downloads, optional AI prompts, and optional API translation also require network access; see [Privacy](#privacy) for the exact boundary.

This document covers the macOS app. Other platforms:

- **Android**: cloud live translation, session history and export only; see [android/README.md](android/README.md) (Chinese).
- **Windows**: a separate C#/.NET port in `windows/`, currently a preview; see [Windows (preview)](#windows-preview) below.

## Highlights

- **Three audio sources** — microphone, audio file (WAV, AIFF, M4A, MP3, and other system-decodable formats), or system audio.
- **Local, near-real-time transcription** — Qwen3-ASR 1.7B by default; Whisper Large v3 Turbo is also available.
- **API transcription** — OpenAI-compatible audio transcription or streaming WebSocket ASR (text appears while you speak), with configurable address, model ID, and API key.
- **Smart endpointing** — reuses previews and conservatively detects sentence endings to reduce duplicate inference and awkward cutoffs.
- **Live translation** — local Qwen3/Hunyuan models or saved OpenAI-compatible API profiles, with nine target languages.
- **Subtitle and workflow tools** — always-on-top subtitles, text copy/export, menu-bar controls, and configurable shortcuts.

## Requirements

| Requirement | Details |
| --- | --- |
| Hardware | Apple Silicon Mac |
| Operating system | macOS 14 Sonoma or later |
| Build tools | Xcode with the Metal Toolchain component (`xcodebuild -downloadComponent MetalToolchain`) |
| Disk & network | Model weights are downloaded separately; the default ASR model is about 4.08 GB |

> The app is currently locally signed and not notarized, so macOS may require manual approval on first launch.

## Quick start

### Build from source

```bash
git clone https://github.com/IMMIEMIE/Recorder.git
cd Recorder
./scripts/build.sh
open "dist/声笺.app"
```

`build.sh` builds the Swift app (ordinary local models run in-process through [mlx-swift](https://github.com/ml-explore/mlx-swift); dependencies are pinned in `Package.resolved`), compiles the MLX Metal kernels, and produces `dist/声笺.app`. A Hy-SimulMT helper is bundled separately when its real-model validation report matches the executable. Running the app needs no Python environment. To make a DMG as well:

```bash
./scripts/package.sh
```

### First transcription

1. In **Settings → Transcription**, choose a local ASR model and select **Download Model**, or choose **API Service** and enter its base URL, audio transcription model ID, and API key before selecting **Connect / Switch**.
2. Choose microphone, audio file, or system audio in the main window.
3. Click **Start Transcription** and grant the requested macOS permission.
4. Stop to process the final phrase; then copy or export the transcript.

Both apps follow the system language by default. To choose Simplified Chinese, Traditional Chinese, English, Japanese, Korean, Spanish, French, German, or Tamil, open **Settings → Transcription → Interface language** on macOS or **Settings → Interface language** on Android. On Android 13 and later, you can also use the system's app language settings.

Each recording belongs to a session in the sidebar (Today / Yesterday / Last 7 Days / Earlier). Select a past session to read it, then **Resume Recording** to append to it; rename, export, or delete sessions from the right-click menu. Export writes TXT or Markdown with both languages, source only, or translation only.

The default shortcut is `Control + Option + Space`. Open caption mode from the toolbar or menu bar. Subtitles show only the latest lines (YouTube-style bars or shadowed text); drag them or use the arrow keys (Shift: faster, Option: finer) while they are focused, and right-click for size, lines, background, and translation. In the main window, new text no longer pulls you down while you read earlier lines; use **Jump to Latest** (⌘↓) to jump back and follow again.

## Models and translation

### Speech recognition

| Preset | Model ID | Approx. download |
| --- | --- | --- |
| Qwen3-ASR 1.7B (default) | `mlx-community/Qwen3-ASR-1.7B-bf16` | 4.08 GB |
| Whisper Large v3 Turbo | `mlx-community/whisper-large-v3-turbo` | 1.61 GB |

Custom MLX-compatible Qwen3-ASR or Whisper IDs and local model directories are supported. Arbitrary Hugging Face models and raw PyTorch/Transformers checkpoints are not directly supported.

For API recognition, enter a base URL such as `https://api.example.com/v1` and a model that supports `POST /audio/transcriptions`. The app sends WAV speech segments, including provisional previews, to that service; preview requests can increase usage and fees. API recognition requires a connection and does not download model weights.

#### Streaming ASR over WebSocket

In **Settings → Transcription**, choose **API Service → API Type → WebSocket** and enter an API key from the Qianwen AI platform (qianwenai.com). The model is fixed to `qwen-audio-3.0-asr-flash-streaming` and the endpoint to `wss://maas.qianwenaiapi.com/api-ws/v1/inference`; neither can be changed.

Click **Save / Enable**. You can use **Test Connection** first to confirm the key and model access, then start transcribing from the main window. If LiveTranslate mode is on, turn it off on the LiveTranslate page first. Test Connection only starts a recognition task; it does not capture or send audio.

While recording, audio is sent continuously in frames of about 100 ms, and text in progress appears live. When the service detects a pause it finalizes the sentence, which then goes through sentence translation as usual. Adjust the pause length with **Pause before finalizing** in the transcription settings (the service's `max_sentence_silence`); the language setting is passed as a recognition hint. All recorded audio is uploaded and billed by duration (listed at ¥0.00033 per second on the model page). The key is used only by the app's native client; it is never passed to the local inference backend or written to the configuration file. Other addresses or models saved by earlier versions (such as the Qwen realtime endpoint `…/api-ws/v1/realtime`) are rewritten to the fixed values above, keeping the saved key. Alibaba Cloud Model Studio (Bailian) keys do not work with this endpoint.

Protocol references (Chinese): [model page](https://www.qianwenai.com/models/qwen-audio-3.0-asr-flash-streaming), [WebSocket guide](https://help.aliyun.com/zh/model-studio/fun-asr-realtime-websocket-api), [client events](https://help.aliyun.com/zh/model-studio/fun-asr-client-events), [server events](https://help.aliyun.com/zh/model-studio/fun-asr-server-events).

### Sentence translation

Translation runs only after a segment is finalized, never on provisional preview text. Choose **Local Model** or **API Service** in **Settings → Translation**.

| Local preset | Model ID | Approx. download |
| --- | --- | --- |
| Qwen3 4B Instruct (default) | `mlx-community/Qwen3-4B-Instruct-2507-4bit` | 2.26 GB |
| Hunyuan-MT 7B | `mlx-community/Hunyuan-MT-7B-4bit` | 4.22 GB |

Targets are Simplified Chinese, Traditional Chinese, English, Japanese, Korean, French, German, Spanish, and Russian. API translation sends only finalized text to the saved service; fees are determined by that provider.

### LiveTranslate (standalone live translation)

The **Use LiveTranslate for Transcription and Translation** switch at the top turns this mode on. The **Use Local Hy-SimulMT Model** switch below it selects the local model; when it is off, a cloud service is used. After an upgrade the previous local or cloud choice is restored, and each keeps its own settings.

#### Cloud services

In **Settings → LiveTranslate**, turn off the local-model switch, enter the service's API key, choose a target language, click **Save** and **Test Connection**, then turn on the main switch. Go back to the main window, choose an audio source, and start transcribing; no recognition or translation model needs to be downloaded.

- Four cloud services are built in: Qwen LiveTranslate, Gemini Live, Seed-LiveInterpret 2.0, and the low-latency Soniox tier (finals in about 0.3 s; captions only, no translated speech). Each service card shows its tier, latency, suitable networks, and whether it can speak translations, with **View Setup Guide** and **Copy Prompt for AI** (generated in the interface language, never containing your key). Sign-up steps, required fields, and protocol notes for each service are in [docs/PROVIDERS.md](docs/PROVIDERS.md).
- The Qwen preset model is `qwen3.8-livetranslate-flash-realtime` and the default address is `wss://maas.qianwenaiapi.com/api-ws/v1/realtime`. You can also enter your account's workspace WSS address, for example `wss://{WorkspaceId}.cn-beijing.maas.aliyuncs.com/api-ws/v1/realtime`; the key must match that address's region and workspace.
- To add a profile, enter a name, WSS address, and model ID. The service must be compatible with Qwen LiveTranslate 3.8. Several models can be saved for the same address and share that address's key. After saving, switch between profiles directly. A draft under test waits for the service to confirm the language, output modes, and audio format.
- **Segmentation** offers silence detection or speaker detection. The default upstream audio is 16 kHz mono PCM16, with a silence threshold of 0.5 and a duration of 1000 ms. Run `PROBE_PROFILE="profile name" PROBE_SESSION=1 scripts/probe_livetranslate.sh` to measure handshake and caption latency with a saved profile. You can also copy the profile to a JSON file and run the same probe with `PROBE_CONFIG=path`.
- Microphone, system audio, and audio files are all supported. Source and translated text appear as they are generated, with floating subtitles, copy, and TXT/Markdown export. Output is text only by default. Turn on **Play Translation** and set the volume in settings; the change applies from the next session and uses the current system output device. **Playback Timing** is either **Play While Speaking** (default; plays as soon as translated speech arrives) or **Play After Finalization** (waits until the sentence's source, translation, and speech are complete, then plays in sentence order, without waiting for the whole recording to end).
- Finalized blocks with complete translated speech show **Play Translation** in the lower-right corner; click it to replay, click again while playing to stop, or click another block to switch. Replaying stops the current automatic playback while captions keep updating. Translated speech is cached in memory only, never on disk, and is released when the text is cleared or the app quits. The cache holds up to 128 MB, evicting the oldest speech first; each block is limited to 30 seconds, matching the player's queue limit. Blocks without audio output enabled or with incomplete speech have no replay button.
- Translated speech comes from the same LiveTranslate session; no other model is called. After you stop, the received final sentence still plays; click **Stop Playback** to stop at once while the captions stay. If the output device changes or playback fails, playback pauses for the session while captions keep updating. Use headphones in microphone mode to avoid re-recording the playback; system-audio capture excludes the app's own playback. Translated speech may add cloud audio-output charges.
- Target languages: Chinese, English, Japanese, Korean, French, German, Spanish, Russian. Chinese uses `zh` by default, with no Simplified/Traditional conversion.
- Turning the mode on shuts down the local inference backend and disables the other recognition, translation, and AI prompt entry points; the next launch starts directly in LiveTranslate mode. Turning it off restores the previous service settings.
- After capture stops, the app waits up to 30 seconds for the final sentence. The connection and target language cannot be changed while recording or finishing. On a connection error, received text is kept and unfinished sentences are marked; the app never switches to another model on its own.
- Service addresses, language, and switches are stored in app preferences. Each address's API key is stored separately on this Mac; saving with an empty key field keeps the existing key. Audio is uploaded continuously to the selected service and may incur charges; **Test Connection only configures the session and sends no audio**.

Protocol references: [model page](https://www.qianwenai.com/models/qwen3.8-livetranslate-flash-realtime) (Chinese), [client events](https://help.aliyun.com/en/model-studio/live-translator-client-events), [server events](https://help.aliyun.com/en/model-studio/live-translator-server-events). Mock tests verify the client's behaviour; model access, translation quality, and latency still need to be checked with a valid API key.

#### Local Hy-SimulMT (experimental)

Measurements and known limitations are in the [validation record](docs/HY-SIMULMT-VALIDATION.md) (Chinese).

- Uses Tencent's official `Hy-SimulMT-30B-A3B-Interleave-Q4_K_M.gguf`, about **19.75 GB** on disk and about **23 GB** of memory while running. It takes audio directly and produces source and translated text. English → Chinese and Chinese → English are supported, English → Chinese by default; FP8 weights cannot be used with this Mac inference path.
- With both switches above turned on, a downloaded model loads automatically; after reopening the app, click **Load Model** in the main window. The first time, click **Download Local Model**. Downloads can be cancelled and resumed and are checked with SHA-256. Weights use the `~/Library/Application Support/LocalRecorder/models` cache and are never put in the app or DMG.
- The local switch is available only when the bundled runtime has passed real-time validation on real hardware (at least 10 minutes in each direction), plus room-tone, CLI comparison, context rollover, and final-sentence recovery checks. Otherwise the settings page shows why it is unavailable.
- Microphone, system audio, and audio files share the existing capture and bilingual caption interface. Text appears as it is generated and is merged into one row per sentence. Stopping processes the final sentence; turning the switch off, unloading, or quitting releases the local inference process. On errors, received text is kept and unfinished content is flagged; the app never falls back to the cloud on its own.
- **Play Translation** is off by default. When on, an installed macOS system voice reads confirmed translations aloud, speeding up as a backlog grows, with volume, playback timing, and per-block replay. There is no voice cloning and no separate TTS model. Audio problems do not affect captions. Language and speech settings in local mode are saved immediately.
- Local inference, captions, and system speech never contact the cloud and never save recordings; finalized text is stored on this Mac as described in [Privacy](#privacy). Downloading the weights the first time requires a connection.

Build steps, pinned versions, the validation gate, and known limitations are in the [Hy-SimulMT development and validation notes](docs/HY-SIMULMT.md) (Chinese). Whether a given machine can keep up in real time is decided by that machine's measured report.

## Privacy

| Activity | Data location |
| --- | --- |
| Local transcription & translation | Runs locally; audio is not uploaded |
| API transcription | Sends speech segments to the selected service; OpenAI mode also sends provisional previews |
| Model download | Downloads the selected model weights |
| API live translation | Sends finalized text only — not audio or preview text |
| Cloud LiveTranslate | Sends the selected audio stream for cloud transcription and translation; does not save recordings |
| Local Hy-SimulMT | Local helper process and system speech synthesis; nothing is uploaded and recordings are not saved |
| AI prompt | Sends the text in the prompt panel and the requested task |
| Session history | Finalized source text and translations are saved per session on this Mac in `~/Library/Application Support/LocalRecorder/sessions/` (on by default; turn off in **Settings → Session History**); never uploaded |
| Credentials | API keys are stored on this Mac in `~/Library/Application Support/LocalRecorder/APIKeys/keys.json` (folder `0700`, file `0600`, readable only by your user account). They are sent only to the service they belong to and are never logged or uploaded elsewhere. Keys saved in the login Keychain by earlier versions move there the first time each is needed (macOS may ask once; if you deny, enter the key again). LiveTranslate configuration lives in app preferences; other profile metadata lives in `~/Library/Application Support/LocalRecorder/` |

The app never saves recordings, translated speech, or text that is still being recognized. Finalized transcripts and translations are kept on this Mac per session unless you turn off **Save Session History**; with it off nothing is written, and earlier sessions can still be read, exported, or deleted. Sessions are never uploaded. System-audio capture uses the macOS screen and system audio recording permission but does not save screen images.

## Windows (preview)

`windows/` holds a separate C#/.NET port; the Swift/macOS sources are independent of it.

- **x64 0.6.1 preview**: Windows 11, CPU or NVIDIA CUDA; local Qwen3-ASR / Whisper, local translation, AI prompts, and Qwen LiveTranslate with translated speech. Models and the CUDA runtime are downloaded separately on first use.
- **x86 0.5.0 compatibility build**: Windows 10 1809 or later, local Whisper on the CPU.

The Windows build is behind macOS and Android: multi-service LiveTranslate, session history, dialogue mode, and more have not been ported, and it is not yet part of the shared release. The plan is in [#74](https://github.com/IMMIEMIE/Recorder/issues/74). Build, usage, and validation details are in [windows/README.md](windows/README.md), and the fix and migration plan is in [windows/FIX-MIGRATION-PLAN.md](windows/FIX-MIGRATION-PLAN.md) (both Chinese).

## Development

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

Synthetic samples and local test servers are regression checks, not guarantees of recognition quality in every real-world environment. See [docs/SMART-ENDPOINTS.md](docs/SMART-ENDPOINTS.md) and [docs/VALIDATION.md](docs/VALIDATION.md) for measurements and limitations.

## Contributing

Issues and pull requests are welcome. Keep changes focused, include tests when practical, and do not commit model weights, virtual environments, or API credentials.

## License

Licensed under the [Apache License 2.0](LICENSE).
