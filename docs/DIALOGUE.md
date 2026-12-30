# 双人对话与录制中切换译文语言（#22 / #86 / #87）

## 当前可运行的部分

macOS 本地翻译和逐句 API 翻译沿用主界面的目标语言菜单。句子开始翻译时绑定目标语言，切换后首条使用新语言的字幕上方显示「译文语言已切换为 English」等提示，保存和导出时保留。Android、iOS 和 macOS 目前均可读写逐行语言、说话方和切换标记。[会话文件和导出规范](SESSIONS.md)

安卓和 iOS 普通模式在录制中支持更改目标语言。双人对话从主界面进入，使用一个麦克风和两个独立的云端会话，提供面对面分屏、语言互换以及按说话方保存和导出。使用方式见[安卓说明](../android/README.md)与[iOS 说明](../ios/README.md)。macOS 当前尚未接入双人对话 UI，但其共享算法模块 `Sources/Recorder/DialogueTurns.swift` 与 `tests/DialogueTests.swift` 与 Android/iOS 严格保持一致。

## Qwen 3.8 能力探针

离线验证使用回环模拟服务、固定 PCM 和 mock 密钥，覆盖两路并发、同一连接上再次更新、语言不匹配、错误、超时、说话人字段和 1007。macOS 用系统语言识别器运行路由测试。

```sh
android/gradlew -p android -PcoreOnly=true :core:test
scripts/test_dialogue.sh
scripts/test_sessions.sh
```

真实服务需另行授权。准备一条公开测试短句的 16 kHz 单声道 PCM16 WAV，在环境中为测试地址设置 `LIVETRANSLATE_API_KEY`。以下命令会建立两条计费连接，两路都发送这条音频。输出含测试句的译文。可通过 `LIVETRANSLATE_ENDPOINT` 指定兼容端点，`PROBE_TARGET`、`PROBE_PEER` 和 `PROBE_NEXT` 可覆盖三个不同的语言代码。

```sh
android/gradlew -p android -q -PcoreOnly=true :core:dialogueProbe --args='/absolute/path/test.wav'
```

默认 A 译为 en，B 译为 zh。两路确认后按实时节奏发送同一份音频，加两秒静音，再在 A 上请求 ja。仅语言和输出方式都匹配才记录 `confirmed`，随后再播一次。报告提供发起切换时 A 已入发送队列的音频毫秒数、每路各自的累计入队时长和服务返回的 `audio_start_ms`、`item_id`、`speaker_id` 和定稿译文。用开始时间与关联 ID 找到切换后的句子，检查 A 的译文实际为日语、B 仍为中文。服务可能确认配置却保持原语言、合并两句或省略字段，应如实记录观察结果。探针只观察自然发生的限流，无自动重试。负载、积压和延迟仍用现有 `scripts/probe_livetranslate.sh`。

## 对话路由和连接接入

- 安卓与 iOS 为两种目标语言各建立一条会话（Lane 0 目标为 `languageA`，Lane 1 目标为 `languageB`），使用同一麦克风的 PCM 和当前服务配置的断句方式。进入模式时一次性提示音频输入约为两倍。两个连接中的 item ID 和 speaker ID 只在各自连接内使用。
- **Seed-LiveInterpret 2.0（`volc-ast`）方向配置**：Android 与 iOS 在双人模式下均按方向构造每路配置 `directed(from, to)`（Lane 0 `from = languageB, to = languageA`；Lane 1 `from = languageA, to = languageB`）。对 `volc-ast` 协议，将 `language` 设为 `to`；若用户已显式配置 `sourceLanguage = "zhen"` 且 `{from, to} == {"zh", "en"}`，保留 `"zhen"`，否则将 `sourceLanguage` 设为 `from`。单向配置与保存的用户设置不被改写。
- 主动切换的接入顺序为合并约 1 秒内的选择、等当前句结束、请求更新，并验证返回的新目标语言。服务拒绝、确认不符或超时才更换连接。主动切换缓冲最多保存最近 **5 秒** PCM。新连接就绪后，`LiveHandoffAudio` 每次最多取 100 ms，按 1.25 倍实时速度追赶。过期的定时器不会累积一次突发补发的额度。接入时须让实时音频排在缓冲之后，沿用传输层积压保护。
- 首次建连和意外断线恢复遵循 #25，只补发最近 **1 秒**。双路可独立重连；普通模式、双路和主动换线共用滚动 60 秒 8 次建连预算。限流等待沿用 20/40/80/160 秒，持续限流结束，识别「60 秒无结果」优先于 1007。

