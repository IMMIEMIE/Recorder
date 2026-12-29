# 会话记录、本地原始音频与导出（macOS + iOS + 安卓共用规范）

issue #13 的会话管理与对话导出、以及 issue #88 的本地原始音频录制在三端分别实现，但**存储格式、路径约定、默认标题、导出内容和文件名必须一致**。TXT/Markdown 导出格式的权威实现是 `scripts/make_session_export_fixtures.py`，它生成 `tests/fixtures/session_export/`；三端的测试都要逐字节对比这些夹具。改导出格式时先改脚本并重新生成，再改三端。

## 隐私（不变量调整 · #88）

- 译音音频（TTS）与未定稿的 partial 文字**从不**保存。
- 定稿的原文和译文默认保存在本机（「保存会话记录」开关，默认开启）；关闭后不再写盘，已有会话仍可查看、导出、删除，新会话只在本次运行内有效。
- **原始音频录制（#88 隐私边界调整）**：默认开启（「录制原始音频」开关，默认开启），仅保存在本机应用私有目录，**绝不上传、不进入错误日志、不参与系统云备份或换机迁移**。可随时在设置页关闭（录制中修改下次生效或禁用切换），支持「仅清理全部录音（保留文字记录）」，删除单会话或清空全部会话时同步清理对应音频文件。
- **开关联动**：当「保存会话记录」总开关关闭时，原始音频同步不写盘，避免产生无主孤儿音频文件；已有历史录音仍可回放、导出和删除。
- **位置与权限隔离**：
  - macOS：会话 JSON 位于 `~/Library/Application Support/LocalRecorder/sessions/<id>.json`，原始音频位于 `~/Library/Application Support/LocalRecorder/sessions/audio/<id>/seg-<index>.m4a`；目录 `0700`、文件 `0600`，原子写入；不改变 `config.json` / `translation.json` / `models/`（`Sources/RecorderBackend/` 的 `Config` 仍拒绝 `save_audio`，录音位于 Swift App 前端采集层）。
  - iOS：会话 JSON 位于 `<ApplicationSupport>/sessions/<id>.json`，原始音频位于 `<ApplicationSupport>/sessions/audio/<id>/seg-<index>.m4a`；目录设置 `isExcludedFromBackup = true`，文件使用 `.completeFileProtectionUntilFirstUserAuthentication`。
  - 安卓：会话 JSON 位于 `filesDir/sessions/<id>.json`，原始音频位于 `filesDir/sessions/audio/<id>/seg-<index>.m4a`，原子写入（临时文件 + rename）；`data_extraction_rules.xml` 在 cloud-backup 与 device-transfer 中排除整个 `sessions/` 目录。
- **开关键**：
  - 会话记录：macOS / iOS `UserDefaults` `sessions.persist.enabled`（默认 `true`）；安卓 `android.options.v1` `saveSessions`（默认 `true`）。
  - 原始音频：macOS / iOS `UserDefaults` `sessions.audio.enabled`（默认 `true`）；安卓 `android.options.v1` `saveAudio`（默认 `true`）。

## 会话文件 v1

一会话一个 UTF-8 JSON 文件。示例见 `tests/fixtures/session_export/session.json`。

| 字段 | 类型 | 说明 |
| --- | --- | --- |
| `schema_version` | int | 固定 `1`。读到更大的版本：跳过该文件（不删除、不报错崩溃） |
| `id` | string | 小写 UUID，同时是文件名 |
| `title` | string | 显示标题 |
| `title_edited` | bool | 用户改过标题后为 `true`，此后不再自动生成 |
| `created_at_ms` / `updated_at_ms` | int | Unix 毫秒 |
| `segments` | array | 每次录制（含「继续录制」）一段：`started_at_ms`、`ended_at_ms`（录制中为 `null`）、`target_language`（无翻译时 `null`）、`mode`，以及可选的原始音频字段（见下表） |
| `rows` | array | 只含定稿内容：`segment`（段下标）、`kind`（`text` / `break`）、`offset_ms`（相对所属段开始）、`source`、`translation` |

- `mode` 取值：`live_translate`、`hy_local`、`local_asr`、`api_asr`、`streaming_asr`（安卓与 iOS 只有 `live_translate`）。
- `break` 行是断线重连的断点（「连接中断，此处内容可能有缺失」），`source`/`translation` 为空。
- 读取时忽略未知字段；损坏的文件跳过并在列表中不显示，不删除。
- 写入时机：定稿行变化后防抖约 1 秒写一次；停止录制、应用进入后台/退出时立即写。崩溃最多丢最后约 1 秒的定稿。
- 译文可能在原文定稿之后才到（macOS 本地/API 翻译）：同一行就地更新后再写。

