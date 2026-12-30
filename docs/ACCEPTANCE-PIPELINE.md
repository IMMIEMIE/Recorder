# 实时翻译验收

保留[固定朗读稿 V1](../android/ACCEPTANCE.md)。V1 检查语义、语种和历史。以下增量验收覆盖 #90 的插话、#91 的过期播放与气泡，以及 #92 的跨版本对照。单人高速英语与中英轮换分别评分。

## 本地复现

在仓库根目录使用 Python 3.10+。Android 需要 JDK 17 和 Gradle，纯引擎测试无需 Android SDK。iOS 引擎测试需要 Mac 与 Xcode。模拟器测试需要对应系统镜像。

```sh
python3 scripts/acceptance/run.py offline --scenario Q2-late
python3 scripts/acceptance/run.py offline --platform ios --scenario Q1
python3 scripts/acceptance/run.py offline --strict
python3 -m unittest discover -s scripts/acceptance
android/gradlew -p android :core:test :app:connectedDebugAndroidTest
python3 ios/Tests/run_engine_tests.py
xcodebuild -project ios/Shengjian.xcodeproj -scheme Shengjian \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro' -parallel-testing-enabled NO \
  -only-testing:ShengjianTests/DialogueAcceptanceTests -only-testing:ShengjianTests/DuplexAudioTests test
```

不指定场景跑选定平台全部用例。使用 `--out 路径` 隔离不同运行。默认报告在 `.build/acceptance/<阶段>/<平台>/report.json` 和 `report.md`。如依赖已缓存，可用 `GRADLE_OFFLINE=1`。测试本身仅注入本地事件。

[共享场景](../tests/acceptance/scenarios.json)记录相对毫秒、原句起止、两路时间差、音频到达和长度、故障、必须播出的轮次。修改或新增时同时检查 Android 与 iOS。Q1 用 100 个短句加 1 个长句和 11 段集中到达的音频，Q2 覆盖迟到、重复和 5000/5001 ms，Q3 有音和静音各一次，Q4 覆盖积压恢复、断线、Android 写失败及丢播放完成回调，Q5 检查播放期间模拟输入，Q6 检查方向、混说、数字和第三语言。语言切换、#90 的合成回声与真人信号，以及历史、导出、录音策略还由各端原生测试覆盖。Q5 的引擎输入点在系统麦克风之后，iOS 的真机 AEC 和本地原音仍需实测。

两端会话引擎接收相同的模拟事件。虚拟播放器按 24 kHz PCM16 样本长度结束一段播放。测试报告中的 `start` 是客户端模拟开播，不能据此判定扬声器已出声。模拟回放中的负轮次 ID 标识禁止外放的另一侧音频。CI 中 UI 测试另行启动 Android 模拟器和 iOS 模拟器，核对等待消失、迟到定稿原位更新和两侧滚动。Android 另测人工上滑时保持位置。

### 判定与发版

相关 PR、main 推送或手动运行 [Translation acceptance](../.github/workflows/acceptance.yml) 时不读取服务密钥。发布工作流在签名前对同一 tag 复用离线验收。核心测试、模拟器与报告工具测试任一失败都会导致检查失败。验收工作流不会发布软件。

[0.9.5 基线](../tests/acceptance/baselines/offline)是实际模拟数据。#90、#91 尚未合入时，只有已知旧代码指纹及精确的旧失败组合能标为待补测，其他回归仍失败。修复后自动使用严格判定。可随时用 `--strict` 禁止基线豁免。验收器本身包含倒播、全漏播、越权云测、包不一致的反例测试。退出码 0 为检查完成（兼容旧版时要看待补测数），1 为失败，2 为缺凭据、未授权或真机验收未完成。

脱敏样例取自 Android 0.9.5，开播耗时从原话结束计算。

| 场景 | 开播 / 应播 | P95 | 观察 |
| --- | --- | --- | --- |
| Q1-normal | 101 / 101 | 0 ms | 模拟输入即时给出结果 |
| Q1-burst | 12 / 12 | 30500 ms | 第 11 段到达后等了 30 秒，另有恢复句 |
| Q2-late | 2 / 2 | 19600 ms | 第 2 句播完又补播第 1 句 |

## 云端基准（计费，手动）

只在可信的 main 上手动运行 [Paid translation benchmark](../.github/workflows/acceptance-cloud.yml)。配置 GitHub 环境 `acceptance-cloud`，限制部署分支为 main，按需配置审核人和 `QWEN_KEY`、`SONIOX_KEY`。仅基准步骤获得选定服务的密钥，签名任务不参与。只使用项目内置 Qwen 和 Soniox 模型与地址，无自定义 URL。Soniox 只测文字。云测和真机数据分别留档。