---

## 三端冻结契约：双侧译文呈现与第三方语言处理（#86）

### 1. 实时对话模型字段语义

双人对话模型（Android `SubtitleRow`、iOS `LiveRow`、macOS `DialogueTurn`）统一保留双侧译文，不再在 `speaker == "unknown"` 时丢弃任何一路已生成的译文：

| 字段 | 语义 |
| --- | --- |
| `speaker` | `"A"`、`"B"` 或 `"unknown"`（保持与 Session v1 兼容） |
| `source` | 主原文：归属 `A` 优先取 Lane 0 原文，归属 `B` 优先取 Lane 1 原文，`unknown` 优先取 Lane 0 非空原文、否则 Lane 1 |
| `sourceLanguage` | 可靠识别出的 ISO-639-1 基础语种码（如 `"zh"`、`"en"`、`"ja"`，包括第三方语种码）；无法确定时为 `null`/`nil` |
| `translationA` / `translationADone` | Lane 0 产出的面向 A 面板（`languageA`）译文与完成态（无则 `""`） |
| `translationB` / `translationBDone` | Lane 1 产出的面向 B 面板（`languageB`）译文与完成态（无则 `""`） |
| `translation` / `translationDone` / `targetLanguage` | 主视角单栏译文字段（供历史记录 `SessionRow` 落盘与单栏视图复用）：<br>• `speaker == "A"` → `translationB` / `translationBDone` / `languageB`<br>• `speaker == "B"` → `translationA` / `translationADone` / `languageA`<br>• `speaker == "unknown"` → 以 A（设备持有人）为主视角：若 `translationA` 非空则取 `translationA` / `translationADone` / `languageA`；否则若 `translationB` 非空则取 `translationB` / `translationBDone` / `languageB`；均为空则 `""` / 双方完成态 / `null` |

### 2. 双屏展示与零闪烁规则（Android `DialogueScreen` / iOS `DialogueView`）

- `speaker == seat`（说话方本侧）：保持既有己方原文气泡样式。
- `speaker != seat && speaker != "unknown"`（对方说话）：保持既有对方译文样式（流式态展示译文中样式，定稿后展示主译文字号）。
- `speaker == "unknown"`（含第三方语言与流式未定稿/短句未归属阶段）：
  - **A 面板**取 `translationA`（完成态 `translationADone`），**B 面板**取 `translationB`（完成态 `translationBDone`）；
  - 使用与「对方译文」**完全一致的统一样式**直接展示对应译文，**绝不显示「语种未识别」警示卡片/标签，也不额外标注语种标签**；
  - 若该侧译文为空：
    - 若仍在流式生成且原文非空（或译文尚未完成），平滑展示流式原文或翻译中占位，禁止出现空白气泡或闪烁「语种未识别」；
    - 定稿后该侧译文仍为空（如某路服务未产出译文或纯数字/符号），该侧平滑回退展示 `source`，同样不显示「语种未识别」警示样式。

### 3. 译音（TTS）防串播红线

- 译音释放（Android `DialogueTranscript.shouldPlay`、iOS `DialogueTurns.release(healthy:)`）**严格仅允许**在全部健康在线通道均已 `sourceDone == true` 且完成最终语种判定/融合后，当且仅当 `speaker == "A"`（仅播 Lane 1）或 `speaker == "B"`（仅播 Lane 0）时释放。
- 当 `speaker == "unknown"`（包含高置信度识别出第三方语言如 `en`、`fr` 等）时，**仅展示字幕，绝不自动播报任何一路译音**，并在定稿后永久丢弃该轮缓存的译音片段。

### 4. 历史记录与导出兼容

- 保持 `docs/SESSIONS.md` Session v1 Schema 与 `tests/fixtures/session_export/` 逐字节一致。
- `speaker == "unknown"` 的定稿行落盘为 `SessionRow` 时，记录 `source`、`source_language`、`speaker = "unknown"` 以及主视角 `translation` 与 `target_language`（遵循上表）；既有 TXT/Markdown 导出规则（含 `未识别：` 前缀）保持不变。

