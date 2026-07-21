import Testing
@testable import Interline

struct TranslationPromptStyleTests {
    @Test
    func everySupportedTargetLanguageHasDistinctStyleRules() {
        let rules = LanguageOption.allCases.map {
            ContextualTranslationRefiner.targetStyleInstructions(for: $0)
        }

        #expect(rules.count == LanguageOption.allCases.count)
        #expect(Set(rules).count == LanguageOption.allCases.count)
        #expect(rules.allSatisfy { $0.contains("TARGET_LANGUAGE_STYLE_RULES") })
        #expect(rules.allSatisfy { !$0.contains("No target-language-specific style rules") })
    }
}
