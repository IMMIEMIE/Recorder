import Foundation

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        FileHandle.standardError.write(Data("FAIL: \(message)\n".utf8))
        exit(1)
    }
}

@main struct DialogueTests {
    static func main() {
        testAlignmentAndHandoff()
        testScriptProfilesAndNonLatinSlice()
        testSharedMatrix14Cases()
        testStreamingAndCompletion()
        testThirdLanguageAndThresholdBoundaries()
        testRealNLLanguageRecognizerEndToEnd()
        print("dialogue alignment, routing (14-case matrix), #86 dual-sided display & anti-crosstalk, real NLLanguageRecognizer and paced handoff passed")
    }

    /// Alignment window (250 ms), no-stealing, swapping, and LiveHandoffAudio pacing.
    static func testAlignmentAndHandoff() {
        let left = [
            DialogueUtterance(startMs: 930, source: "短句", translation: "短句", sourceLanguage: "zh"),
            DialogueUtterance(startMs: 1000, source: "你好", translation: "你好", sourceLanguage: "zh"),
            DialogueUtterance(startMs: 5000, source: "42", translation: "四十二", sourceLanguage: nil),
        ]
        let right = [
            DialogueUtterance(startMs: 4020, source: "こんにちは", translation: "こんにちは", sourceLanguage: "ja"),
            DialogueUtterance(startMs: 1010, source: "您好", translation: "こんにちは", sourceLanguage: "zh"),
            DialogueUtterance(startMs: 5050, source: "42", translation: "forty-two", sourceLanguage: nil),
        ]
        let turns = DialogueTurns.align(left, right, languageA: "zh", languageB: "ja")
        expect(turns.map(\.startMs) == [930, 1000, 4020, 5000], "turn startMs alignment")
        expect(turns.map(\.speaker) == ["A", "A", "B", "unknown"], "turn speakers")
        expect(turns.map(\.source) == ["短句", "你好", "こんにちは", "42"], "turn sources")
        expect(turns.map(\.translation) == ["", "こんにちは", "", "四十二"], "turn primary translations (#86 keeps A perspective for unknown)")
        expect(turns[3].translationA == "四十二" && turns[3].translationB == "forty-two", "#86 keeps both translations for unknown")
        expect(turns[3].targetLanguage == "zh", "#86 unknown main targetLanguage falls back to languageA")
        expect(!DialogueTurns.shouldPlayAudio(for: turns[3]), "#86 unknown never plays audio")

        let swapped = DialogueTurns.align(right, left, languageA: "ja", languageB: "zh")
        expect(swapped.map(\.speaker) == ["B", "B", "A", "unknown"], "swapped speakers")
        expect(swapped[1].translation == "こんにちは", "swapped B speaker translation")
        expect(swapped[3].translationA == "forty-two" && swapped[3].translationB == "四十二", "swapped unknown dual translations")
        expect(swapped[3].translation == "forty-two" && swapped[3].targetLanguage == "ja", "swapped unknown A-perspective")

        // LiveHandoffAudio pacing and recovery buffers.
        var planned = LiveHandoffAudio(.languageSwitch), recovery = LiveHandoffAudio(.recovery)
        for n in 0..<60 {
            let audio = Data(repeating: UInt8(n), count: 3200)
            planned.append(audio)
            recovery.append(audio)
        }
        let recent = recovery.poll(nowMs: 0)!
        expect(recent.count == 32_000 && recent.first == 50 && recent.last == 59, "recovery polls latest 1s")
        expect(recovery.poll(nowMs: 0) == nil, "recovery drains in one chunk")
        var now: Int64 = 0
        for n in 10..<60 {
            let chunk = planned.poll(nowMs: now)!
            expect(chunk.count == 3200 && chunk.first == UInt8(n), "planned chunk \(n)")
            expect(planned.poll(nowMs: now) == nil, "planned respects cadence")
            now += n == 15 ? 2000 : 80
        }
        expect(planned.poll(nowMs: now) == nil, "planned drained")
    }