---

## 三端冻结契约：中英文混说（Code-Switching）语种判定与双路融合算法（#87）

核心原则：**绝不拆句**，保持整句交由云端实时翻译；本地仅负责高精度说话方路由。Android（Kotlin）、iOS（Swift）与 macOS（Swift）必须严格按以下四步实现，确保三端对同一测试语料产出完全一致的裁决。

### 1. 文本脚本统计与基质语规则（`ScriptProfile` / `scriptLanguage`）

对文本中所有 Unicode 字母（`Character.isLetter` / `CharacterSet.letters`）按脚本分桶统计，同时统计拉丁词数 `latinWords`（连续拉丁字母序列计为 1 个词，避免单个英文长词在字符数上淹没汉字）：

- `han`：CJK 统一表意文字（Java `UnicodeScript.HAN`；Swift `0x3400...0x4DBF`, `0x4E00...0x9FFF`, `0xF900...0xFAFF`, `0x20000...0x2FA1F`）
- `kana`：平假名 + 片假名（Java `HIRAGANA` / `KATAKANA`；Swift `0x3040...0x30FF`, `0x31F0...0x31FF`, `0xFF66...0xFF9D`）
- `hangul`：谚文（Java `HANGUL`；Swift `0xAC00...0xD7AF`, `0x1100...0x11FF`, `0x3130...0x318F`）
- `cyrillic`：西里尔字母（Java `CYRILLIC`；Swift `0x0400...0x04FF`, `0x0500...0x052F`）
- `latin` / `latinWords`：拉丁字母计数与连续拉丁词数（Java `LATIN`；Swift `0x0041...0x024F`, `0x1E00...0x1EFF`）
- `other`：其他字母脚本

定义基质语结构判定：

- `isKanaMatrix`：`kana > 0 && hangul == 0 && cyrillic == 0 && other == 0 && (latinWords == 0 || (han + kana) >= latinWords || kana >= 2)`
- `isHangulMatrix`：`hangul > 0 && kana == 0 && cyrillic == 0 && other == 0 && (latinWords == 0 || (han + hangul) >= latinWords || hangul >= 2)`
- `isCyrillicMatrix`：`cyrillic > 0 && han == 0 && kana == 0 && hangul == 0 && other == 0 && (latinWords == 0 || cyrillic >= latin)`
- `isHanMatrix`：`han > 0 && kana == 0 && hangul == 0 && cyrillic == 0 && other == 0` 且满足以下之一：
  1. `latinWords == 0`（纯汉字）；
  2. `han >= 2 && han.toDouble() / (han + latinWords) >= 0.55`；
  3. `han >= 3 && han.toDouble() / (han + latinWords) >= 0.50`。
- `isLatinMatrix`：`latin > 0 && cyrillic == 0 && other == 0` 且满足：
  1. `han + kana + hangul == 0`（纯拉丁）；或
  2. `latinWords >= 3 && latinWords.toDouble() / (latinWords + han + kana + hangul) >= 0.60`（英文主句夹少量中文/CJK 词反例保护，如 `"I went to 北京 yesterday"` 中 `4 / (4 + 2) = 0.667 >= 0.60`）。

`scriptLanguage(text, languageA, languageB)` 判定规则（同时用于流式预判与 Android pre-API 29 回退）：

1. 无任何字母返回 `null`/`nil`。
2. `isKanaMatrix`：若 `"ja"` 在 `{A, B}` 中则返回 `"ja"`，否则 `null`/`nil`。
3. `isHangulMatrix`：若 `"ko"` 在 `{A, B}` 中则返回 `"ko"`，否则 `null`/`nil`。
4. `isCyrillicMatrix`：若 `"ru"` 在 `{A, B}` 中则返回 `"ru"`，否则 `null`/`nil`。
5. `isHanMatrix`：在 `{A, B}` 中筛选支持汉字的语言集合（`"zh"`、`"ja"`；现代语音转写中 `"ko"` 仅在含谚文时归韩语，纯汉字在 `zh ↔ ko` 中归 `"zh"`，在 `zh ↔ ja` 中因双方均可能使用纯汉字返回 `null`/`nil`）：若恰好匹配 1 个语言则返回该语言，否则 `null`/`nil`。
6. `isLatinMatrix`：在 `{A, B}` 中筛选拉丁语种（`{"en", "fr", "de", "es"}`）：若恰好匹配 1 个语言则返回该语言，否则 `null`/`nil`。
7. 其余情况返回 `null`/`nil`。