每次 60 秒语音和 15 秒静音，以 100 ms 一帧实时输入。单路 75 秒，双路 150 秒，最多两次共 300 路秒。连接数上限与所选路数相等，禁止自动重试，单次会话等待上限 100 秒。显式打开计费开关才会连接。密钥缺失、限流、超时不会记为通过。用量为音频预算，实际计费按服务商规则。手动触发流程中的网络质量结果不门控 PR。

本地运行需要 Mac 上的 Samantha 和 Tingting 系统声音，在环境中设置 `LIVETRANSLATE_API_KEY`。先运行无计费预检，确认后在同一命令末尾添加 `--allow-billing`。

```sh
python3 scripts/acceptance/corpus.py fast
python3 scripts/acceptance/run.py cloud --provider qwen --mode dialogue --corpus fast --repeats 1
```

[原创测试稿](../tests/acceptance/prompts.json)每行依次为英文、中文关键词、中文、英文关键词。生成器制作 `fast` 高速英文、`turns` 中英轮换、`overlap` 重叠插话。单路英译中选 fast。每份本地生成的 WAV 是 16 kHz 单声道 PCM16，配套清单含来源、校验值、方向、参考文本、目标关键词和逐句时间。修改内容后更新语料版本并重新生成。跨版本请复用相同 WAV，系统声音版本变化可能导致校验值不同。[00:49 起的视频](https://www.youtube.com/watch?v=UoN-tQ-oJvg&t=49s)仅作人工压力参考，不由脚本下载。

JVM 基准复用 Android 探针的 WAV 解码和内置客户端。单路和双路均通过实际会话，脚本字符分类作为语种回退。双路共用输入，独立识别。模拟耳机播放以样本时长占用播放器。云服务可能拆句或并句，按最接近的参考开始时间估算，无法匹配的条数单列。英文 WER、中文 CER 按整段词或字编辑距离计算。关键词命中仅衡量关键语义线索。首字自原句开始计时，定稿、译音到达和开播自原句结束计时。分位数提供样本数、P50、P95、最大值。

开播率和客户端跳过率都以应播轮次为分母。第三语言、静音和不支持译音的情况不进入分母，分母为零则不报比率。过期与被新句取代按时间线推断，集中返回场景可推断淘汰，云测无法确定的原因计入 `unexplained`。全程无开播、错向开播或没有定稿会报错。普通云端性能波动先记录趋势。临时中间文件包含合成语料转写，调用结束时清理。工作流只上传脱敏报告。

## 真机 A–F

同一测试机、系统、路由、音量、外部音源距离、服务配置和断句设置下对照两个版本。使用另一台 Mac 播放同一份样本，保持房间安静，确认未录入旁人。运行 `python3 scripts/acceptance/corpus.py fast --play` 会倒计时 3 秒，播放 60 秒，观察 15 秒后提示停录。F 轮用支持暂停的播放器打开同一份文件。

| 轮次 | 操作 | 记录 |
|---|---|---|
| A | 单人英译中，关闭译音 | 识别和录音基准 |
| B | 双人中英，关闭译音 | 双侧字幕、旧句是否退出动态等待 |
| C | 双人戴耳机播译音 | 次序、边播边说 |
| D | 双人外放 | 回译、原声异常静音和电平差 |
| E | 双人戴耳机，第 15–30 秒为手机网络加固定延迟和抖动，另测断网恢复 | 记录 delay_ms、jitter_ms、recovery_ms，检查恢复后有无旧句 |
| F | 译音正在外放时暂停外部音源，依次插入「等一下」「刚才说的是什么意思」「我们继续吧」，另测无人讲话 | 回放和导出 M4A 逐句核对，记录 interjections_lost 数量，检查无自我打断或循环回译 |

补测有线与蓝牙切换，以及 Android 系统声与混录。用同一时间段比对真人电平，排除漏入的译音。可记录 level_change_db、unexpected_silence_ms、backwards、echo_loops 和 waiting。

复制[真机模板](../tests/acceptance/device.template.json)到本地，填写非敏感机型代号、系统和配置分组。用 `shasum -a 256` 填入实际测试包的校验值，发布前用目标包校验。布尔值 true 表示通过、false 表示失败、null 表示待补测。E 和 F 的数字写入对应 metrics。不要填入账号、原始文本或设备标识。

```sh
python3 scripts/acceptance/run.py device --platform android \
  --device-log .build/phone.json --package dist/Recorder.apk
```

## 对照基线

同场景、同阶段、同平台、同语料与条件时才计算本次减基线的差。报告独立列出提交 SHA 和真机包 SHA-256。默认读取 `tests/acceptance/baselines/<阶段>/<平台>.json`，也可指定 `--baseline 路径`。新稳定版发布后复核一份全量报告，移除 timeline 明细，再以单独 PR 更新基线。测试脚本不会自行改写基线。
