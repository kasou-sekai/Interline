import Foundation
import Observation

nonisolated struct OnboardingBenchmarkSentenceResult: Identifiable, Sendable {
    let id: Int
    let source: String
    let translation: String
    let elapsedSeconds: TimeInterval
}

nonisolated enum AIIntensityRecommendation {
    static let normalSpeakingWordsPerMinute = 150.0

    static func level(elapsedSeconds: TimeInterval, wordCount: Int) -> Int {
        guard wordCount > 0 else { return 0 }
        let speakingSeconds = Double(wordCount) / normalSpeakingWordsPerMinute * 60
        let responseToSpeechRatio = elapsedSeconds / speakingSeconds
        return switch responseToSpeechRatio {
        case ...0.35: 90
        case ...0.55: 85
        case ...0.80: 70
        case ...1.10: 55
        case ...1.60: 35
        default: 15
        }
    }
}

@MainActor
@Observable
final class OnboardingAIResponseBenchmark {
    private let refiner = ContextualTranslationRefiner()

    private(set) var isRunning = false
    private(set) var results: [OnboardingBenchmarkSentenceResult] = []
    private(set) var recommendedLevel: Int?
    private(set) var totalElapsedSeconds: TimeInterval = 0
    var errorMessage: String?

    func run(targetLanguage: LanguageOption) async {
        guard !isRunning else { return }
        isRunning = true
        results = []
        recommendedLevel = nil
        totalElapsedSeconds = 0
        errorMessage = nil
        defer { isRunning = false }

        let sourceLanguage: LanguageOption = targetLanguage == .english
            ? .simplifiedChinese
            : .english
        let sentences = sourceLanguage == .english ? Self.englishSentences : Self.chineseSentences
        var measured: [OnboardingBenchmarkSentenceResult] = []
        var context: [TranslationContextItem] = []
        let totalStart = DispatchTime.now().uptimeNanoseconds

        for (index, sentence) in sentences.enumerated() {
            let start = DispatchTime.now().uptimeNanoseconds
            let outcome = await refiner.refine(
                source: sentence,
                fallbackDraft: "",
                recentContext: context,
                sourceLanguage: sourceLanguage,
                targetLanguage: targetLanguage,
                glossary: "",
                alternatives: []
            )
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000_000
            switch outcome {
            case .success(let translation, _, _, _):
                measured.append(.init(
                    id: index,
                    source: sentence,
                    translation: translation,
                    elapsedSeconds: elapsed
                ))
                context.append(.init(source: sentence, translation: translation))
                results = measured
            case .unavailable(let reason), .failed(let reason):
                errorMessage = reason
                return
            }
        }

        totalElapsedSeconds = Double(
            DispatchTime.now().uptimeNanoseconds - totalStart
        ) / 1_000_000_000
        let wordCount = sentences.reduce(0) { total, sentence in
            total + Self.spokenUnitCount(sentence, language: sourceLanguage)
        }
        recommendedLevel = AIIntensityRecommendation.level(
            elapsedSeconds: totalElapsedSeconds,
            wordCount: wordCount
        )
    }

    private static func spokenUnitCount(_ sentence: String, language: LanguageOption) -> Int {
        if language == .simplifiedChinese || language == .traditionalChinese {
            return sentence.filter { $0.isLetter || $0.isNumber }.count
        }
        return sentence.split(whereSeparator: \.isWhitespace).count
    }

    private static let englishSentences = [
        "The train is running ten minutes late because of heavy rain.",
        "Could you send the revised schedule before our meeting tomorrow morning?",
        "If the connection improves, everyone should be able to hear the presentation clearly."
    ]

    private static let chineseSentences = [
        "因为下大雨，火车晚点了十分钟。",
        "你能在明天早上的会议前发来修改后的日程吗？",
        "如果网络连接改善，大家应该都能清楚地听到演示。"
    ]
}