标记 `isNonLatinMatrixScript(text, languageA, languageB)`：当 `scriptLanguage` 由规则 2–5（非拉丁基质语）唯一命中时为 `true`（拉丁脚本因无法在脚本层排除第三种拉丁语如法语/西语，故不属于非拉丁独占基质语）。

### 2. 系统语言分类器完整分布提取（含非拉丁基质切片防偏置）

- **提取完整候选分布**：
  - Android API 29+：`TextClassifier.detectLanguage` 遍历 `0 until min(result.localeHypothesisCount, 5)`，输出 `Map<String, Double>`；Android pre-API 29 返回空 `Map`。
  - iOS / macOS：`NLLanguageRecognizer.languageHypotheses(withMaximum: 5)` 输出 `[String: Double]`。
  - 所有语言键统一归一化为小写 ISO-639-1 基础码（取 `"-"` / `"_"` 前首段，如 `zh-Hans` + `zh-Hant` 合并累加为 `zh`，上限 `1.0`）。
- **非拉丁基质切片增补（修复系统分类器受英文词字符数偏置的问题）**：
  - 实测 `NLLanguageRecognizer`（以及部分设备的 `TextClassifier`）在面对含英文名词的中文句（如 `"用 React 写页面"`、`"用 Cursor 和 React 改一下这个 API 的 latency"`）时，会因拉丁字母数量超过汉字数量而只评估拉丁语系，导致 `zh` 概率直接归零。
  - 规则：当 `isHanMatrix || isKanaMatrix || isHangulMatrix` 且 `latinWords > 0` 时，抽取去除拉丁字母后的非拉丁文本切片 `nonLatinSlice` 再送入系统分类器得到 `sliceDist`；若 `sliceDist` 中最高分语言达到 `>= 0.60`，则直接采用 `sliceDist` 作为该句的分类分布（否则保留整句分布）。
  - 注意：对于英文主句夹杂少量中文词（如 `"I went to 北京 yesterday"`），`isHanMatrix == false`，**绝不触发切片**，保留整句高置信度 `en` 分布。

### 3. 双路对齐与联合决策（`resolveTurn` / `align`）

`DialogueTurns.align` 保持 250 ms 对齐窗口与「不抢占下一更近句」原则不变。对同一对齐 Turn（包含可选 `lane0`（目标 `languageA`）与可选 `lane1`（目标 `languageB`）），联合决策按以下严格顺序执行：

- **输入聚合**：
  - 分别取各有效非空 lane 的完整概率分布 `hypotheses`（若调用方仅传入旧版单一 `sourceLanguage: String?`，等价转为 `{lang: 1.0}` 以向后兼容）。
  - 计算 `fusedDist`：对所有含非空分布的 lane 按语种码取均值。
  - 计算各 lane 的 `script0` / `script1` 及 `ScriptProfile`。若两路均非空且 `script0 != nil && script1 != nil && script0 != script1`（硬脚本冲突），置 `scriptVote = nil`；否则 `scriptVote = script0 ?? script1`。
  - 合并非冲突 lane 的 `ScriptProfile`（若仅单路或无脚本冲突，按主要原文分析或合并计数），判断是否命中 `hasPairExclusiveMatrix`（`ja` 在对内且 `isKanaMatrix`，或 `ko` 在对内且 `isHangulMatrix`，或 `ru` 在对内且 `isCyrillicMatrix`，或 `zh`/`ja` 任一在对内且 `isHanMatrix`）。
  - 提取 `scoreA = fusedDist[languageA] ?? 0.0`、`scoreB = fusedDist[languageB] ?? 0.0`、`pairSum = scoreA + scoreB`，以及不在 `{languageA, languageB}` 中的最高分 `(topOtherLang, topOtherScore)`、全局最高分 `(topLang, topScore)`。