    static func testScriptProfilesAndNonLatinSlice() {
        let zhMix = ScriptProfile.analyze("用 Cursor 和 React 改一下这个 API 的 latency")
        expect(zhMix.han == 8 && zhMix.latinWords == 4 && zhMix.isHanMatrix && !zhMix.isLatinMatrix, "zh-en code-switch profile")
        expect(DialogueTurns.nonLatinSlice("用 React 写页面") == "用 写页面", "nonLatinSlice strips Latin words")

        let enWithZh = ScriptProfile.analyze("I went to 北京 yesterday")
        expect(enWithZh.han == 2 && enWithZh.latinWords == 4 && !enWithZh.isHanMatrix && enWithZh.isLatinMatrix, "en-with-zh counterexample profile")

        let jaMix = ScriptProfile.analyze("React でページを作る")
        expect(jaMix.isKanaMatrix && !jaMix.isLatinMatrix, "ja-en code-switch profile")

        let koMix = ScriptProfile.analyze("React 로 페이지를 만들어요")
        expect(koMix.isHangulMatrix && DialogueTurns.scriptLanguage("React 로 페이지를 만들어요", languageA: "zh", languageB: "ko") == "ko", "ko-en matrix")
        expect(DialogueTurns.scriptLanguage("今天天气很好", languageA: "zh", languageB: "ko") == "zh", "pure han in zh-ko maps to zh")
        expect(DialogueTurns.scriptLanguage("今天天气很好", languageA: "zh", languageB: "ja") == nil, "pure han in zh-ja is ambiguous at script level")

        let ru = ScriptProfile.analyze("Привет, как дела?")
        expect(ru.isCyrillicMatrix && DialogueTurns.scriptLanguage("Привет, как дела?", languageA: "en", languageB: "ru") == "ru", "ru matrix")
    }

