import Testing
@testable import Interline

struct OnboardingTests {
    @Test
    func deviceLanguageMatchesSupportedRegionalVariants() {
        #expect(LanguageOption.devicePreferred(from: ["en-AU"]) == .english)
        #expect(LanguageOption.devicePreferred(from: ["zh-TW"]) == .traditionalChinese)
        #expect(LanguageOption.devicePreferred(from: ["zh-CN"]) == .simplifiedChinese)
        #expect(LanguageOption.devicePreferred(from: ["fr-CA"]) == .french)
    }

    @Test
    func deviceLanguageFallsBackToEnglish() {
        #expect(LanguageOption.devicePreferred(from: ["sv-SE"]) == .english)
        #expect(LanguageOption.devicePreferred(from: []) == .english)
    }

    @Test
    func fasterAIResponseProducesHigherRecommendedIntensity() {
        let fast = AIIntensityRecommendation.level(elapsedSeconds: 2, wordCount: 30)
        let good = AIIntensityRecommendation.level(elapsedSeconds: 6, wordCount: 30)
        let moderate = AIIntensityRecommendation.level(elapsedSeconds: 12, wordCount: 30)
        let slow = AIIntensityRecommendation.level(elapsedSeconds: 25, wordCount: 30)

        #expect(fast == 90)
        #expect(good == 85)
        #expect(moderate == 55)
        #expect(slow == 15)
        #expect(fast > moderate)
        #expect(moderate > slow)
    }
}
