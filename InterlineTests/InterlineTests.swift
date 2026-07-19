import Foundation
import SwiftData
import Testing
@testable import Interline

@MainActor
struct InterlineTests {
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