    /// All 14 shared test matrix cases from docs/DIALOGUE.md.
    static func testSharedMatrix14Cases() {
        // #1 Pure Chinese (zh <-> en)
        do {
            let l0 = DialogueUtterance(startMs: 100, source: "今天天气很好", translation: "今天天气很好", sourceLanguage: nil, hypotheses: ["zh": 0.99])
            let l1 = DialogueUtterance(startMs: 120, source: "今天天气很好", translation: "The weather is great today.", sourceLanguage: nil, hypotheses: ["zh": 0.99])
            let t = DialogueTurns.align([l0], [l1], languageA: "zh", languageB: "en")[0]
            expect(t.speaker == "A" && t.sourceLanguage == "zh", "#1 speaker & lang")
            expect(t.translation == "The weather is great today." && t.targetLanguage == "en", "#1 translation")
            expect(DialogueTurns.shouldPlayAudio(for: t, lane: 1) && !DialogueTurns.shouldPlayAudio(for: t, lane: 0), "#1 plays lane 1 only")
        }

        // #2 Pure Japanese (zh <-> ja)
        do {
            let l0 = DialogueUtterance(startMs: 100, source: "今日は駅の近くで友達と会う予定です。", translation: "今天计划在车站附近和朋友见面。", sourceLanguage: nil, hypotheses: ["ja": 0.99])
            let l1 = DialogueUtterance(startMs: 110, source: "今日は駅の近くで友達と会う予定です。", translation: "今日は駅の近くで友達と会う予定です。", sourceLanguage: nil, hypotheses: ["ja": 0.99])
            let t = DialogueTurns.align([l0], [l1], languageA: "zh", languageB: "ja")[0]
            expect(t.speaker == "B" && t.sourceLanguage == "ja", "#2 speaker & lang")
            expect(t.translation == "今天计划在车站附近和朋友见面。" && t.targetLanguage == "zh", "#2 translation")
            expect(DialogueTurns.shouldPlayAudio(for: t, lane: 0) && !DialogueTurns.shouldPlayAudio(for: t, lane: 1), "#2 plays lane 0 only")
        }

        // #3 Pure English (zh <-> en)
        do {
            let l0 = DialogueUtterance(startMs: 100, source: "The meeting will start tomorrow morning.", translation: "会议将于明天早上开始。", sourceLanguage: nil, hypotheses: ["en": 0.97])
            let l1 = DialogueUtterance(startMs: 120, source: "The meeting will start tomorrow morning.", translation: "The meeting will start tomorrow morning.", sourceLanguage: nil, hypotheses: ["en": 0.97])
            let t = DialogueTurns.align([l0], [l1], languageA: "zh", languageB: "en")[0]
            expect(t.speaker == "B" && t.sourceLanguage == "en", "#3 speaker & lang")
            expect(t.translation == "会议将于明天早上开始。" && t.targetLanguage == "zh", "#3 translation")
            expect(DialogueTurns.shouldPlayAudio(for: t, lane: 0), "#3 plays lane 0")
        }

        // #4 zh <-> en code-switching with high English share (split & biased distributions)
        do {
            let samples: [(String, [String: Double], String)] = [
                ("这个 PR 你 review 了吗？", ["zh": 0.52, "en": 0.44], "Have you reviewed this PR?"),
                ("用 Cursor 和 React 改一下这个 API 的 latency", ["en": 0.70, "zh": 0.25], "Use Cursor and React to fix this API's latency."),
                ("API 的 latency 太高了", ["en": 0.70], "The API latency is too high."),
                ("把那个 PDF 发我微信", ["zh": 0.52, "en": 0.44], "Send that PDF to my WeChat."),
            ]
            for (idx, sample) in samples.enumerated() {
                let l0 = DialogueUtterance(startMs: 100, source: sample.0, translation: sample.0, sourceLanguage: nil, hypotheses: sample.1)
                let l1 = DialogueUtterance(startMs: 120, source: sample.0, translation: sample.2, sourceLanguage: nil, hypotheses: sample.1)
                let t = DialogueTurns.align([l0], [l1], languageA: "zh", languageB: "en")[0]
                expect(t.speaker == "A" && t.sourceLanguage == "zh", "#4.\(idx) speaker & lang: got \(t.speaker)/\(String(describing: t.sourceLanguage))")
                expect(t.translation == sample.2 && DialogueTurns.shouldPlayAudio(for: t, lane: 1), "#4.\(idx) translation & lane 1")
            }
        }

        // #5 zh <-> ja Chinese with English nouns (raw biased distribution + real classifier)
        do {
            let cases = [
                ("用 React 写页面", "React でページを書く"),
                ("把 PDF 发我", "PDF を送ってください"),
            ]
            for (text, jaTrans) in cases {
                // Raw biased distribution {en: 0.62, zh: 0.33, ja: 0.01} -> D3a(2)
                let biased: [String: Double] = ["en": 0.62, "zh": 0.33, "ja": 0.01]
                let l0 = DialogueUtterance(startMs: 100, source: text, translation: text, sourceLanguage: nil, hypotheses: biased)
                let l1 = DialogueUtterance(startMs: 110, source: text, translation: jaTrans, sourceLanguage: nil, hypotheses: biased)
                let t = DialogueTurns.align([l0], [l1], languageA: "zh", languageB: "ja")[0]
                expect(t.speaker == "A" && t.sourceLanguage == "zh", "#5 biased '\(text)': got \(t.speaker)/\(String(describing: t.sourceLanguage))")
                expect(t.translation == jaTrans && DialogueTurns.shouldPlayAudio(for: t, lane: 1), "#5 biased translation & lane 1")
            }
        }

        // #6 zh <-> ja Japanese with English nouns
        do {
            let cases = [
                ("この API のレスポンスが遅い", "这个 API 的响应很慢"),
                ("React でページを作る", "用 React 做页面"),
            ]
            for (text, zhTrans) in cases {
                let biased: [String: Double] = ["en": 0.72, "ja": 0.20]
                let l0 = DialogueUtterance(startMs: 100, source: text, translation: zhTrans, sourceLanguage: nil, hypotheses: biased)
                let l1 = DialogueUtterance(startMs: 110, source: text, translation: text, sourceLanguage: nil, hypotheses: biased)
                let t = DialogueTurns.align([l0], [l1], languageA: "zh", languageB: "ja")[0]
                expect(t.speaker == "B" && t.sourceLanguage == "ja", "#6 '\(text)': got \(t.speaker)/\(String(describing: t.sourceLanguage))")
                expect(t.translation == zhTrans && DialogueTurns.shouldPlayAudio(for: t, lane: 0), "#6 translation & lane 0")
            }
        }

        // #7 English matrix with small Chinese word counterexample (zh <-> en)
        do {
            for text in ["I went to 北京 yesterday", "I'm flying to 北京 tomorrow"] {
                let l0 = DialogueUtterance(startMs: 100, source: text, translation: "我去了北京", sourceLanguage: nil, hypotheses: ["en": 0.99])
                let l1 = DialogueUtterance(startMs: 110, source: text, translation: text, sourceLanguage: nil, hypotheses: ["en": 0.99])
                let t = DialogueTurns.align([l0], [l1], languageA: "zh", languageB: "en")[0]
                expect(t.speaker == "B" && t.sourceLanguage == "en", "#7 '\(text)' must stay en/B")
                expect(DialogueTurns.shouldPlayAudio(for: t, lane: 0), "#7 plays lane 0")
            }
        }

        // #8 English matrix with small Chinese word counterexample (zh <-> ja) -> 3rd-party dual display, no audio
        do {
            let text = "I went to 北京 yesterday"
            let l0 = DialogueUtterance(startMs: 100, source: text, translation: "我昨天去了北京", sourceLanguage: nil, hypotheses: ["en": 0.99])
            let l1 = DialogueUtterance(startMs: 110, source: text, translation: "昨日北京に行きました", sourceLanguage: nil, hypotheses: ["en": 0.99])
            let t = DialogueTurns.align([l0], [l1], languageA: "zh", languageB: "ja")[0]
            expect(t.speaker == "unknown" && t.sourceLanguage == "en", "#8 unknown third-party en")
            expect(t.translationA == "我昨天去了北京" && t.translationB == "昨日北京に行きました", "#8 dual translations kept")
            expect(t.translation == "我昨天去了北京" && t.targetLanguage == "zh", "#8 main perspective A")
            expect(!DialogueTurns.shouldPlayAudio(for: t) && DialogueTurns.playbackLane(for: t) == nil, "#8 never plays audio")
        }

        // #9 zh <-> ja pure Han (separable / echo tie-breaker / high-confidence conflict)
        do {
            // 9a: "今天天气很好" {zh: 0.99} -> A
            let t1 = DialogueTurns.align(
                [DialogueUtterance(startMs: 100, source: "今天天气很好", translation: "今天天气很好", sourceLanguage: nil, hypotheses: ["zh": 0.99])],
                [DialogueUtterance(startMs: 110, source: "今天天气很好", translation: "今日はいい天気です", sourceLanguage: nil, hypotheses: ["zh": 0.99])],
                languageA: "zh", languageB: "ja"
            )[0]
            expect(t1.speaker == "A" && t1.sourceLanguage == "zh", "#9a zh")

            // 9b: "東京" {ja: 0.91, zh: 0.09} -> B
            let t2 = DialogueTurns.align(
                [DialogueUtterance(startMs: 100, source: "東京", translation: "东京", sourceLanguage: nil, hypotheses: ["ja": 0.91, "zh": 0.09])],
                [DialogueUtterance(startMs: 110, source: "東京", translation: "東京", sourceLanguage: nil, hypotheses: ["ja": 0.91, "zh": 0.09])],
                languageA: "zh", languageB: "ja"
            )[0]
            expect(t2.speaker == "B" && t2.sourceLanguage == "ja", "#9b ja")

            // 9c: "大丈夫" {zh: 0.46, ja: 0.44}, L0 "没关系", L1 echoes "大丈夫" -> T2 -> B
            let t3 = DialogueTurns.align(
                [DialogueUtterance(startMs: 100, source: "大丈夫", translation: "没关系", sourceLanguage: nil, hypotheses: ["zh": 0.46, "ja": 0.44])],
                [DialogueUtterance(startMs: 110, source: "大丈夫", translation: "大丈夫", sourceLanguage: nil, hypotheses: ["zh": 0.46, "ja": 0.44])],
                languageA: "zh", languageB: "ja"
            )[0]
            expect(t3.speaker == "B" && t3.sourceLanguage == "ja" && t3.translation == "没关系", "#9c T2 disambiguation -> B/ja")
            expect(DialogueTurns.shouldPlayAudio(for: t3, lane: 0), "#9c plays lane 0")

            // 9d: L0 "短句" {zh: 0.95} vs L1 "こんにちは" {ja: 0.95} -> D0 disputed -> unknown, nil, no audio
            let t4 = DialogueTurns.align(
                [DialogueUtterance(startMs: 930, source: "短句", translation: "你好", sourceLanguage: nil, hypotheses: ["zh": 0.95])],
                [DialogueUtterance(startMs: 950, source: "こんにちは", translation: "短い文", sourceLanguage: nil, hypotheses: ["ja": 0.95])],
                languageA: "zh", languageB: "ja"
            )[0]
            expect(t4.speaker == "unknown" && t4.sourceLanguage == nil, "#9d D0 hard conflict -> unknown/nil")
            expect(t4.translationA == "你好" && t4.translationB == "短い文", "#9d keeps both translations")
            expect(!DialogueTurns.shouldPlayAudio(for: t4), "#9d never plays audio")
        }

        // #10 Two-lane slight ASR mismatch (zh <-> en)
        do {
            let l0 = DialogueUtterance(startMs: 100, source: "这个PR你review了吗", translation: "这个PR你review了吗", sourceLanguage: nil, hypotheses: ["zh": 0.54, "en": 0.43])
            let l1 = DialogueUtterance(startMs: 120, source: "这个 PR 你 review 了 吗", translation: "Have you reviewed this PR?", sourceLanguage: nil, hypotheses: ["en": 0.51, "zh": 0.46])
            let t = DialogueTurns.align([l0], [l1], languageA: "zh", languageB: "en")[0]
            expect(t.speaker == "A" && t.sourceLanguage == "zh", "#10 two-lane fusion -> A/zh")
            expect(DialogueTurns.shouldPlayAudio(for: t, lane: 1), "#10 plays lane 1")
        }

        // #11 Same-script pair relative advantage (en <-> fr)
        do {
            let text = "Bonjour, comment allez-vous?"
            let l0 = DialogueUtterance(startMs: 100, source: text, translation: "Hello, how are you?", sourceLanguage: nil, hypotheses: ["fr": 0.55, "en": 0.05])
            let l1 = DialogueUtterance(startMs: 110, source: text, translation: text, sourceLanguage: nil, hypotheses: ["fr": 0.55, "en": 0.05])
            let t = DialogueTurns.align([l0], [l1], languageA: "en", languageB: "fr")[0]
            expect(t.speaker == "B" && t.sourceLanguage == "fr", "#11 en-fr relative advantage -> B/fr")
            expect(t.translation == "Hello, how are you?" && DialogueTurns.shouldPlayAudio(for: t, lane: 0), "#11 plays lane 0")
        }

        // #12 Gemini no-echo (echoTargetLanguage: false) -> T1 tie-breaker
        do {
            let l0 = DialogueUtterance(startMs: 100, source: "今天开会", translation: "", sourceLanguage: nil, hypotheses: ["zh": 0.48, "ja": 0.46])
            let l1 = DialogueUtterance(startMs: 110, source: "今天开会", translation: "今日は会議があります", sourceLanguage: nil, hypotheses: ["zh": 0.48, "ja": 0.46])
            let t = DialogueTurns.align([l0], [l1], languageA: "zh", languageB: "ja")[0]
            expect(t.speaker == "A" && t.sourceLanguage == "zh", "#12 T1 Gemini no-echo -> A/zh")
            expect(t.translation == "今日は会議があります" && DialogueTurns.shouldPlayAudio(for: t, lane: 1), "#12 translation & lane 1")
        }

        // #13 Pure third-party language dual-sided translation (zh <-> ja)
        do {
            let text = "The meeting will start tomorrow morning."
            let l0 = DialogueUtterance(startMs: 100, source: text, translation: "会议将于明天早上开始。", sourceLanguage: nil, hypotheses: ["en": 0.97])
            let l1 = DialogueUtterance(startMs: 110, source: text, translation: "会議は明日の朝始まります。", sourceLanguage: nil, hypotheses: ["en": 0.97])
            let t = DialogueTurns.align([l0], [l1], languageA: "zh", languageB: "ja")[0]
            expect(t.speaker == "unknown" && t.sourceLanguage == "en", "#13 unknown third-party en")
            expect(t.translationA == "会议将于明天早上开始。" && t.translationB == "会議は明日の朝始まります。", "#13 dual translations")
            expect(t.translation == "会议将于明天早上开始。" && t.targetLanguage == "zh", "#13 primary perspective A")
            expect(!DialogueTurns.shouldPlayAudio(for: t), "#13 never plays audio")
            // Also verify fallback to translationB when translationA is empty for unknown.
            let l0Empty = DialogueUtterance(startMs: 100, source: text, translation: "", sourceLanguage: nil, hypotheses: ["en": 0.97])
            let tFallback = DialogueTurns.align([l0Empty], [l1], languageA: "zh", languageB: "ja")[0]
            expect(tFallback.translation == "会議は明日の朝始まります。" && tFallback.targetLanguage == "ja", "#13 fallback to B when A empty")
        }

        // #14 Short utterances & pure digits fallback (zh <-> en)
        do {
            // 14a: "42"
            let tNum = DialogueTurns.align(
                [DialogueUtterance(startMs: 100, source: "42", translation: "四十二", sourceLanguage: nil)],
                [DialogueUtterance(startMs: 110, source: "42", translation: "forty-two", sourceLanguage: nil)],
                languageA: "zh", languageB: "en"
            )[0]
            expect(tNum.speaker == "unknown" && tNum.sourceLanguage == nil, "#14a digits unknown/nil")
            expect(tNum.translationA == "四十二" && tNum.translationB == "forty-two" && tNum.translation == "四十二", "#14a dual translations")
            expect(!DialogueTurns.shouldPlayAudio(for: tNum), "#14a never plays audio")

            // 14b: "Hello" {en: 0.133, nl: 0.107} -> B/en
            let tHello = DialogueTurns.align(
                [DialogueUtterance(startMs: 100, source: "Hello", translation: "你好", sourceLanguage: nil, hypotheses: ["en": 0.133, "nl": 0.107])],
                [DialogueUtterance(startMs: 110, source: "Hello", translation: "Hello", sourceLanguage: nil, hypotheses: ["en": 0.133, "nl": 0.107])],
                languageA: "zh", languageB: "en"
            )[0]
            expect(tHello.speaker == "B" && tHello.sourceLanguage == "en", "#14b short Hello -> B/en")

            // 14c: "Hola" {es: 0.45, en: 0.10} -> unknown (must NOT misclassify as en)
            let tHola = DialogueTurns.align(
                [DialogueUtterance(startMs: 100, source: "Hola", translation: "你好", sourceLanguage: nil, hypotheses: ["es": 0.45, "en": 0.10])],
                [DialogueUtterance(startMs: 110, source: "Hola", translation: "Hello", sourceLanguage: nil, hypotheses: ["es": 0.45, "en": 0.10])],
                languageA: "zh", languageB: "en"
            )[0]
            expect(tHola.speaker == "unknown" && tHola.sourceLanguage == nil, "#14c Hola -> unknown/nil")
            expect(!DialogueTurns.shouldPlayAudio(for: tHola), "#14c never plays audio")
            expect(!DialogueTurns.shouldPlayAudio(for: tHello, lane: 0, allHealthySourcesDone: false), "anti-crosstalk requires allHealthySourcesDone")
        }
    }