- **严格优先级判定规则（D0 → D5）**：
  - **D0（双路高置信度硬冲突保护）**：若两路均存在非空分布，且一路的 Top-1 为 `languageA`（`>= 0.70`）而另一路的 Top-1 为 `languageB`（`>= 0.70`），判定为争议句，直接返回 `speaker = "unknown", sourceLanguage = nil`。
  - **D1（明确第三方语言保护 → 交由 #86 双侧翻译）**：若 `topOtherLang != nil` 且 `!hasPairExclusiveMatrix`，且满足 `(topOtherScore >= 0.75 && pairSum < 0.25)` 或 `(topOtherScore >= 0.60 && pairSum < 0.15 && scriptVote == nil)`，判定为第三方语言：返回 `speaker = "unknown", sourceLanguage = topOtherLang`。
  - **D2a（非拉丁独占基质语优先）**：若 `scriptVote != nil` 且该 `scriptVote` 来自非拉丁基质语（规则 2–5 唯一命中，例如 `zh ↔ en` 中的中英混说句、`zh ↔ ja` 中含假名的日英混说句），直接返回对应说话方（`"A"` 或 `"B"`）与 `sourceLanguage = scriptVote`。
  - **D2b（强置信度单语胜出）**：若 `scoreA >= 0.60 && scoreA - scoreB >= 0.15 && scoreA >= topOtherScore` → `"A"`；若 `scoreB >= 0.60 && scoreB - scoreA >= 0.15 && scoreB >= topOtherScore` → `"B"`。
  - **D3a（候选对内相对优势与跨语系抗干扰）**：当 `topOtherScore < 0.75` 时，记 `(hiCode, hiScore, loScore)` 为 `{languageA, languageB}` 中的领先方与落后方：
    1. 同脚本/一般相对领先：`hiScore >= 0.40 && hiScore - loScore >= 0.20 && hiScore >= loScore * 2.0 && hiScore >= topOtherScore` → 归属 `hiCode`；
    2. 跨语系基质抗干扰（如 `zh ↔ ja` 原始分布 `{en: 0.62, zh: 0.33, ja: 0.01}`）：`hasPairExclusiveMatrix && hiScore >= 0.20 && hiScore - loScore >= 0.15 && hiScore >= loScore * 2.0` → 归属 `hiCode`；
    3. 双语混说分票融合（`pairSum >= 0.65`，如 `{zh: 0.52, en: 0.44}`）：若 `scriptVote != nil` 则归属 `scriptVote`；否则若 `hiScore - loScore >= 0.08` 则归属 `hiCode`。
  - **D3b（短句与 pre-API 29 脚本兜底）**：若 `scriptVote != nil`：
    1. 若 `fusedDist` 为空（无系统分类器，如 Android pre-29）→ 归属 `scriptVote`；
    2. 若原文较短（Unicode 标量数 `<= 24`）且 `(topLang == scriptVote || (fusedDist[scriptVote] ?? 0.0) >= topOtherScore)`（如 `"Hello"` 得 `{en: 0.13, nl: 0.11}` 归 `"en"`，但 `"Hola"` 得 `{es: 0.45, en: 0.10}` 绝不误归 `"en"`）→ 归属 `scriptVote`。
  - **D4（译文差异 Tie-Breaker）**：仅当以上规则均未决出 `A`/`B`、不满足 D1 第三方语言条件（`topOtherScore < 0.60 || hasPairExclusiveMatrix`）、两路译文均已就绪（定稿），且原文含字母时启用。将文本归一化（转小写、去空白与标点）后对比两路译文：
    - **T1（单侧空译文 / Gemini `echoTargetLanguage: false`）**：
      - 若 `trans0` 为空且 `trans1` 非空、`norm(trans1) != norm(source1)`（且若 `languageB` 有特征脚本则 `trans1` 含目标脚本或显著改写），且 `scoreB < 0.60` → 归属 **`A`**（`languageA`）；
      - 若 `trans1` 为空且 `trans0` 非空、`norm(trans0) != norm(source0)`（且含目标脚本或显著改写），且 `scoreA < 0.60` → 归属 **`B`**（`languageB`）。
    - **T2（源语侧复述 vs 目标语侧改写）**：
      - 当两路译文均非空：`lane0Echo = (norm(trans0) == norm(source0) || norm(trans0) == norm(source1))`，`lane1Echo = (norm(trans1) == norm(source1) || norm(trans1) == norm(source0))`；
      - `laneTranslated(trans, source, targetLang)` 为 `!echo` 且（`trans` 引入了 `targetLang` 的特征脚本，或 `source` 与 `trans` 归一化字符 Jaccard/重叠率 `< 0.5`）；
      - 若 `lane0Echo && lane1Translated && !lane1Echo && scoreB < 0.60` → 归属 **`A`**（`languageA`）；
      - 若 `lane1Echo && lane0Translated && !lane0Echo && scoreA < 0.60` → 归属 **`B`**（`languageB`）。
      - 若两路均复述或两路均改写（如纯第三方语言或纯数字），**平局不强判**，返回 `unknown`（交由 #86 双侧展示且不播报译音）。
  - **D5（安全兜底）**：均未命中时返回 `speaker = "unknown"`，`sourceLanguage = (topOtherScore >= 0.60 ? topOtherLang : nil)`，保留 `translationA` / `translationB`，**绝不播放译音**。