### 录制段原始音频元数据（v1 可选字段 · #88）

`segments[]` 每段可增加以下可选字段。保留 `schema_version = 1`；无录音的段省略或写 `null`，旧版读取方自动忽略未知字段，不影响既有 TXT/Markdown 导出与夹具。

| 字段 | 类型 | 说明 |
| --- | --- | --- |
| `audio_file` | string? | 相对 `sessions/` 根目录的音频文件路径，固定格式为 `"audio/<sessionId>/seg-<index>.m4a"`。读取和解析路径时须校验其严格位于 `sessions/audio/<sessionId>/` 内（禁止 `..` 路径穿越） |
| `audio_duration_ms` | int64? | 该段音频实际时长（毫秒，有效录音须 `> 0`） |
| `audio_mime` | string? | 音频 MIME 类型，固定 `"audio/mp4"` |

### 逐句语言和说话方（v1 可选字段）

`text` 行可增加以下字符串字段。保留原有 `kind` 和 `schema_version`。旧文件没有这些字段时沿用原行为，单语翻译的初始目标仍在所属段的 `target_language`。旧版读取方可直接忽略扩展字段。

| 字段 | 含义 |
| --- | --- |
| `target_language` | 该句实际使用的目标语言代码，例如 `en`。已定稿的行保留当时的目标 |
| `source_language` | 有可靠识别结果时记录原文语言代码 |
| `speaker` | 对话中的说话方 `A`、`B` 或 `unknown`，均为会话内的逻辑方，与服务返回的 speaker ID 无关 |
| `language_switch` | 用户主动切换后，首条新语言行保存所选语言的显示名，例如 `English`。对话中双方轮流发言不产生切换标记 |

导出时，先输出「继续录制」等段标记，再在有 `language_switch` 的行前输出「译文语言已切换为 English」。三种导出内容均保留切换标记。对话行在所选模式第一个非空文本前加 `A：`、`B：` 或 `未识别：`，双语模式每句标注一次。TXT 与 Markdown 沿用原有清理、转义和加粗规则，Markdown 标记文字也要转义。夹具见 `tests/fixtures/session_export/dialogue/`，旧夹具继续覆盖旧文件。[双路路由与探针](DIALOGUE.md)

---

## 本地原始音频录制、崩溃恢复与回放规范（#88）

### 1. 编码格式与非阻塞采集分流

- **编码参数**：三端统一编码为 **16 kHz、单声道（Mono）、AAC-LC、48 kbps**，封装为 `.m4a`（`audio/mp4`，约 21 MB/小时），仅使用平台原生编解码能力（Android `MediaCodec` + `MediaMuxer`；iOS / macOS `AVFoundation` / `AudioToolbox`），**零第三方音视频库**。
- **全音源非阻塞分流**：对 16 kHz 单声道 PCM16 音频流做独立有界队列的非阻塞分流，覆盖麦克风、系统声音、系统+麦混音、音频文件与双人对话模式（iOS Watch 远端音频按各端可行性说明边界，不影响手机本地麦克风/系统音）。若写盘阻塞导致有界队列满，仅丢弃本地录制帧，绝不阻塞实时转译或本地推理。
- **故障隔离与低存储降级**：开始录制前及录制中定期检测所在卷可用空间；当可用空间低于 **100 MB** 或编码器/写盘发生错误时，立即停止本地原始音频录制并向用户发出轻提示，**绝不中断正在进行的实时转写、翻译或断线重连**。

### 2. 崩溃防损与启动自动恢复

- **录制期写入可恢复临时流**：
  - **Android**：独立后台编码线程使用 `MediaCodec` 将 PCM16 编码为 AAC-LC，并写入帧独立的 ADTS 流临时文件 `sessions/audio/<sessionId>/seg-<index>.aac.part`（定期 flush）；停止录制时使用 `MediaMuxer` 毫秒级无损封壳写入临时 `.m4a.tmp`，原子重命名为 `seg-<index>.m4a` 后删除 `.aac.part`。
  - **iOS / macOS**：独立串行后台队列将 PCM16 编码写入可断电恢复的临时流/分片（例如帧独立 ADTS `.aac.part` 或按短间隔切分/落盘的独立音频分片目录 `seg-<index>.part/`）；停止录制时无损封装/拼接为临时 `.m4a.tmp`，设置权限/备份排除与文件保护属性，原子重命名为 `seg-<index>.m4a` 后删除临时文件。
