import Foundation

nonisolated enum LanguageOption: String, CaseIterable, Codable, Identifiable, Sendable {
    case arabic = "ar-SA"
    case brazilianPortuguese = "pt-BR"
    case dutch = "nl-NL"
    case english = "en-US"
    case french = "fr-FR"
    case german = "de-DE"
    case italian = "it-IT"
    case japanese = "ja-JP"
    case korean = "ko-KR"
    case simplifiedChinese = "zh-Hans"
    case traditionalChinese = "zh-Hant"
    case spanish = "es-ES"

    var id: String { rawValue }

    var name: String {
        switch self {
        case .arabic: String(localized: "Arabic")
        case .brazilianPortuguese: String(localized: "Portuguese (Brazil)")
        case .dutch: String(localized: "Dutch")
        case .english: String(localized: "English")
        case .french: String(localized: "French")
        case .german: String(localized: "German")
        case .italian: String(localized: "Italian")
        case .japanese: String(localized: "Japanese")
        case .korean: String(localized: "Korean")
        case .simplifiedChinese: String(localized: "Chinese(Simplified)")
        case .traditionalChinese: String(localized: "Chinese(Traditional)")
        case .spanish: String(localized: "Spanish")
        }
    }

    var shortName: String {
        switch self {
        case .arabic: "AR"
        case .brazilianPortuguese: "PT-BR"
        case .dutch: "NL"
        case .english: "EN"
        case .french: "FR"
        case .german: "DE"
        case .italian: "IT"
        case .japanese: "JA"
        case .korean: "KO"
        case .simplifiedChinese: "ZH-Hans"
        case .traditionalChinese: "ZH-Hant"
        case .spanish: "ES"
        }
    }

    /// Keep the picker ordering stable across app-localization languages. The
    /// visible names are localized, while this source-language key preserves
    /// the requested alphabetic order and keeps it testable.
    var alphabeticalName: String {
        switch self {
        case .arabic: "Arabic"
        case .brazilianPortuguese: "Portuguese (Brazil)"
        case .dutch: "Dutch"
        case .english: "English"
        case .french: "French"
        case .german: "German"
        case .italian: "Italian"
        case .japanese: "Japanese"
        case .korean: "Korean"
        case .simplifiedChinese: "Chinese(Simplified)"
        case .traditionalChinese: "Chinese(Traditional)"
        case .spanish: "Spanish"
        }
    }

    static var alphabeticallySorted: [Self] {
        allCases.sorted { $0.alphabeticalName < $1.alphabeticalName }
    }

    /// Best supported match for the device's current preferred language.
    static func devicePreferred(
        from preferredLanguages: [String] = Locale.preferredLanguages
    ) -> Self {
        for identifier in preferredLanguages {
            if let exact = Self(rawValue: identifier) { return exact }
            let language = Locale(identifier: identifier).language
            if language.languageCode == .chinese {
                let script = language.script?.identifier.lowercased() ?? ""
                let lowered = identifier.lowercased()
                if script.contains("hant") || lowered.contains("hant")
                    || lowered.contains("-tw") || lowered.contains("-hk") {
                    return .traditionalChinese
                }
                return .simplifiedChinese
            }
            if let match = allCases.first(where: {
                $0.locale.language.languageCode == language.languageCode
            }) {
                return match
            }
        }
        return .english
    }

    var locale: Locale { Locale(identifier: rawValue) }
    var language: Locale.Language { locale.language }

    /// Chinese, Japanese, and Korean benefit from the system-dictation model's
    /// shorter incremental hypotheses.
    var prefersIncrementalDictationPreview: Bool {
        switch self {
        case .japanese, .korean, .simplifiedChinese, .traditionalChinese:
            true
        default:
            false
        }
    }

    /// Chinese and Japanese prioritize latency: a DictationTranscriber final
    /// result is confirmed immediately instead of waiting for the long-form
    /// SpeechTranscriber. Korean keeps the accurate confirmation path.
    var confirmsFromFastDictation: Bool {
        switch self {
        case .japanese, .simplifiedChinese, .traditionalChinese:
            true
        default:
            false
        }
    }
}
