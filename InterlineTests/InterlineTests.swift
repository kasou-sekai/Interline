import Foundation
import SwiftData
import Testing
@testable import Interline

@MainActor
struct InterlineTests {
    @Test
    func testLanguagePickerOptionsIncludeAllSupportedLanguagesInAlphabeticalOrder() {
        #expect(LanguageOption.alphabeticallySorted.map(\.rawValue) == [
            "ar-SA",
            "zh-Hans",
            "zh-Hant",
            "nl-NL",
            "en-US",
            "fr-FR",
            "de-DE",
            "it-IT",
            "ja-JP",
            "ko-KR",
            "pt-BR",
            "es-ES"
        ])
    }

    @Test
    func testStableCaptionSegmenterCombinesShortPhrasesUntilSentenceEnd() {
        var segmenter = StableCaptionSegmenter()

        #expect(segmenter.appendFinalPhrase("Okay,", timestamp: 0, endTimestamp: 0.4).isEmpty)
        #expect(segmenter.appendFinalPhrase("so today we are", timestamp: 0.45, endTimestamp: 0.8).isEmpty)
        var updates = segmenter.appendFinalPhrase("going to finish.", timestamp: 0.82, endTimestamp: 1.3)
        if let update = segmenter.flushTerminalIfNeeded() {
            updates.append(update)
        }

        #expect(updates.map(\.text) == ["Okay, so today we are going to finish."])
        #expect(updates.first?.isFinal == true)
    }

    @Test
    func testStableCaptionSegmenterUsesNaturalPauseAsBoundaryAndFlushesRemainder() {
        var segmenter = StableCaptionSegmenter()

        #expect(segmenter.appendFinalPhrase("The first thought", timestamp: 0, endTimestamp: 0.4).isEmpty)
        let updates = segmenter.appendFinalPhrase("The next thought", timestamp: 1.4, endTimestamp: 1.8)

        #expect(updates.map(\.text) == ["The first thought"])
        #expect(segmenter.flush()?.text == "The next thought")
    }

    @Test
    func testStableCaptionSegmenterSplitsMultipleSentencesWithinOneRecognitionResult() {
        var segmenter = StableCaptionSegmenter()

        var updates = segmenter.appendFinalPhrase(
            "Functional programming values purity. And it avoids hidden state.",
            timestamp: 0,
            endTimestamp: 3
        )

        if let update = segmenter.flushTerminalIfNeeded() {
            updates.append(update)
        }
        #expect(updates.map(\.text) == [
            "Functional programming values purity.",
            "And it avoids hidden state."
        ])
    }

    @Test
    func testStableCaptionSegmenterKeepsSentenceAcrossRecognitionResultBoundary() {
        var segmenter = StableCaptionSegmenter()

        #expect(
            segmenter.appendFinalPhrase(
                "I kept reminding you at the beginning of the",
                timestamp: 0,
                endTimestamp: 2
            ).isEmpty
        )
        #expect(segmenter.appendFinalPhrase(
            "year that equal means equal, right?",
            timestamp: 2.1,
            endTimestamp: 3.5
        ).isEmpty)

        #expect(segmenter.flushTerminalIfNeeded()?.text
            == "I kept reminding you at the beginning of the year that equal means equal, right?")
    }

    @Test
    func testEnglishDoesNotUseTheCJKTwoSecondBufferBoundary() {
        var segmenter = StableCaptionSegmenter(language: .english)
        let first = "The people who are building these systems"
        let second = "will need to understand how they behave"
        let third = "in the real world."

        #expect(segmenter.appendFinalPhrase(
            first,
            timestamp: 0,
            endTimestamp: 1.5
        ).isEmpty)
        #expect(segmenter.appendFinalPhrase(
            second,
            timestamp: 1.55,
            endTimestamp: 2.6
        ).isEmpty)
        #expect(segmenter.appendFinalPhrase(
            third,
            timestamp: 2.65,
            endTimestamp: 3.3
        ).isEmpty)

        #expect(segmenter.flushTerminalIfNeeded()?.text
            == "\(first) \(second) \(third)")
    }

    @Test
    func testStableCaptionSegmenterWaitsBeforeFinalizingAShortPunctuatedFragment() {
        var segmenter = StableCaptionSegmenter()

        #expect(
            segmenter.appendFinalPhrase(
                "The question.",
                timestamp: 0,
                endTimestamp: 0.3
            ).isEmpty
        )
        #expect(segmenter.hasTerminalAwaitingConfirmation)
        #expect(segmenter.appendFinalPhrase(
            "I ask every client is important.",
            timestamp: 0.35,
            endTimestamp: 1.4
        ).isEmpty)
        #expect(segmenter.flushTerminalIfNeeded()?.text == "The question I ask every client is important.")
    }

    @Test
    func testStableCaptionSegmenterPreservesRecognitionQualityMetadata() {
        var segmenter = StableCaptionSegmenter()

        _ = segmenter.appendFinalPhrase(
            "This sentence has enough words.",
            timestamp: 0,
            endTimestamp: 1,
            confidence: 0.42,
            alternatives: ["This sentence has a few words."]
        )
        let update = segmenter.flushTerminalIfNeeded()

        #expect(update?.confidence == 0.42)
        #expect(update?.alternatives == ["This sentence has a few words."])
    }

    @Test
    func testStableCaptionSegmenterMergesLowercaseContinuationAfterFalsePeriod() {
        var segmenter = StableCaptionSegmenter()

        #expect(segmenter.appendFinalPhrase(
            "They can now offload the data.",
            timestamp: 0,
            endTimestamp: 3
        ).isEmpty)
        #expect(segmenter.appendFinalPhrase(
            "analysis to the chatbot.",
            timestamp: 3.1,
            endTimestamp: 5
        ).isEmpty)

        #expect(segmenter.flushTerminalIfNeeded()?.text == "They can now offload the data analysis to the chatbot.")
    }

    @Test
    func testStableCaptionSegmenterAllowsAFullSentenceUpToConfiguredLimit() {
        var segmenter = StableCaptionSegmenter()
        let longClause = Array(repeating: "word", count: 74).joined(separator: " ")

        #expect(segmenter.appendFinalPhrase(longClause, timestamp: 0, endTimestamp: 19.5).isEmpty)
        #expect(segmenter.appendFinalPhrase("ends.", timestamp: 19.6, endTimestamp: 20).map(\.text)
            == ["\(longClause) ends."])
    }

    @Test
    func testChineseFinalPhrasesUseQuietWindowInsteadOfEnglishSentenceHeuristics() {
        var segmenter = StableCaptionSegmenter(language: .simplifiedChinese)

        let updates = segmenter.appendFinalPhrase(
            "我们今天讨论离线字幕的速度",
            timestamp: 0,
            endTimestamp: 1.2
        )

        #expect(updates.isEmpty)
        #expect(segmenter.hasTerminalAwaitingConfirmation)
        #expect(segmenter.flushTerminalIfNeeded()?.text == "我们今天讨论离线字幕的速度")
    }

    @Test
    func testJapaneseFinalPhrasesUseQuietWindowInsteadOfEnglishSentenceHeuristics() {
        var segmenter = StableCaptionSegmenter(language: .japanese)

        let updates = segmenter.appendFinalPhrase(
            "今日は字幕の速度について話します",
            timestamp: 0,
            endTimestamp: 1.2
        )

        #expect(updates.isEmpty)
        #expect(segmenter.hasTerminalAwaitingConfirmation)
        #expect(segmenter.flushTerminalIfNeeded()?.text == "今日は字幕の速度について話します")
    }

    @Test
    func testShortJapaneseFinalTokenStaysBufferedUntilItCanFormACaption() {
        var segmenter = StableCaptionSegmenter(language: .japanese)

        #expect(segmenter.appendFinalPhrase("はい", timestamp: 0, endTimestamp: 0.1).isEmpty)
        #expect(!segmenter.hasTerminalAwaitingConfirmation)
        var updates = segmenter.appendFinalPhrase(
            "、この塗装は事故機の塗装ではありません。",
            timestamp: 0.2,
            endTimestamp: 1.5
        )
        if let update = segmenter.flushTerminalIfNeeded() {
            updates.append(update)
        }

        #expect(updates.map(\.text) == ["はい、この塗装は事故機の塗装ではありません。"])
    }

    @Test
    func testShortCJKFinalHasABoundedQuietWindow() {
        var segmenter = StableCaptionSegmenter(language: .simplifiedChinese)

        #expect(segmenter.appendFinalPhrase(
            "你好",
            timestamp: 0,
            endTimestamp: 0.3
        ).isEmpty)
        #expect(!segmenter.hasTerminalAwaitingConfirmation)
        #expect(segmenter.pendingConfirmationGrace != nil)
        #expect(segmenter.flushPendingIfNeeded()?.text == "你好")
    }

    @Test
    func testJapaneseKeepsANaturalSentenceWholeBelowItsHardReadingLimit() {
        var segmenter = StableCaptionSegmenter(language: .japanese)
        let sentence = "ラミア航空二九三三はボリビアからコロンビアのリオネグロへ飛行します。"

        var updates = segmenter.appendFinalPhrase(
            sentence,
            timestamp: 0,
            endTimestamp: 3
        )
        if let update = segmenter.flushTerminalIfNeeded() {
            updates.append(update)
        }

        #expect(updates.map(\.text) == [sentence])
    }

    @Test
    func testJapaneseQuestionEndingDoesNotBecomeASeparateCaption() {
        var segmenter = StableCaptionSegmenter(language: .japanese)
        let prefix = "君が目のせた光の影がどんな"

        #expect(segmenter.appendFinalPhrase(
            prefix,
            timestamp: 0,
            endTimestamp: 1.4
        ).isEmpty)
        #expect(segmenter.appendFinalPhrase(
            "か。",
            timestamp: 1.45,
            endTimestamp: 1.7
        ).isEmpty)
        #expect(segmenter.flushTerminalIfNeeded()?.text == "\(prefix)か。")
    }

    @Test
    func testJapaneseHardLimitWaitsForLookaheadBeforeSplittingAWord() {
        var segmenter = StableCaptionSegmenter(language: .japanese)
        let firstFragment = String(repeating: "これは", count: 8)
        let secondFragment = String(repeating: "あれは", count: 6) + "感"
        let prefix = firstFragment + secondFragment

        #expect(prefix.count > 42)
        #expect(segmenter.appendFinalPhrase(
            firstFragment,
            timestamp: 0,
            endTimestamp: 1.5
        ).isEmpty)
        #expect(segmenter.appendFinalPhrase(
            secondFragment,
            timestamp: 1.55,
            endTimestamp: 3
        ).isEmpty)
        #expect(segmenter.appendFinalPhrase(
            "情を知ってしまった。",
            timestamp: 3.05,
            endTimestamp: 4
        ).isEmpty)
        #expect(segmenter.flushTerminalIfNeeded()?.text == "\(prefix)情を知ってしまった。")
    }

    @Test
    func testJapaneseVerbEndingStaysWithItsFollowingConjugation() {
        var segmenter = StableCaptionSegmenter(language: .japanese)
        let prefix = "窓に飾った映画をなぞって一人で家を旅し"

        #expect(segmenter.appendFinalPhrase(
            prefix,
            timestamp: 0,
            endTimestamp: 1.8
        ).isEmpty)
        #expect(segmenter.appendFinalPhrase(
            "て、そして",
            timestamp: 1.85,
            endTimestamp: 2.2
        ).isEmpty)
        #expect(segmenter.flushPendingIfNeeded()?.text == "\(prefix)て、そして")
    }

    @Test
    func testBufferedSpeechStartsANewCaptionAfterTwoSeconds() {
        var segmenter = StableCaptionSegmenter(language: .japanese)
        let first = "いつもと同じスペースで歩く"

        #expect(segmenter.appendFinalPhrase(
            first,
            timestamp: 0,
            endTimestamp: 1.2
        ).isEmpty)
        let updates = segmenter.appendFinalPhrase(
            "街に二人の影が並ぶ",
            timestamp: 1.25,
            endTimestamp: 2.05
        )

        #expect(updates.map(\.text) == [first])
        #expect(segmenter.flushPendingIfNeeded()?.text == "街に二人の影が並ぶ")
    }

    @Test
    func testTwoSecondBufferTimeoutStillWaitsForASafeJapaneseBoundary() {
        var segmenter = StableCaptionSegmenter(language: .japanese)
        let prefix = "窓に飾った映画をなぞって一人で家を旅し"

        #expect(segmenter.appendFinalPhrase(
            prefix,
            timestamp: 0,
            endTimestamp: 1.8
        ).isEmpty)
        #expect(segmenter.appendFinalPhrase(
            "て、そして",
            timestamp: 1.85,
            endTimestamp: 2.15
        ).isEmpty)
        let updates = segmenter.appendFinalPhrase(
            "次の景色を見る",
            timestamp: 2.2,
            endTimestamp: 2.8
        )

        #expect(updates.map(\.text) == ["\(prefix)て、そして"])
        #expect(segmenter.flushPendingIfNeeded()?.text == "次の景色を見る")
    }

    @Test
    func testLongChineseSentencePrefersNativeClausePunctuationWhenItMustSplit() {
        var segmenter = StableCaptionSegmenter(language: .simplifiedChinese)
        let sentence = "我们先检查实时识别的稳定性，然后根据语言特点调整词语边界，最后再验证每一个完整句子的显示效果。"

        var updates = segmenter.appendFinalPhrase(sentence, timestamp: 0, endTimestamp: 5)
        if let update = segmenter.flushTerminalIfNeeded() {
            updates.append(update)
        }

        #expect(updates.count >= 2)
        #expect(updates.dropLast().allSatisfy { $0.text.last == "，" })
        #expect(updates.map(\.text).joined() == sentence)
    }

    @Test
    func testSingleLongChineseAnalyzerResultIsSplitByItsAudioDuration() {
        var segmenter = StableCaptionSegmenter(language: .simplifiedChinese)
        let phrase = "我们挑出了四个典型的短板和大家聊一聊有两个是物理层面的两个是手机软硬件本身层面的"

        var updates = segmenter.appendFinalPhrase(
            phrase,
            timestamp: 0,
            endTimestamp: 7
        )
        if let update = segmenter.flushPendingIfNeeded() {
            updates.append(update)
        }

        #expect(updates.count >= 3)
        #expect(updates.map(\.text).joined() == phrase)
        #expect(updates.allSatisfy {
            $0.text.lazy.filter { $0.isLetter || $0.isNumber }.count >= 6
        })
        #expect(!updates.contains { $0.text == "的" || $0.text == "的。" })
    }

    @Test
    func testChineseHardLimitWaitsForATinyGrammaticalEnding() {
        var segmenter = StableCaptionSegmenter(language: .simplifiedChinese)
        let first = "我们挑出了四个典型的短板和大家聊一聊"
        let second = "有两个是物理层面的两个是手机软硬件本身层面"

        #expect(segmenter.appendFinalPhrase(
            first,
            timestamp: 0,
            endTimestamp: 0.7
        ).isEmpty)
        #expect(segmenter.appendFinalPhrase(
            second,
            timestamp: 0.75,
            endTimestamp: 1.5
        ).isEmpty)
        #expect(segmenter.appendFinalPhrase(
            "的。",
            timestamp: 1.55,
            endTimestamp: 1.8
        ).isEmpty)

        #expect(segmenter.flushTerminalIfNeeded()?.text == "\(first)\(second)的。")
    }

    @Test
    func testKoreanRecognitionPhrasesKeepTheirWordBoundarySpace() {
        var segmenter = StableCaptionSegmenter(language: .korean)

        #expect(segmenter.appendFinalPhrase(
            "오늘은 자막 품질을",
            timestamp: 0,
            endTimestamp: 0.8
        ).isEmpty)
        #expect(segmenter.appendFinalPhrase(
            "개선하고 있습니다",
            timestamp: 0.85,
            endTimestamp: 1.5
        ).isEmpty)

        #expect(segmenter.flushTerminalIfNeeded()?.text == "오늘은 자막 품질을 개선하고 있습니다")
    }

    @Test
    func testArabicRecognitionPhrasesKeepTheirWordBoundarySpace() {
        var segmenter = StableCaptionSegmenter(language: .arabic)

        #expect(segmenter.appendFinalPhrase(
            "نحن نحسن عرض",
            timestamp: 0,
            endTimestamp: 0.8
        ).isEmpty)
        #expect(segmenter.appendFinalPhrase(
            "النص العربي الآن",
            timestamp: 0.85,
            endTimestamp: 1.5
        ).isEmpty)

        #expect(segmenter.flushTerminalIfNeeded()?.text == "نحن نحسن عرض النص العربي الآن")
    }

    @Test
    func testChineseTerminalPunctuationSeparatesConsecutiveRecognizerResults() {
        var segmenter = StableCaptionSegmenter(language: .simplifiedChinese)

        #expect(segmenter.appendFinalPhrase(
            "这是第一句话。",
            timestamp: 0,
            endTimestamp: 0.8
        ).isEmpty)
        let updates = segmenter.appendFinalPhrase(
            "这是第二句话。",
            timestamp: 0.85,
            endTimestamp: 1.6
        )

        #expect(updates.map(\.text) == ["这是第一句话。"])
        #expect(segmenter.flushTerminalIfNeeded()?.text == "这是第二句话。")
    }

    @Test
    func testFrenchSentenceTokenizerDoesNotSplitAfterAnAbbreviation() {
        var segmenter = StableCaptionSegmenter(language: .french)

        var updates = segmenter.appendFinalPhrase(
            "Nous parlons avec M. Dupont. Il arrive demain.",
            timestamp: 0,
            endTimestamp: 3
        )
        if let update = segmenter.flushTerminalIfNeeded() {
            updates.append(update)
        }

        #expect(updates.map(\.text) == [
            "Nous parlons avec M. Dupont.",
            "Il arrive demain."
        ])
    }

    @Test
    func testFrenchApostropheDoesNotGainASpaceAcrossRecognitionPhrases() {
        var segmenter = StableCaptionSegmenter(language: .french)

        #expect(segmenter.appendFinalPhrase(
            "C’est l’",
            timestamp: 0,
            endTimestamp: 0.4
        ).isEmpty)
        #expect(segmenter.appendFinalPhrase(
            "heure de commencer.",
            timestamp: 0.45,
            endTimestamp: 1.2
        ).isEmpty)

        #expect(segmenter.flushTerminalIfNeeded()?.text == "C’est l’heure de commencer.")
    }

    @Test
    func testProvisionalCaptionIncludesBufferedFinalPrefix() {
        var segmenter = StableCaptionSegmenter(language: .simplifiedChinese)
        #expect(segmenter.appendFinalPhrase(
            "我们今天讨论",
            timestamp: 0,
            endTimestamp: 0.8
        ).isEmpty)
        let provisional = TranscriptionUpdate(
            segmentKey: 900,
            timestamp: 0.9,
            text: "字幕质量",
            isFinal: false
        )

        let combined = segmenter.includingPendingPrefix(in: provisional)
        #expect(combined.text == "我们今天讨论字幕质量")
        #expect(combined.timestamp == 0)
    }

    @Test
    func testProvisionalCJKCaptionPublishesTheFirstFastHypothesis() {
        var stabilizer = ProvisionalCaptionStabilizer(language: .japanese)
        let agreed = "ラミア航空二九三三は"

        let firstPreview = stabilizer.append(
            agreed,
            timestamp: 1,
            confidence: nil,
            alternatives: []
        )
        #expect(firstPreview?.text == agreed)
        let preview = stabilizer.append(
            "\(agreed)ボリビアから飛行します",
            timestamp: 1,
            confidence: 0.9,
            alternatives: []
        )

        #expect(preview?.text == "\(agreed)ボリビアから飛行します")
        #expect(preview?.isFinal == false)
    }

    @Test
    func testJapanesePreviewAssemblerKeepsFinalizedPrefixAcrossAudioRanges() {
        var assembler = ProvisionalTranscriptAssembler(language: .japanese)

        #expect(assembler.append(
            "今日は",
            timestamp: 0,
            endTimestamp: 0.8,
            isFinal: true
        )?.text == "今日は")
        #expect(assembler.append(
            "良い天気です",
            timestamp: 0.82,
            endTimestamp: 1.8,
            isFinal: false
        )?.text == "今日は良い天気です")

        let remaining = assembler.advanceFinalizedThrough(0.8)
        #expect(remaining?.text == "良い天気です")
        #expect(remaining?.timestamp == 0.82)
    }

    @Test
    func testJapanesePreviewAssemblerRemovesFuzzyDuplicateOfAccurateCaption() {
        var assembler = ProvisionalTranscriptAssembler(language: .japanese)
        let accurate = "思い出の中に折れる前にこの場所でさよなら。"
        let preview = "。思い出の中に溺れる前に、この場所でさよなら。"

        #expect(assembler.append(
            preview,
            timestamp: 0,
            endTimestamp: 4.2,
            isFinal: false
        ) != nil)

        #expect(assembler.advanceFinalizedThrough(
            4,
            matching: accurate
        ) == nil)
    }

    @Test
    func testJapanesePreviewReconciliationKeepsOnlyTheNewTail() {
        var assembler = ProvisionalTranscriptAssembler(language: .japanese)
        let accurate = "思い出の中に折れる前にこの場所でさよなら。"
        let preview = "思い出の中に溺れる前に、この場所でさよなら。次の歌詞が始まる"

        #expect(assembler.append(
            preview,
            timestamp: 0,
            endTimestamp: 5,
            isFinal: false
        ) != nil)

        let remaining = assembler.advanceFinalizedThrough(4, matching: accurate)
        #expect(remaining?.text == "次の歌詞が始まる")
        #expect(remaining?.timestamp == 4)
    }

    @Test
    func testJapanesePreviewReconciliationDoesNotRemoveALaterRepeatedLine() {
        var assembler = ProvisionalTranscriptAssembler(language: .japanese)
        let repeated = "この場所でさよなら。"

        #expect(assembler.append(
            repeated,
            timestamp: 4.5,
            endTimestamp: 5.5,
            isFinal: false
        ) != nil)

        #expect(assembler.advanceFinalizedThrough(
            4,
            matching: repeated
        )?.text == repeated)
    }

    @Test
    func testChinesePreviewAssemblerWrapsWithoutDroppingText() {
        var assembler = ProvisionalTranscriptAssembler(language: .simplifiedChinese)
        let text = "我们正在测试一段持续增长的中文实时字幕确保它不会挤成难以阅读的一大块文字"

        let snapshot = assembler.append(
            text,
            timestamp: 0,
            endTimestamp: 3,
            isFinal: false
        )

        #expect(snapshot?.text.contains("\n") == true)
        #expect(snapshot?.text.replacingOccurrences(of: "\n", with: "") == text)
    }

    @Test
    func testChineseLongPreviewBecomesSeveralPersistentDisplayRows() {
        let text = "我们挑出了四个典型的短板和大家聊一聊有两个是物理层面的两个是手机软硬件本身层面的"
        let chunks = ProvisionalDisplayChunker.chunks(
            in: text,
            language: .simplifiedChinese
        )

        #expect(chunks.count >= 2)
        #expect(chunks.joined() == text)
        #expect(chunks.allSatisfy { $0.count <= 22 })
    }

    @Test
    func testJapanesePreviewDisplayRowsPreserveWordsAndAllText() {
        let text = "君が持ってきた漫画をくれて知らない名前の花、今日はまだ来ないかな初めての感情を知ってしまった。"
        let chunks = ProvisionalDisplayChunker.chunks(
            in: text,
            language: .japanese
        )
        let joined = chunks.joined()

        #expect(chunks.count >= 2)
        #expect(joined == text)
        #expect(!chunks.contains("感"))
        #expect(!chunks.contains("情を知ってしまった。"))
    }

    @Test
    func testJapanesePreviewWrapDoesNotSplitAWordOrOrphanItsEnding() {
        var assembler = ProvisionalTranscriptAssembler(language: .japanese)
        let text = "君が持ってきた漫画をくれて知らない名前の花、今日はまだ来ないかな初めての感情を知ってしまった。"

        let snapshot = assembler.append(
            text,
            timestamp: 0,
            endTimestamp: 4,
            isFinal: false
        )
        let displayed = snapshot?.text ?? ""

        #expect(displayed.contains("\n"))
        #expect(displayed.replacingOccurrences(of: "\n", with: "") == text)
        #expect(!displayed.contains("感\n情"))
        #expect(!displayed.contains("どんな\nか"))
    }

    @Test
    func testChineseStableCaptionFlushesAtPreferredLengthBeforeAppendingMore() {
        var segmenter = StableCaptionSegmenter(language: .simplifiedChinese)
        let first = "我们今天讨论实时字幕应该更快地显示并及时完成精确分句"

        #expect(segmenter.appendFinalPhrase(
            first,
            timestamp: 0,
            endTimestamp: 2
        ).isEmpty)
        let updates = segmenter.appendFinalPhrase(
            "接下来继续测试新的内容",
            timestamp: 2.05,
            endTimestamp: 3
        )

        #expect(updates.map(\.text) == [first])
        #expect(segmenter.flushPendingIfNeeded()?.text == "接下来继续测试新的内容")
    }

    @Test
    func testSingleChineseWordAppearsWithoutWaitingForAgreement() {
        var stabilizer = ProvisionalCaptionStabilizer(language: .simplifiedChinese)

        let preview = stabilizer.append(
            "你好",
            timestamp: 0,
            confidence: nil,
            alternatives: []
        )

        #expect(preview?.text == "你好")
        #expect(preview?.isFinal == false)
    }

    @Test
    func testCJKLanguagesSelectIncrementalDictationPreview() {
        #expect(LanguageOption.simplifiedChinese.prefersIncrementalDictationPreview)
        #expect(LanguageOption.traditionalChinese.prefersIncrementalDictationPreview)
        #expect(LanguageOption.japanese.prefersIncrementalDictationPreview)
        #expect(LanguageOption.korean.prefersIncrementalDictationPreview)
        #expect(!LanguageOption.english.prefersIncrementalDictationPreview)
        #expect(!LanguageOption.french.prefersIncrementalDictationPreview)
    }

    @Test
    func testChineseAndJapaneseConfirmFromFastDictation() {
        #expect(LanguageOption.simplifiedChinese.confirmsFromFastDictation)
        #expect(LanguageOption.traditionalChinese.confirmsFromFastDictation)
        #expect(LanguageOption.japanese.confirmsFromFastDictation)
        #expect(!LanguageOption.korean.confirmsFromFastDictation)
        #expect(!LanguageOption.english.confirmsFromFastDictation)
    }

    @Test
    func testProvisionalTranslationPolicyStartsQuicklyAndThenThrottles() {
        let now = Date(timeIntervalSince1970: 100)

        #expect(!ProvisionalTranslationPolicy.isReady("你"))
        #expect(ProvisionalTranslationPolicy.isReady("你好"))
        #expect(ProvisionalTranslationPolicy.isReady("hello"))
        #expect(ProvisionalTranslationPolicy.delayMilliseconds(
            lastEnqueue: nil,
            now: now
        ) == 180)

        let throttledDelay = ProvisionalTranslationPolicy.delayMilliseconds(
            lastEnqueue: now.addingTimeInterval(-0.2),
            now: now
        )
        #expect((249...250).contains(throttledDelay))
        #expect(ProvisionalTranslationPolicy.delayMilliseconds(
            lastEnqueue: now.addingTimeInterval(-1),
            now: now
        ) == 0)
    }

    @Test
    func testProvisionalCaptionDoesNotPublishAPartialSpaceDelimitedWord() {
        var stabilizer = ProvisionalCaptionStabilizer(language: .french)

        #expect(stabilizer.append(
            "bonjour tout le mon",
            timestamp: 1,
            confidence: nil,
            alternatives: []
        ) == nil)
        let preview = stabilizer.append(
            "bonjour tout le monde entier",
            timestamp: 1,
            confidence: nil,
            alternatives: []
        )

        #expect(preview?.text == "bonjour tout le")
    }

    @Test
    func testProvisionalCaptionHandlesAHypothesisThatShortensInsideAWord() {
        var stabilizer = ProvisionalCaptionStabilizer(language: .french)

        #expect(stabilizer.append(
            "bonjour tout le monde",
            timestamp: 1,
            confidence: nil,
            alternatives: []
        ) == nil)
        let preview = stabilizer.append(
            "bonjour tout le mon",
            timestamp: 1,
            confidence: nil,
            alternatives: []
        )

        #expect(preview?.text == "bonjour tout le")
    }

    @Test
    func testAIRefinementPolicyMapsContinuousSliderToFrequencyAndContext() {
        guard case .off = AIRefinementPolicy(level: 0).kind else {
            Issue.record("Zero must disable AI refinement")
            return
        }
        guard case .lowConfidence = AIRefinementPolicy(level: 15).kind else {
            Issue.record("Low slider values should refine only uncertain captions")
            return
        }
        guard case .periodic(let sentenceInterval, let wordInterval) = AIRefinementPolicy(level: 45).kind else {
            Issue.record("Middle slider values should use periodic refinement")
            return
        }
        #expect(sentenceInterval >= 2 && sentenceInterval <= 7)
        #expect(wordInterval >= 30 && wordInterval <= 72)
        #expect(AIRefinementPolicy(level: 45).batchesCompletedIntervals)
        #expect(!AIRefinementPolicy(level: 70).batchesCompletedIntervals)
        #expect(AIRefinementPolicy(level: 70).contextCount == 2)
        #expect(AIRefinementPolicy(level: 100).contextCount == 8)
        #expect(ContextualTranslationRefiner.maximumContextItems == 8)
    }

    @Test
    func testAIRefinementQueueCollapsesToThreeNewestSentencesAtTwelve() {
        #expect(AIRefinementQueuePolicy.cleanupThreshold == 12)
        #expect(AIRefinementQueuePolicy.retainedSentenceCount == 3)
        #expect(AIRefinementQueuePolicy.removalCount(
            pendingSentenceCount: 10,
            incomingSentenceCount: 1
        ) == 0)
        #expect(AIRefinementQueuePolicy.removalCount(
            pendingSentenceCount: 11,
            incomingSentenceCount: 1
        ) == 9)
        #expect(AIRefinementQueuePolicy.removalCount(
            pendingSentenceCount: 10,
            incomingSentenceCount: 5
        ) == 12)
    }

    @Test
    func testSessionTermMemoryConfirmsOnlyRepeatedHighConfidenceTerms() {
        var memory = SessionTermMemory()

        _ = memory.observe(text: "Alice Johnson joined the BBC programme.", confidence: 0.96)
        #expect(memory.confirmedTerms.isEmpty)
        _ = memory.observe(text: "Alice Johnson returned to the BBC programme.", confidence: 0.94)

        #expect(memory.confirmedTerms.contains("Alice Johnson"))
        #expect(memory.confirmedTerms.contains("BBC"))
    }

    @Test
    func testInterruptedSessionRecoveryFinalizesDurationAndTranslationStates() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let startedAt = Date(timeIntervalSince1970: 1_000)
        let session = SessionRecord(
            title: "Interrupted",
            startedAt: startedAt,
            sourceLanguage: .english,
            targetLanguage: .simplifiedChinese
        )
        let queued = CaptionRecord(
            timestamp: 12,
            sourceText: "Hello",
            orderIndex: 0,
            session: session
        )
        let draft = CaptionRecord(
            timestamp: 27,
            sourceText: "How are you?",
            translatedText: "你好吗？",
            translationState: .refining,
            orderIndex: 1,
            session: session
        )
        context.insert(session)
        context.insert(queued)
        context.insert(draft)
        try context.save()

        let count = try InterruptedSessionRecovery.recover(
            in: context,
            startedBefore: startedAt.addingTimeInterval(100)
        )

        #expect(count == 1)
        #expect(abs(session.duration - 27) < 0.001)
        #expect(queued.translationState == .failed)
        #expect(queued.translatedText == String(localized: "Translation failed"))
        #expect(draft.translationState == .unrefined)
        #expect(draft.translatedText == "你好吗？")
    }

    @Test
    func testRecoveryDoesNotTouchConversationStartedAfterCutoff() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let startedAt = Date(timeIntervalSince1970: 2_000)
        let session = SessionRecord(
            title: "Current",
            startedAt: startedAt,
            sourceLanguage: .english,
            targetLanguage: .simplifiedChinese
        )
        context.insert(session)
        try context.save()

        let count = try InterruptedSessionRecovery.recover(
            in: context,
            startedBefore: startedAt.addingTimeInterval(-1)
        )

        #expect(count == 0)
        #expect(session.endedAt == nil)
    }

    @Test
    func testTranscriptExporterUsesCaptionOrderInsteadOfRelationshipOrder() throws {
        let session = SessionRecord(
            title: "Export",
            startedAt: Date(timeIntervalSince1970: 3_000),
            endedAt: Date(timeIntervalSince1970: 3_010),
            sourceLanguage: .english,
            targetLanguage: .simplifiedChinese
        )
        let second = CaptionRecord(
            timestamp: 2,
            sourceText: "Second",
            translatedText: "第二",
            translationState: .refined,
            orderIndex: 1,
            session: session
        )
        let first = CaptionRecord(
            timestamp: 1,
            sourceText: "First",
            translatedText: "第一",
            translationState: .refined,
            orderIndex: 0,
            session: session
        )
        session.captions = [second, first]

        let text = TranscriptExporter.plainText(for: session)

        let firstIndex = try #require(text.range(of: "First")?.lowerBound)
        let secondIndex = try #require(text.range(of: "Second")?.lowerBound)
        #expect(firstIndex < secondIndex)
    }

    @Test
    func testTranscriptExporterIncludesConversationSummary() {
        let session = SessionRecord(
            title: "Planning the launch",
            sourceLanguage: .english,
            targetLanguage: .simplifiedChinese,
            summary: "The team agreed to launch on Friday and review metrics on Monday."
        )

        #expect(TranscriptExporter.plainText(for: session).contains(session.summary))
        #expect(TranscriptExporter.markdown(for: session).contains(session.summary))
    }

    @Test
    func testConversationSummaryInputUsesOnlyTargetLanguageText() {
        let transcript = ConversationSummarizer.targetLanguageTranscript(from: [
            ConversationTranscriptItem(source: "Discuss the launch date.", translation: "讨论发布日期。"),
            ConversationTranscriptItem(source: "This source has no translation.", translation: "  "),
            ConversationTranscriptItem(source: "Launch on Friday.", translation: "星期五发布。")
        ])

        #expect(transcript == [
            "[1] 讨论发布日期。",
            "[2] 星期五发布。"
        ])
        #expect(!transcript.joined().contains("launch"))
    }

    @Test
    func testSubtitleExporterUsesSRTTimestampsAndCaptionOrder() {
        let session = SessionRecord(
            title: "Subtitles",
            startedAt: Date(timeIntervalSince1970: 1_000),
            endedAt: Date(timeIntervalSince1970: 1_010),
            sourceLanguage: .english,
            targetLanguage: .simplifiedChinese
        )
        session.captions = [
            CaptionRecord(
                timestamp: 2.5,
                sourceText: "Second",
                translatedText: "第二",
                orderIndex: 1,
                session: session
            ),
            CaptionRecord(
                timestamp: 1,
                sourceText: "First",
                translatedText: "第一",
                orderIndex: 0,
                session: session
            )
        ]

        let srt = TranscriptExporter.subtitles(for: session)

        #expect(srt.contains("00:00:01,000 --> 00:00:02,499"))
        #expect(srt.contains("00:00:02,500 --> 00:00:10,000"))
        #expect(srt.range(of: "First")!.lowerBound < srt.range(of: "Second")!.lowerBound)
    }

    @Test
    func testSessionDurationPrefersCapturedAudioTimeOverWallClockTime() {
        let session = SessionRecord(
            title: "Paused conversation",
            startedAt: Date(timeIntervalSince1970: 1_000),
            endedAt: Date(timeIntervalSince1970: 1_100),
            sourceLanguage: .english,
            targetLanguage: .simplifiedChinese,
            capturedDuration: 42.5
        )

        #expect(session.duration == 42.5)
    }

    @Test
    func testAIRefinementRejectsChineseOutputForEnglishTarget() {
        #expect(
            !ContextualTranslationRefiner.isLanguageConsistent(
                "这仍然是中文",
                draft: "This should be English.",
                targetLanguage: .english
            )
        )
        #expect(
            ContextualTranslationRefiner.isLanguageConsistent(
                "This is natural English.",
                draft: "This is English.",
                targetLanguage: .english
            )
        )
    }

    @Test
    func testAIRefinementKeepsProperNamesAlreadyPresentInEnglishDraft() {
        #expect(
            ContextualTranslationRefiner.isLanguageConsistent(
                "张伟 will join us tomorrow.",
                draft: "张伟 will join tomorrow.",
                targetLanguage: .english
            )
        )
    }

    @Test
    func testAIRefinementRejectsEnglishOutputForChineseTarget() {
        #expect(
            !ContextualTranslationRefiner.isLanguageConsistent(
                "This is still English.",
                draft: "这应该是中文。",
                targetLanguage: .simplifiedChinese
            )
        )
        #expect(
            ContextualTranslationRefiner.isLanguageConsistent(
                "这是自然的中文。",
                draft: "这是中文。",
                targetLanguage: .simplifiedChinese
            )
        )
    }

    @Test
    func testPreviousRevisionCannotDuplicateCurrentSentence() {
        #expect(
            !ContextualTranslationRefiner.isSafePreviousRevision(
                "I will leave tomorrow.",
                currentTranslation: "I will leave tomorrow.",
                previousTranslation: "I was thinking about the schedule.",
                otherTranslations: [],
                targetLanguage: .english
            )
        )
        #expect(
            !ContextualTranslationRefiner.isSafePreviousRevision(
                "About the schedule, I will leave tomorrow.",
                currentTranslation: "I will leave tomorrow.",
                previousTranslation: "We talked about the schedule.",
                otherTranslations: [],
                targetLanguage: .english
            )
        )
        #expect(
            !ContextualTranslationRefiner.isSafePreviousRevision(
                "We will arrive tomorrow.",
                currentTranslation: "We will arrive tomorrow, so please wait for us.",
                previousTranslation: "They will arrive tomorrow.",
                otherTranslations: [],
                targetLanguage: .english
            )
        )
    }

    @Test
    func testPreviousRevisionAllowsConservativeContextCorrection() {
        #expect(
            ContextualTranslationRefiner.isSafePreviousRevision(
                "He will arrive tomorrow.",
                currentTranslation: "Let's meet him at the station.",
                previousTranslation: "Will arrive tomorrow.",
                otherTranslations: ["The train is on time."],
                targetLanguage: .english
            )
        )
    }

    @Test
    func testPreviousRevisionRejectsUnrelatedRewriteAndHistoryDuplicate() {
        #expect(
            !ContextualTranslationRefiner.isSafePreviousRevision(
                "The weather is beautiful today.",
                currentTranslation: "Let's meet him at the station.",
                previousTranslation: "He will arrive tomorrow.",
                otherTranslations: [],
                targetLanguage: .english
            )
        )
        #expect(
            !ContextualTranslationRefiner.isSafePreviousRevision(
                "The train is on time.",
                currentTranslation: "Let's meet him at the station.",
                previousTranslation: "He will arrive tomorrow.",
                otherTranslations: ["The train is on time."],
                targetLanguage: .english
            )
        )
    }

    private func makeContainer() throws -> ModelContainer {
        let schema = Schema([SessionRecord.self, CaptionRecord.self])
        let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        return try ModelContainer(for: schema, configurations: [configuration])
    }
}