---

## 三端共享测试语料矩阵（Android / iOS / macOS 必测）

三端单元测试（Android `:core:test`、iOS `ShengjianTests`、macOS `./scripts/test_dialogue.sh`）必须完整覆盖以下 14 组共享语料并验证一致裁决：

| # | 场景分类 | 语言对 `(A, B)` | 输入原文 / 两路输入与模拟分布 | 期望 `speaker` | 期望 `sourceLanguage` | 期望译文与译音 |
| --- | --- | --- | --- | --- | --- | --- |
| 1 | 纯中文 | `zh ↔ en` | `"今天天气很好"`（`{zh: 0.99}`） | `"A"` | `"zh"` | `translation = transB`，允许播 Lane 1 |
| 2 | 纯日文 | `zh ↔ ja` | `"今日は駅の近くで友達と会う予定です。"`（`{ja: 0.99}`） | `"B"` | `"ja"` | `translation = transA`，允许播 Lane 0 |
| 3 | 纯英文 | `zh ↔ en` | `"The meeting will start tomorrow morning."`（`{en: 0.97}`） | `"B"` | `"en"` | `translation = transA`，允许播 Lane 0 |
| 4 | `zh ↔ en` 中英混说（高英文占比） | `zh ↔ en` | `"这个 PR 你 review 了吗？"`、`"用 Cursor 和 React 改一下这个 API 的 latency"`、`"API 的 latency 太高了"`、`"把那个 PDF 发我微信"`（含原始分裂分布 `{zh: 0.52, en: 0.44}` 或偏置分布 `{en: 0.70}`） | `"A"` | `"zh"` | `translation = transB`，允许播 Lane 1 |
| 5 | `zh ↔ ja` 中文夹英文名词 | `zh ↔ ja` | `"用 React 写页面"`、`"把 PDF 发我"`（含真实切片分类器及原始偏置分布 `{en: 0.62, zh: 0.33, ja: 0.01}`） | `"A"` | `"zh"` | `translation = transB`，允许播 Lane 1 |
| 6 | `zh ↔ ja` 日文夹英文名词 | `zh ↔ ja` | `"この API のレスポンスが遅い"`、`"React でページを作る"` | `"B"` | `"ja"` | `translation = transA`，允许播 Lane 0 |
| 7 | 英文主句夹少量中文词（反例 · `zh ↔ en`） | `zh ↔ en` | `"I went to 北京 yesterday"`、`"I'm flying to 北京 tomorrow"`（`{en: 0.99}`） | `"B"` | `"en"` | 不误判为 `zh`，允许播 Lane 0 |
| 8 | 英文主句夹少量中文词（反例 · `zh ↔ ja`） | `zh ↔ ja` | `"I went to 北京 yesterday"`（`{en: 0.99}`，A 译 `"我昨天去了北京"`，B 译 `"昨日北京に行きました"`） | `"unknown"` | `"en"` | `translationA` 与 `translationB` 均保留，**禁止播译音** |
| 9 | `zh ↔ ja` 纯汉字（可分 vs 复述消歧 vs 争议） | `zh ↔ ja` | • `"今天天气很好"`（`{zh: 0.99}`）→ `"A"`<br>• `"東京"`（`{ja: 0.91, zh: 0.09}`）→ `"B"`<br>• `"大丈夫"`（`{zh: 0.46, ja: 0.44}`，L0 译 `"没关系"`，L1 复述 `"大丈夫"`）→ `"B"`<br>• L0 `"短句"`（`{zh: 0.95}`）vs L1 `"こんにちは"`（`{ja: 0.95}`）→ `"unknown"` | 见左 | `"zh"` / `"ja"` / `"ja"` / `null` | 争议句保留双侧译文、**禁止播译音** |
| 10 | 两路 ASR 轻微不一致 | `zh ↔ en` | L0 `"这个PR你review了吗"`（`{zh: 0.54, en: 0.43}`）+ L1 `"这个 PR 你 review 了 吗"`（`{en: 0.51, zh: 0.46}`） | `"A"` | `"zh"` | 联合融合归属 `A`，允许播 Lane 1 |
| 11 | 同脚本语言对相对优势 | `en ↔ fr` | `"Bonjour, comment allez-vous?"`（`{fr: 0.55, en: 0.05}`） | `"B"` | `"fr"` | 放宽至相对优势归属 `B`，允许播 Lane 0 |
| 12 | Gemini 无回显（`echoTargetLanguage: false`） | `zh ↔ ja` | `"今天开会"`（`{zh: 0.48, ja: 0.46}`，L0 译 `""`，L1 译 `"今日は会議があります"`） | `"A"` | `"zh"` | T1 决胜归属 `A`，`translation = "今日は会議があります"`，允许播 Lane 1 |
| 13 | 纯第三方语言双侧翻译 | `zh ↔ ja` | `"The meeting will start tomorrow morning."`（`{en: 0.97}`，L0 译 `"会议将于明天早上开始。"`, L1 译 `"会議は明日の朝始まります。"`） | `"unknown"` | `"en"` | `translationA = "会议将于明天早上开始。"`, `translationB = "会議は明日の朝始まります。"`, 主视角 `translation = translationA`, `targetLanguage = "zh"`, **禁止播译音** |
| 14 | 短句与纯数字兜底 | `zh ↔ en` | • `"42"`（L0 译 `"四十二"`，L1 译 `"forty-two"`）→ `"unknown"`（`sourceLanguage = null`，保留双侧译文，**禁止播译音**）<br>• `"Hello"`（`{en: 0.133, nl: 0.107}`）→ `"B"`（`"en"`）<br>• `"Hola"`（`{es: 0.45, en: 0.10}`）→ `"unknown"`（不误判为 `"en"`，**禁止播译音**） | 见左 | 见左 | 短句不误判第三方拉丁语；纯数字双侧安全兜底 |