    static func testThirdLanguageAndThresholdBoundaries() {
        func check(_ pair: (String, String), _ source: String, _ distribution: [String: Double],
                   _ a: String, _ b: String, _ speaker: String, _ language: String?) {
            let left = DialogueUtterance(startMs: 0, source: source, translation: a, sourceLanguage: nil, hypotheses: distribution)
            let right = DialogueUtterance(startMs: 10, source: source, translation: b, sourceLanguage: nil, hypotheses: distribution)
            let turn = DialogueTurns.align([left], [right], languageA: pair.0, languageB: pair.1)[0]
            expect(turn.speaker == speaker && turn.sourceLanguage == language, "boundary decision for \(source)")
            expect(turn.translationA == a && turn.translationB == b, "keep both translations for \(source)")
            expect(DialogueTurns.playbackLane(for: turn) == (speaker == "A" ? 1 : nil), "audio routing for \(source)")
        }
        check(("zh", "en"), "Hola", ["es": 0.45, "en": 0.10], "你好", "", "unknown", nil)
        check(("zh", "en"), "Hola", ["es": 0.45, "en": 0.10], "你好", "Hola", "unknown", nil)
        check(("zh", "ja"), "Hello", [:], "", "こんにちは", "unknown", nil)
        check(("ja", "en"), "今天天气很好", ["zh": 0.99], "今日はいい天気です", "", "unknown", "zh")
        check(("zh", "en"), "東京", ["ja": 0.99], "东京", "Tokyo", "unknown", "ja")
        check(("en", "fr"), "C++", [:], "C", "langage", "unknown", nil)
        check(("zh", "ja"), "开会", ["zh": 0.42, "ja": 0.34], "", "", "A", "zh")
        check(("zh", "ja"), "开会", ["zh": Double(Float(0.42)), "ja": Double(Float(0.34))], "", "", "A", "zh")
        check(("en", "zh"), "Hello world.", ["zh": 0.308], "", "", "A", "en")
        check(("en", "zh"), "Hello world.", ["fr": 0.308], "", "", "unknown", nil)
    }

