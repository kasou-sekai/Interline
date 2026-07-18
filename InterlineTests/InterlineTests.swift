import Foundation
import SwiftData
import Testing
@testable import Interline

@MainActor
struct InterlineTests {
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