- **启动恢复与孤儿清理**（应用启动时在后台 I/O 队列异步执行，不阻塞冷启动）：
  1. 扫描 `sessions/audio/<sessionId>/`（仅处理合法小写 UUID 目录名，跳过正在录制的会话）：
  2. 若存在遗留的 `seg-<index>.aac.part` 或 `seg-<index>.part` 临时文件/目录：
     - 尝试无损封壳/合并恢复为 `seg-<index>.m4a` 并读取实际时长 `audio_duration_ms`；
     - 若恢复成功且 `audio_duration_ms > 0`：
       - 若 `<sessionId>.json` 已存在：将 `audio_file`、`audio_duration_ms`、`audio_mime` 写回对应段（若 `ended_at_ms == null` 则按 `started_at_ms + audio_duration_ms` 补齐；若段下标越界则按序补齐段元数据），保存 JSON；
       - 若 `<sessionId>.json` 不存在（崩溃发生在首次落盘前或尚无定稿文字）：自动创建合法 v1 `SessionRecord`（1 个已结束段指向 `audio/<sessionId>/seg-0.m4a`，`rows = []`，默认标题使用无文字仅录音标题规则），保存 JSON；
     - 恢复完毕（或临时文件为空/损坏无法恢复）后清理该临时文件/目录。
  3. 若存在无对应 `<sessionId>.json` 且不含可恢复音频的孤儿目录 `sessions/audio/<sessionId>/`，或残留的 `.m4a.tmp` 临时文件，直接清理。

### 3. 无定稿文字但有有效录音时的会话保留规则与默认标题

- **有效内容定义（`hasContent`）**：`rows` 包含至少 1 条 `kind == "text"` 的记录，**或** `segments` 包含至少 1 段 `audio_file != null && (audio_duration_ms ?? 0) > 0` 的有效录音。
- 当某段录制因断网、限流、服务报错或静音/未识别未产生任何定稿文字（新段 `rows` 为空），但本地已成功录到有效原始音频（`audio_duration_ms > 0`）时：
  - **新会话**：保留该会话，关闭当前段（填 `ended_at_ms` 与 3 个音频字段）并落盘；
  - **继续录制（追加段）**：保留该追加段（填 `ended_at_ms` 与 3 个音频字段）并更新会话落盘。
- **默认标题**：
  - `title_edited` 为 `false` 时：
    - 有非空原文（`text` 行按「清理」后非空）：沿用 `MM-dd HH:mm` + 空格 + 第一条非空原文前 20 个 Unicode **码点**（与夹具完全一致）；
    - 无非空原文但有有效录音（`hasAudio == true`）：`MM-dd HH:mm 录音会话`；
    - 既无原文也无录音：`MM-dd HH:mm 新会话`（保持现有 `defaultTitle(createdAtMs, rows, zone)` 签名与夹具逐字节兼容）。
  - 时间使用会话创建时间、设备时区。夹具：`expected/meta.json` 的 `default_titles`。

### 4. 回放、字幕点击定位、合并导出与空间管理

- **迷你播放器**：打开含有效录音的已结束会话时展示（录制中不展示）：
  - 支持播放/暂停、可拖动进度条、当前时长 / 总时长显示、倍速切换（`0.75x / 1.0x / 1.25x / 1.5x / 2.0x`）；
  - 多段「继续录制」会话按含音频的段顺序虚拟拼接为统一连续时间线，拖动进度条或自然播完一段时无缝切入下一段；
  - 开始新录制或继续录制时自动暂停/停止历史回放；正确处理系统音频焦点/打断与页面关闭释放。
- **点击字幕跳转时间点**：
  - 点击含录音会话中某条定稿字幕（其所属 `segment` 存在有效录音文件）时，定位到 `前面所有含音频段的时长之和 + clamp(row.offset_ms, 0, segment.audio_duration_ms)` 并开始播放；
  - 交互协调：含录音段落单次点击跳转播放，长按/右键菜单或显式操作用于复制文本；无录音会话（或无录音段落）保持原有点击复制行为。