    static func testStreamingAndCompletion() {
        func utterance(_ text: String, _ translation: String, sourceDone: Bool = true, done: Bool = true) -> DialogueUtterance {
            DialogueUtterance(startMs: 0, source: text, translation: translation, sourceLanguage: nil,
                              sourceDone: sourceDone, translationDone: done)
        }
        func resolve(_ a: DialogueUtterance, _ b: DialogueUtterance, languageB: String = "ja") -> DialogueTurn {
            DialogueTurns.align([a], [b], languageA: "zh", languageB: languageB)[0]
        }

        // The first empty translation is still streaming. Neither T1 nor T2 can decide yet.
        let right = utterance("今天开会", "今日は会議があります")
        for left in [utterance("今天开会", "", done: false), utterance("今天开会", "今天开会", done: false)] {
            let waiting = resolve(left, right)
            expect(waiting.speaker == "unknown" && !DialogueTurns.shouldPlayAudio(for: waiting), "D4 waits for both translations")
            expect(!waiting.translationADone && waiting.translationBDone, "independent translation completion")
            expect(waiting.translationDone == left.translation.isEmpty, "unknown completion follows the primary translation")
        }
        let final = resolve(utterance("今天开会", ""), right)
        expect(final.speaker == "A" && final.translationDone && final.translationADone && final.translationBDone, "T1 final")
        expect(DialogueTurns.playbackLane(for: final) == 1, "only release receiving audio once T1 settles")

        let partial = resolve(utterance("今天开会", "今天开会", sourceDone: false), utterance("今天开会", "Today", done: false), languageB: "en")
        expect(partial.speaker == "A" && !partial.translationDone, "streaming script prediction follows receiver completion")
        expect(!DialogueTurns.shouldPlayAudio(for: partial), "streaming script prediction cannot release audio")

        let empty = utterance("42", "")
        let waiting = resolve(empty, utterance("42", "", done: false))
        expect(waiting.targetLanguage == nil && !waiting.translationDone, "empty translations wait for both lanes")
        expect(resolve(empty, empty).translationDone, "both empty translations settled")
        let missing = DialogueTurns.align([empty], [], languageA: "zh", languageB: "en")[0]
        expect(missing.translationADone && !missing.translationBDone && !missing.translationDone, "missing translation is not final")

        let blank = DialogueUtterance(startMs: 0, source: " ", translation: "中文", sourceLanguage: "zh")
        let third = DialogueUtterance(startMs: 0, source: "A meeting.", translation: "会議", sourceLanguage: "en")
        let thirdParty = resolve(blank, third)
        expect(thirdParty.source == third.source && thirdParty.sourceLanguage == "en", "empty source cannot bias fused distribution")
        expect(thirdParty.speaker == "unknown" && !DialogueTurns.shouldPlayAudio(for: thirdParty), "third-party speech stays silent")
    }