## 双人译音时效与旧字幕收尾（#91）

Android 和 iOS 面对面模式按原话顺序播放。正在播放的一句单独计算，再保留最近两句可播译音。新句一旦开播，更早的句子就不再补播。正常积压让当前句自然结束，手动停播、切换模式和真人插话按各自策略处理。

从原句结束到开始播放最多允许 5 秒（含 5 秒）。优先把服务的句末时间换算到本次采集时间线。服务未给出可靠句末时，取下一句开始与首次原文定稿中较早的可用时间。不按长句开始时间或音频到达时间计时。超过时限只跳过译音，已收到的文字仍可修订。

已有新句且前句连续 3 秒没有文字进展时，停止该句的动态等待，保留已有文字或回退原文。断线确认废弃、取消和停录也会结束等待。这个状态只用于展示。未定稿文字不得写入历史，迟到定稿更新原位置。

### 专项验收

保留[安卓固定朗读稿 V1](../android/ACCEPTANCE.md)。另用 60 秒中英快速交替发言，分别测试关闭译音、戴耳机和手机外放。第 15–30 秒施加可复现的网络延迟与抖动，恢复后继续讲话，音源结束再观察 15 秒。断网重连单独复测。

- 核对两侧自动跟随、上滑回看和迟到定稿原位更新。关译音时也要验证旧草稿收尾。
- 记录原话句末、实际出声、跳过和停播时刻。确认正常句只播一次，恢复后无旧句补播、倒播、自译或第三语言误播。
- 核对本地原始录音、已定稿历史与导出。跳过的语音不影响对应文字和原始录音。
- 离线复跑可用 `android/gradlew -p android -PcoreOnly=true :core:test` 与 Mac 上的 `python3 ios/Tests/run_engine_tests.py`。这些测试使用模拟播放回调，真机出声、麦克风和回声消除仍需单独验收。