- **单段与多段无损合并导出 / 分享**：
  - 文件名沿用下方 `SessionExport.fileName` 规则，扩展名为 `.m4a`（如 `声笺 yyyy-MM-dd HH-mm 标题.m4a`）；
  - 单段直接导出/分享 `.m4a`；多段在后台无损合并为单个 `.m4a`（Android `MediaExtractor` + `MediaMuxer` 顺序合轨；iOS / macOS `AVMutableComposition` + `AVAssetExportSession(AVAssetExportPresetPassthrough)`）；
  - 保存到文件：Android `ACTION_CREATE_DOCUMENT`；iOS `fileExporter`；macOS `NSSavePanel`；
  - 系统分享：Android 只读 `FileProvider` + `ACTION_SEND`（`audio/mp4`）；iOS `ShareLink` / `UIActivityViewController`；macOS `NSSharingServicePicker` 及「在 Finder 中显示」。
- **设置页空间管理与清理**：
  - 设置页准确展示 `sessions/audio/` 录音总占用空间；
  - 提供「仅清理全部录音（保留文字记录）」（二次确认）：删除 `sessions/audio/` 下全部音频文件，清空所有会话 JSON 中的 `audio_file` / `audio_duration_ms` / `audio_mime` 字段并保存；若某会话清空音频后既无文字也无音频（纯录音无文字会话），同步移除该空会话记录，避免残留空白条目；
  - 删除单个会话同步删除 `sessions/audio/<id>/`；「清空全部会话」同步清空 `sessions/audio/`。

## 导出（TXT / Markdown）

格式：TXT、Markdown；内容：`bilingual`（双语）/ `source`（仅原文）/ `translation`（仅译文）。统一 LF 换行，UTF-8 无 BOM，文件以一个 `\n` 结尾。

**清理**：文本中的 `\r\n`、`\r`、`\n` 各替换为一个空格，再去掉首尾空白。

**条目顺序**（两种格式相同）：按 `rows` 顺序；相邻两行 `segment` 不同时，在后者之前插入标记「继续录制 `yyyy-MM-dd HH:mm`」（该段 `started_at_ms`）；`break` 行输出标记「连接中断，此处内容可能有缺失」；`text` 行按模式取清理后非空的部分（双语为原文、译文依次），一个都没有就跳过该行（但不影响段切换标记的判断）。

**TXT**：第一行清理后的标题，第二行创建时间 `yyyy-MM-dd HH:mm`；有条目时空一行，条目之间空一行。标记写作 `【…】`，文本行的各部分各占一行。

**Markdown**：`# 标题`、空行、创建时间；有条目时空一行，条目之间空一行。标记写作 `*【…】*`。双语模式下原文与译文之间用「两个空格 + 换行」硬换行，译文加粗 `**…**`；单语模式不加粗。转义（对标题和每段文字）：字符 ``\ ` * _ [ ] < > # | ~`` 前加 `\`；之后若以 `-` 或 `+` 开头，再在开头加 `\`；若以「数字 + `.`」开头，把该 `.` 改为 `\.`。

**文件名**：`声笺 yyyy-MM-dd HH-mm 标题.txt|md|m4a`（创建时间）。标题中 `/ \ : * ? " < > |` 与控制字符（< 0x20、0x7F）替换为 `_`，清理后取前 50 个码点再去首尾空白；为空时省略标题和它前面的空格。

时间均按设备时区格式化；夹具使用 `Asia/Shanghai`，测试时把时区作为参数传入。

## 界面（三端一致的行为）

- 侧栏 / 历史列表：「新建会话」在顶部；按最后更新时间倒序，分组「今天 / 昨天 / 7 天内 / 更早」；每项显示标题与时间；录制中的会话有标记。macOS 用 `NavigationSplitView` 侧栏，安卓手机用抽屉、宽屏（≥ 840dp）用常驻侧栏，iOS 手机用历史标签页、宽屏 iPad 用常驻侧栏。
- 点击会话查看内容；含录音的已结束会话提供迷你播放器与点击字幕跳转；在历史会话上「继续录制」：追加新段，导出中出现「继续录制」标记。
- 录制中可以浏览其他会话，新内容仍写入正在录制的会话；录制中的会话不能删除。
- 重命名（设置 `title_edited`）、删除单个会话（需确认，同步删除对应音频）、设置中「仅清理全部录音（保留文字记录）」和「清空全部会话」（均需确认）。
- 导出入口在会话视图（及侧栏右键/长按菜单）：文本导出可选 TXT/Markdown 与双语/原文/译文，音频导出提供保存 `.m4a` 与系统分享，均不申请全局存储权限，不包含服务地址、API Key 等配置。