    /// End-to-end verification using real macOS NLLanguageRecognizer (including non-Latin matrix slicing).
    static func testRealNLLanguageRecognizerEndToEnd() {
        expect(DialogueTurns.detectLanguage("The meeting will start tomorrow morning.") == "en", "real NL pure en")
        expect(DialogueTurns.detectLanguage("今日は駅の近くで友達と会う予定です。") == "ja", "real NL pure ja")
        expect(DialogueTurns.detectLanguage("今天天气很好，我们去公园散步吧。") == "zh", "real NL pure zh")
        expect(DialogueTurns.detectLanguage("42") == nil, "real NL digits -> nil")

        // Real NLLanguageRecognizer on zh-en code-switching (non-Latin slice counters Latin bias).
        for text in [
            "这个 PR 你 review 了吗？",
            "用 Cursor 和 React 改一下这个 API 的 latency",
            "API 的 latency 太高了",
            "把那个 PDF 发我微信",
            "用 React 写页面",
            "把 PDF 发我",
        ] {
            let hyp = DialogueTurns.detectLanguageHypotheses(text)
            let l0 = DialogueUtterance(startMs: 100, source: text, translation: text, sourceLanguage: nil, hypotheses: hyp)
            let l1 = DialogueUtterance(startMs: 110, source: text, translation: "translated", sourceLanguage: nil, hypotheses: hyp)
            let turnZhEn = DialogueTurns.align([l0], [l1], languageA: "zh", languageB: "en")[0]
            expect(turnZhEn.speaker == "A" && turnZhEn.sourceLanguage == "zh", "real NL zh-en '\(text)' -> A/zh (hyp=\(hyp))")
            let turnZhJa = DialogueTurns.align([l0], [l1], languageA: "zh", languageB: "ja")[0]
            expect(turnZhJa.speaker == "A" && turnZhJa.sourceLanguage == "zh", "real NL zh-ja '\(text)' -> A/zh (hyp=\(hyp))")
        }

        // Real NLLanguageRecognizer on ja-en code-switching.
        for text in ["この API のレスポンスが遅い", "React でページを作る"] {
            let hyp = DialogueTurns.detectLanguageHypotheses(text)
            let l0 = DialogueUtterance(startMs: 100, source: text, translation: "中文译文", sourceLanguage: nil, hypotheses: hyp)
            let l1 = DialogueUtterance(startMs: 110, source: text, translation: text, sourceLanguage: nil, hypotheses: hyp)
            let turn = DialogueTurns.align([l0], [l1], languageA: "zh", languageB: "ja")[0]
            expect(turn.speaker == "B" && turn.sourceLanguage == "ja", "real NL zh-ja '\(text)' -> B/ja (hyp=\(hyp))")
        }

        // Real NLLanguageRecognizer on English matrix with Chinese noun counterexample.
        for text in ["I went to 北京 yesterday", "I'm flying to 北京 tomorrow"] {
            let hyp = DialogueTurns.detectLanguageHypotheses(text)
            expect((hyp["en"] ?? 0) >= 0.75, "real NL counterexample '\(text)' keeps high en (hyp=\(hyp))")
            let l0 = DialogueUtterance(startMs: 100, source: text, translation: "我去北京", sourceLanguage: nil, hypotheses: hyp)
            let l1 = DialogueUtterance(startMs: 110, source: text, translation: "北京へ行きます", sourceLanguage: nil, hypotheses: hyp)
            let turnZhEn = DialogueTurns.align([l0], [l1], languageA: "zh", languageB: "en")[0]
            expect(turnZhEn.speaker == "B" && turnZhEn.sourceLanguage == "en", "real NL counterexample zh-en -> B/en")
            let turnZhJa = DialogueTurns.align([l0], [l1], languageA: "zh", languageB: "ja")[0]
            expect(turnZhJa.speaker == "unknown" && turnZhJa.sourceLanguage == "en", "real NL counterexample zh-ja -> unknown/en")
        }
    }
}
